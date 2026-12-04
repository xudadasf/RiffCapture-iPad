"""Verify or reproduce RiffCapture's alphaTab bundle from the official 1.8.4 npm tarball."""

import argparse
import base64
import hashlib
from pathlib import Path
import tarfile


PACKAGE_SHA512 = "VN5rfTZZWgA63Ny1aDKCp02k3Qm9CHhg4Q9AnK0kHm7G+fNDNZo36TeToPDFoJ6VpB9+AHcCrHwHFUP1tKqdsw=="
BUNDLE_SHA256 = "d44ee23ab9253ad1fc54728a563dcbd2f50b48640d246405e4d3f13e8559e3d0"
REPLACEMENTS = (
    ("pause(){this.source&&(this.source.stop(0),this.source.disconnect()),this.source=null}",
     'pause(){if(this.source){try{this.source.stop(0)}catch(t){if(t.name!=="InvalidStateError")throw t}this.source.disconnect()}this.source=null}'),
    ("this.yu.connect(t.destination,0,0)", "this.yu.connect(this.riffloopDestination||t.destination,0,0)"),
    ("const t=this.context;this.pm&&(this.pm=void 0),Ba.createAlphaSynthAudioWorklet",
     "const t=this.context,s=this.source;this.pm&&(this.pm=void 0),Ba.createAlphaSynthAudioWorklet"),
    (".then(()=>{this.lm=new AudioWorkletNode", ".then(()=>{if(this.source!==s)return;this.lm=new AudioWorkletNode"),
    ("this.lm.connect(t.destination)", "this.lm.connect(this.riffloopDestination||t.destination)"),
    ("clearPlaybackRangeHighlight(){this.Oy(void 0,void 0)}",
     "clearPlaybackRangeHighlight(){this.Ay=void 0,this.Dy=void 0,this.Oy(void 0,void 0)}"),
    ("e.bounds||(e.bounds=s.findBeat(e.beat)??void 0);const n=this.Qw?.getBeatStart(t.beat)",
     "e.bounds||(e.bounds=s.findBeat(e.beat)??void 0);if(!t.bounds||!e.bounds)return void this.playbackRangeHighlightChanged.trigger({});const n=this.Qw?.getBeatStart(t.beat)"),
    ("this.shared.lastBeat===t.firstBeat||(!!this.shared.lastBeat.isBefore(t.firstBeat)||!!this.shared.lastBeat.isBefore(this.shared.firstBeat))",
     "this.shared.lastBeat===t.firstBeat?this.bands.some(e=>e.info.effectId===t.info.effectId&&e.voice.bar.index<t.voice.bar.index):!!this.shared.lastBeat.isBefore(t.firstBeat)||!!this.shared.lastBeat.isBefore(this.shared.firstBeat)"),
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tarball", type=Path)
    parser.add_argument("--output", type=Path, help="also write the reconstructed bytes to a new file")
    args = parser.parse_args()
    digest = hashlib.sha512(args.tarball.read_bytes()).digest()
    if base64.b64encode(digest).decode() != PACKAGE_SHA512:
        raise SystemExit("The tarball does not match the published 1.8.4 package integrity.")
    with tarfile.open(args.tarball, "r:gz") as archive:
        bundle = archive.extractfile("package/dist/alphaTab.min.js").read()
    for before, after in REPLACEMENTS:
        if bundle.count(before.encode()) != 1:
            raise SystemExit("A bundle patch does not match its unique upstream location.")
        bundle = bundle.replace(before.encode(), after.encode(), 1)
    if hashlib.sha256(bundle).hexdigest() != BUNDLE_SHA256:
        raise SystemExit("The reproduced bundle failed its SHA-256 check.")
    bundled = Path(__file__).resolve().parents[2] / "RiffCapture/Resources/ScoreWeb/alphaTab.min.js"
    if bundled.read_bytes().replace(b"\r\n", b"\n") != bundle:
        raise SystemExit("The checkout differs from the reproduced bundle.")
    if args.output:
        with args.output.open("xb") as output:
            output.write(bundle)
    print(f"Verified alphaTab.min.js  SHA-256 {BUNDLE_SHA256}")


if __name__ == "__main__":
    main()
