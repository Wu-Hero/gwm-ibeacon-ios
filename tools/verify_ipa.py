#!/usr/bin/env python3
"""Check the generated public Xcode project or a downloaded unsigned IPA."""
from __future__ import annotations

import json
import plistlib
import subprocess
import sys
import zipfile
from pathlib import Path

APP = "GwmIbeacon"
WIDGET = "CarKeyWidget"
GROUP = "group.com.gwm.ibeacon"
BUNDLE_IDS = {APP: "com.gwm.ibeacon", WIDGET: "com.gwm.ibeacon.CarKeyWidget"}
SHARED = {
    "GWMBusinessKey": "GWM_APP_KEY",
    "GWMBusinessSecret": "GWM_AUTH_SECRET",
    "GWMControlCredential": "GWM_CONTROL_CREDENTIAL",
}
CONFIG = {
    WIDGET: SHARED,
    APP: {
        **SHARED,
        "GWMAccountSecret32": "GWM_ACCOUNT_SECRET32",
        "GWMAccountSecret36": "GWM_ACCOUNT_SECRET36",
        "GWMAccountPassword": "GWM_ACCOUNT_PASSWORD",
        "GWMDeviceToken": "GWM_DEVICE_TOKEN",
    },
}


def check_config(target: str, info: dict, *, source: bool) -> None:
    expected = {key: f"$({setting})" if source else "" for key, setting in CONFIG[target].items()}
    expected["GWMGroupID"] = "$(GWM_GROUP_ID)" if source else GROUP
    if {key: value for key, value in info.items() if key.startswith("GWM")} != expected:
        raise SystemExit(f"{target} Info.plist has incorrect App Group or public configuration")


def check_project() -> None:
    if any(Path("Config").glob("*.local.xcconfig")):
        raise SystemExit("Local configuration is not allowed in public builds")
    defaults = {key: "" for key in CONFIG[APP].values()}
    defaults["GWM_GROUP_ID"] = GROUP
    lines = Path("Config/Shared.xcconfig").read_text(encoding="utf-8").splitlines()
    assignments = [tuple(part.strip() for part in line.split("=", 1))
                   for line in lines if line.lstrip().startswith("GWM_")]
    if sorted(assignments) != sorted(defaults.items()):
        raise SystemExit("Invalid App Group or nonempty public xcconfig defaults")

    for configuration, sdk in (("Debug", "iphonesimulator"), ("Release", "iphoneos")):
        # Keep the full build settings in memory only. Xcode may omit empty settings.
        rows = json.loads(subprocess.check_output([
            "xcodebuild", "-project", f"{APP}.xcodeproj", "-target", APP, "-target", WIDGET,
            "-configuration", configuration, "-sdk", sdk, "-showBuildSettings", "-json",
        ]))
        settings = {row["target"]: row["buildSettings"] for row in rows}
        for target, folder in ((APP, "App"), (WIDGET, "Widget")):
            values = settings.get(target, {})
            if any(values.get(key, "") != value for key, value in defaults.items()):
                raise SystemExit(f"{configuration} {target} has incorrect group or private build settings")
            if values.get("SWIFT_VERSION") != "6.0" or values.get("PRODUCT_BUNDLE_IDENTIFIER") != BUNDLE_IDS[target]:
                raise SystemExit(f"{configuration} {target} has incorrect Swift version or bundle ID")
            entitlements = Path(folder, f"{target}.entitlements")
            info = Path(folder, "Info.plist")
            for key, path in (("CODE_SIGN_ENTITLEMENTS", entitlements), ("INFOPLIST_FILE", info)):
                if Path(values.get(key, "")).resolve() != path.resolve():
                    raise SystemExit(f"{configuration} {target} has incorrect {key}")
            groups = plistlib.loads(entitlements.read_bytes()).get("com.apple.security.application-groups")
            if groups != ["$(GWM_GROUP_ID)"]:
                raise SystemExit(f"{target} App Group entitlement mismatch")
            check_config(target, plistlib.loads(info.read_bytes()), source=True)
            print(f"OK {configuration} {target} Swift 6, App Group {GROUP}, public configuration")


def check_ipa(ipa: Path) -> None:
    if not ipa.is_file() or ipa.stat().st_size == 0:
        raise SystemExit("IPA missing or empty")
    with zipfile.ZipFile(ipa) as archive:
        if archive.testzip() is not None:
            raise SystemExit("IPA zip integrity check failed")
        names = archive.namelist()
        if len(names) != len(set(names)):
            raise SystemExit("Duplicate IPA entries")
        if any("_CodeSignature/" in n or n.endswith("embedded.mobileprovision") for n in names):
            raise SystemExit("Unexpected signing payload in unsigned IPA")
        if any(n.endswith(".xcconfig") or ".xctest/" in n for n in names):
            raise SystemExit("Unexpected configuration or tests in IPA")

        app = f"Payload/{APP}.app/"
        widget = f"{app}PlugIns/{WIDGET}.appex/"
        infos = {n for n in names if n.endswith((".app/Info.plist", ".appex/Info.plist"))}
        if infos != {app + "Info.plist", widget + "Info.plist"}:
            raise SystemExit("Expected one app and one embedded widget")
        for target, directory in ((APP, app), (WIDGET, widget)):
            info = plistlib.loads(archive.read(directory + "Info.plist"))
            if info.get("CFBundleIdentifier") != BUNDLE_IDS[target]:
                raise SystemExit(f"Unexpected {target} bundle ID")
            executable = directory + target
            if (info.get("CFBundleExecutable") != target or executable not in names
                    or not archive.getinfo(executable).file_size):
                raise SystemExit(f"Invalid or missing {target} executable")
            check_config(target, info, source=False)
            point = info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
            if target == WIDGET and point != "com.apple.widgetkit-extension":
                raise SystemExit("Unexpected widget extension point")

        metadata = widget + "Metadata.appintents/extract.actionsdata"
        if metadata not in names or b"CarActionIntent" not in archive.read(metadata):
            raise SystemExit("CarActionIntent missing from widget AppIntents metadata")

    print(f"OK unsigned IPA ({ipa.stat().st_size} bytes), app + widget, App Group {GROUP}, empty configuration, CarActionIntent")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: verify_ipa.py <ipa> | --project")
    if sys.argv[1] == "--project":
        check_project()
    else:
        check_ipa(Path(sys.argv[1]))
