"""Open the registered iPad mini 6 and signed RiffCapture install on a single transport."""

from contextlib import asynccontextmanager, closing
import os
from pathlib import Path
import sqlite3


class AuditError(Exception):
    """A diagnostic message safe to display without device or account identifiers."""


@asynccontextmanager
async def registered_installation(transport):
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    from pymobiledevice3.usbmux import list_devices

    if transport not in ("Network", "USB"):
        raise AuditError("Choose Network or USB explicitly.")
    bundle_prefix = "com.riffcapture.prototype"
    db_path = Path(os.environ["LOCALAPPDATA"]) / "Sideloadly" / "installations.db"
    with closing(sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True)) as db:
        rows = db.execute(
            "SELECT DISTINCT device_udid, final_bundle_id FROM installations "
            "WHERE deleted_at IS NULL AND (final_bundle_id = ? OR final_bundle_id LIKE ?)",
            (bundle_prefix, bundle_prefix + ".%"),
        ).fetchall()
    matches = [(device, bundle) for device in await list_devices() if device.connection_type == transport
               for serial, bundle in rows if device.matches_udid(serial)]
    if len(matches) != 1:
        raise AuditError(f"Expected one registered {transport} RiffCapture installation, found {len(matches)}.")
    device, bundle = matches[0]
    async with await create_using_usbmux(serial=device.serial, connection_type=transport, autopair=False) as lockdown:
        if await lockdown.get_value(key="ProductType") not in ("iPad14,1", "iPad14,2"):
            raise AuditError("Registered device is not an iPad mini 6.")
        async with InstallationProxyService(lockdown) as proxy:
            app = (await proxy.get_apps(bundle_identifiers=[bundle])).get(bundle)
            if not app or app.get("CFBundleIdentifier") != bundle:
                raise AuditError("Registered signed app is missing from the device.")
        yield lockdown, device.serial, bundle, app
