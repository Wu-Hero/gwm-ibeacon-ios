"""Copy only named synthetic UI evidence from the XCTest attachment manifest."""
import json
import sys
from pathlib import Path


def collect(folder: Path, dest: Path) -> None:
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    names = {"login", "login-small", "login-unconfigured", "vehicle", "vehicle-numbered", "control",
             "surround", "settings", "widget-settings", "widget", "widget-opaque", "tire-compact",
             "vehicle-picker", "parking", "parking-no-number", "settings-connected", "artwork",
             "history", "diagnostics", "vehicle-alert", "vehicle-normal", "vehicle-active-many",
             "control-dark", "checkin-settings",
             "boardkey-unconnected", "boardkey-ready", "boardkey-failed", "boardkey-legacy",
             "boardkey-auth-check", "boardkey-auth-details",
             "boardkey-management", "boardkey-handover", "boardkey-caps2",
             "boardkey-rebind", "boardkey-unverified", "boardkey-binding", "boardkey-disabled-options",
             "boardkey-phone-unknown", "boardkey-cloud-pending", "boardkey-curve", "boardkey-reset-pending",
             "boardkey-network-resident", "boardkey-network-offline",
             "boardkey-network-legacy", "boardkey-network-unknown",
             "boardkey-quota", "boardkey-network-paused",
             "boardkey-pairing", "boardkey-distance", "boardkey-applying", "boardkey-cloud", "boardkey-diagnostics",
             "boardkey-upgrade", "boardkey-small-large", "boardkey-dark"}
    names.update(f"{page}-{scene}" for page in ("vehicle", "control", "widget")
                 for scene in ("first", "unknown", "parked", "failed", "recovered", "partial", "target"))
    missing = set(names)
    for test in manifest:
        for attachment in test.get("attachments", []):
            base = Path(attachment.get("suggestedHumanReadableName", "")).stem
            match = next((key for key in names if base == f"screen-{key}" or base.startswith(f"screen-{key}_")), None)
            if not match:
                continue
            file = folder / Path(attachment["exportedFileName"]).name
            data = file.read_bytes()
            if not data.startswith(b"\x89PNG\r\n\x1a\n") or len(data) < 1000:
                raise SystemExit("Invalid screenshot: " + match)
            (dest / f"screen-{match}.png").write_bytes(data)
            missing.discard(match)
    if missing:
        print("Available attachment labels:", [a.get("suggestedHumanReadableName") for t in manifest
                                                for a in t.get("attachments", [])][:25])
        raise SystemExit(f"Missing synthetic UI captures: {sorted(missing)}")
    print(f"Collected {len(names)} simulator screenshots")


if __name__ == "__main__":
    collect(Path(sys.argv[1]), Path(sys.argv[2]))
