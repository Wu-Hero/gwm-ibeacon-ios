#!/usr/bin/env python3
"""Verify the CI archive separately from runtime configuration readiness."""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import subprocess
import zipfile
from collections.abc import Mapping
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
# Only the two account fields have a fixed length in RuntimeConfiguration.
ACCOUNT_LENGTHS = {"GWM_ACCOUNT_SECRET32": 32, "GWM_ACCOUNT_SECRET36": 36}


def check_config(target: str, info: dict, *, source: bool, public: bool = True) -> None:
    expected = {key: f"$({setting})" if source else "" for key, setting in CONFIG[target].items()}
    expected["GWMGroupID"] = "$(GWM_GROUP_ID)" if source else GROUP
    actual = {key: value for key, value in info.items() if key.startswith("GWM")}
    if actual.keys() != expected.keys() or actual.get("GWMGroupID") != expected["GWMGroupID"]:
        raise SystemExit(f"{target} unexpected App Group or configuration keys")
    if (source or public) and actual != expected:
        raise SystemExit(f"{target} unexpected public build configuration")


def service_gaps(infos: dict[str, dict]) -> list[str]:
    gaps = []
    for target, fields in CONFIG.items():
        for key, setting in fields.items():
            raw = infos[target].get(key)
            value = raw.strip() if isinstance(raw, str) else ""
            if (not value or raw != value or not value.isprintable() or value.startswith("<")
                    or "$(" in value or "${" in value
                    or re.fullmatch(r"(?i)(test|fixture|synthetic|demo|placeholder|changeme)", value)
                    or (setting in ACCOUNT_LENGTHS and len(value) != ACCOUNT_LENGTHS[setting])):
                gaps.append(f"{target}.{key}")
    if any(infos[APP].get(key) != infos[WIDGET].get(key) for key in SHARED):
        gaps.append("inconsistent shared configuration")
    return gaps


def write_release_config(path: Path, environment: Mapping[str, str]) -> None:
    """Create a runner-only override. Never log the values or replace a local file."""
    values = {name: environment.get(name, "") for name in CONFIG[APP].values()}
    infos = {target: {key: values[name] for key, name in fields.items()} for target, fields in CONFIG.items()}
    missing = [name for name, value in values.items() if not value.strip()]
    if missing:
        raise SystemExit("Missing repository Actions Secrets: " + ", ".join(missing))
    if service_gaps(infos) or any('"' in v or "\\" in v or "//" in v for v in values.values()):
        raise SystemExit("Invalid or unsafe service configuration. Check the seven Actions Secrets.")
    with path.open("x", encoding="utf-8", newline="\n") as out:
        for name, value in values.items():
            out.write(f"{name} = {value}\n")


def check_members(names: list[str]) -> None:
    forbidden = {"dev_creds.json", "creds.json", "session.json", "installation.json", "vehicle-state.json",
                 "command-ledger.json", "widget-projection.json", "key.properties", ".env", "secrets.plist"}
    for name in names:
        parts = name.lower().replace("\\", "/").split("/")
        if (".." in parts or not parts[0] or parts[-1] in forbidden
                or parts[-1].endswith((".p12", ".p8", ".key", ".pem", ".xcconfig", ".mobileprovision", ".jsonl"))
                or any(s.endswith(".xctest") or s in {"entrytests", "fixtures", "diagnostics"} for s in parts)):
            raise SystemExit("Unexpected private, test or unsafe file in IPA")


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


def check_ipa(ipa: Path, *, require_services: bool = False, public: bool = True,
              expected: Mapping[str, str] | None = None) -> None:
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
        check_members(names)
        configs = {}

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
            check_config(target, info, source=False, public=public)
            configs[target] = info
            binary = archive.read(executable)
            if any(marker in binary for marker in (b"MockTransport", b"EntryStub", b"LoginScript", b"ScreenshotFixture")):
                raise SystemExit(f"Unexpected test double in {target}")
            if target == APP:
                if not all(path in binary for path in (b"login-sms/send", b"sms-login", b"query-vehicle-list", b"getLastStatus")):
                    raise SystemExit("App service routes missing")
                if not any("gwmibeacon" in spec.get("CFBundleURLSchemes", []) for spec in info.get("CFBundleURLTypes", [])):
                    raise SystemExit("Missing vehicle URL scheme")
            point = info.get("NSExtension", {}).get("NSExtensionPointIdentifier")
            if target == WIDGET and point != "com.apple.widgetkit-extension":
                raise SystemExit("Unexpected widget extension point")

        metadata = widget + "Metadata.appintents/extract.actionsdata"
        if metadata not in names or b"CarActionIntent" not in archive.read(metadata):
            raise SystemExit("CarActionIntent missing from widget AppIntents metadata")

    for field in ("CFBundleVersion", "CFBundleShortVersionString"):
        if not configs[APP].get(field) or configs[APP][field] != configs[WIDGET].get(field):
            raise SystemExit("App and widget versions must agree")
    print(f"OK unsigned IPA ({ipa.stat().st_size} bytes), app + widget, App Group {GROUP}, CarActionIntent")
    gaps = service_gaps(configs)
    if expected is not None and any(configs[target].get(key) != expected.get(name)
                                    for target, fields in CONFIG.items() for key, name in fields.items()):
        gaps.append("archived configuration differs from supplied settings")
    if gaps:
        print("SERVICE_CHECK=INCOMPLETE " + ", ".join(gaps))
        if require_services:
            raise SystemExit("Incomplete configuration. Do not label this as a working online release.")
    else:
        print("SERVICE_CHECK=PRESENT (values not authenticated, live sign-in still requires device verification)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--match-environment", action="store_true", help="compare both release plists to CI inputs")
    choice = parser.add_mutually_exclusive_group(required=True)
    choice.add_argument("--project", action="store_true")
    choice.add_argument("--release", type=Path, help="strict service-readiness check on a local unsigned IPA")
    choice.add_argument("ipa", type=Path, nargs="?", help="verify a public CI archive")
    args = parser.parse_args()
    if args.match_environment and not args.release:
        parser.error("--match-environment requires --release")
    if args.project:
        check_project()
    elif args.release:
        check_ipa(args.release, require_services=True, public=False,
                  expected=os.environ if args.match_environment else None)
    else:
        check_ipa(args.ipa)
