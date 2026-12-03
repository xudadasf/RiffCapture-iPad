import hashlib
import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
import zipfile


spec = importlib.util.spec_from_file_location("verify_ipa", Path(__file__).with_name("verify-ipa.py"))
verify_ipa = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify_ipa)


class PackageVerificationTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.ipa = Path(self.directory.name) / "RiffCapture-unsigned-arm64.ipa"
        self.commit = "a" * 40
        self.info = {
            "CFBundleIdentifier": "com.riffcapture.prototype",
            "CFBundleShortVersionString": "0.1.0",
            "CFBundleVersion": "1",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "CFBundleExecutable": "RiffCapture",
        }

    def package(self, extra_app=False, provisioned=False):
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr("Payload/RiffCapture.app/Info.plist", plistlib.dumps(self.info, fmt=plistlib.FMT_BINARY))
            archive.writestr("Payload/RiffCapture.app/RiffCapture", b"fixture")
            if extra_app:
                archive.writestr("Payload/RiffLoop.app/Info.plist", plistlib.dumps(self.info))
            if provisioned:
                archive.writestr("Payload/RiffCapture.app/embedded.mobileprovision", b"profile")
        return {"head_sha": self.commit, "ipa_file": self.ipa.name,
                "sha256": hashlib.sha256(self.ipa.read_bytes()).hexdigest(),
                "version": "0.1.0", "build": "1", "bundle_id": "com.riffcapture.prototype"}

    def verify(self, metadata):
        return verify_ipa.verify_package(self.ipa, metadata, self.commit, "0.1.0", "1")

    def test_accepts_matching_binary_plist_package(self):
        metadata = self.package()
        self.assertEqual(self.verify(metadata), metadata["sha256"])

    def test_rejects_different_commit(self):
        metadata = self.package()
        metadata["head_sha"] = "b" * 40
        with self.assertRaisesRegex(ValueError, "commit"):
            self.verify(metadata)

    def test_rejects_other_filename(self):
        metadata = self.package()
        metadata["ipa_file"] = "RiffLoop.ipa"
        with self.assertRaisesRegex(ValueError, "filename"):
            self.verify(metadata)

    def test_rejects_changed_package_bytes(self):
        metadata = self.package()
        with self.ipa.open("ab") as stream:
            stream.write(b"changed")
        with self.assertRaisesRegex(ValueError, "SHA256"):
            self.verify(metadata)

    def test_rejects_incorrect_manifest_version_build_and_bundle(self):
        for key, invalid in [("version", "0.2.0"), ("build", "2"),
                             ("bundle_id", "com.riffloop.prototype")]:
            with self.subTest(key=key):
                metadata = self.package()
                metadata[key] = invalid
                with self.assertRaisesRegex(ValueError, f"Manifest {key} mismatch"):
                    self.verify(metadata)

    def test_rejects_missing_manifest_version_build_and_bundle(self):
        for key in ("version", "build", "bundle_id"):
            with self.subTest(key=key):
                metadata = self.package()
                del metadata[key]
                with self.assertRaisesRegex(ValueError, f"Manifest {key} mismatch"):
                    self.verify(metadata)

    def test_rejects_existing_metronome_bundle_id(self):
        self.info["CFBundleIdentifier"] = "com.riffloop.prototype"
        with self.assertRaisesRegex(ValueError, "CFBundleIdentifier"):
            self.verify(self.package())

    def test_rejects_wrong_version_build_and_platform(self):
        for key, invalid in [("CFBundleShortVersionString", "0.2.0"),
                             ("CFBundleVersion", "2"),
                             ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
                             ("CFBundleExecutable", "RiffLoop")]:
            with self.subTest(key=key):
                original = self.info[key]
                self.info[key] = invalid
                with self.assertRaisesRegex(ValueError, key):
                    self.verify(self.package())
                self.info[key] = original

    def test_rejects_multiple_apps(self):
        with self.assertRaisesRegex(ValueError, "exactly one"):
            self.verify(self.package(extra_app=True))

    def test_rejects_previously_provisioned_package(self):
        with self.assertRaisesRegex(ValueError, "provisioning"):
            self.verify(self.package(provisioned=True))


if __name__ == "__main__":
    unittest.main()
