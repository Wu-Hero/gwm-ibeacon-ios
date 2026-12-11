#!/usr/bin/env python3
"""Structural checks for the P0 unsigned IPA (no codesign on Windows/CI)."""
from __future__ import annotations

import plistlib
import sys
import zipfile
from pathlib import Path

EXPECTED_APP = "com.gwm.ibeacon"
EXPECTED_WIDGET = "com.gwm.ibeacon.CarKeyWidget"


def main(path: str) -> int:
    ipa = Path(path)
    if not ipa.is_file() or ipa.stat().st_size == 0:
        raise SystemExit(f"IPA missing or empty: {ipa}")

    with zipfile.ZipFile(ipa) as archive:
        if archive.testzip() is not None:
            raise SystemExit("IPA zip integrity check failed")
        names = archive.namelist()

        app_infos = [n for n in names if n.startswith("Payload/") and n.endswith(".app/Info.plist")]
        if len(app_infos) != 1:
            raise SystemExit(f"expected exactly one app Info.plist, found {len(app_infos)}")
        app_dir = app_infos[0][: -len("Info.plist")]
        app_info = plistlib.loads(archive.read(app_infos[0]))

        ext_infos = [n for n in names if n.startswith(app_dir + "PlugIns/") and n.endswith(".appex/Info.plist")]
        if len(ext_infos) != 1:
            raise SystemExit(f"expected exactly one widget appex Info.plist, found {len(ext_infos)}")
        ext_info = plistlib.loads(archive.read(ext_infos[0]))

        if app_info.get("CFBundleIdentifier") != EXPECTED_APP:
            raise SystemExit(f"unexpected app bundle id: {app_info.get('CFBundleIdentifier')}")
        if ext_info.get("CFBundleIdentifier") != EXPECTED_WIDGET:
            raise SystemExit(f"unexpected widget bundle id: {ext_info.get('CFBundleIdentifier')}")
        point = (ext_info.get("NSExtension") or {}).get("NSExtensionPointIdentifier")
        if point != "com.apple.widgetkit-extension":
            raise SystemExit(f"unexpected NSExtensionPointIdentifier: {point}")
        if not any(n.startswith(app_dir) and n.endswith("GwmIbeacon") for n in names):
            raise SystemExit("app executable missing from Payload")
        if not any(n.startswith(app_dir + "PlugIns/") and n.endswith("/CarKeyWidget") for n in names):
            raise SystemExit("widget executable missing from PlugIns")

        signed = [n for n in names if "_CodeSignature/" in n or n.endswith("embedded.mobileprovision")]
        if signed:
            raise SystemExit(f"artifact should be unsigned, found signing payload: {signed[:3]}")

    print(
        "OK unsigned IPA:",
        ipa.name,
        f"({ipa.stat().st_size} bytes)",
        f"app={EXPECTED_APP}",
        f"widget={EXPECTED_WIDGET}",
    )
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: verify_ipa.py <ipa>")
    raise SystemExit(main(sys.argv[1]))
