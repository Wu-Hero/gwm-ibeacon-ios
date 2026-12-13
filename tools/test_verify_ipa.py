"""Build checks use in-memory configuration and synthetic ZIPs, never live data."""
import io
import plistlib
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path

from verify_ipa import APP, WIDGET, GROUP, BUNDLE_IDS, CONFIG, check_ipa, check_members, service_gaps


class ArchiveChecks(unittest.TestCase):
    def setUp(self):
        self.config = {target: dict.fromkeys(fields, "") for target, fields in CONFIG.items()}

    def archive(self, path: Path, *, fixture=False):
        with zipfile.ZipFile(path, "w") as output:
            for target in (APP, WIDGET):
                folder = f"Payload/{APP}.app/"
                info = dict(self.config[target], GWMGroupID=GROUP, CFBundleExecutable=target,
                            CFBundleIdentifier=BUNDLE_IDS[target], CFBundleShortVersionString="0.2.0", CFBundleVersion="2")
                if target == WIDGET:
                    folder += f"PlugIns/{WIDGET}.appex/"
                    info["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
                    output.writestr(folder + "Metadata.appintents/extract.actionsdata", b"CarActionIntent")
                else:
                    info["CFBundleURLTypes"] = [{"CFBundleURLSchemes": ["gwmibeacon"]}]
                output.writestr(folder + "Info.plist", plistlib.dumps(info))
                binary = b"login-sms/send sms-login query-vehicle-list getLastStatus"
                output.writestr(folder + target, binary + (b"MockTransport" if fixture else b""))

    def test_empty_configuration_only_validates_structure(self):
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()) as stream:
            path = Path(directory, "test.ipa")
            self.archive(path)
            check_ipa(path)
            self.assertIn("SERVICE_CHECK=INCOMPLETE", stream.getvalue())
            with self.assertRaises(SystemExit):
                check_ipa(path, require_services=True, public=False)

    def test_public_build_must_reject_local_settings_and_stubs(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "test.ipa")
            self.archive(path, fixture=True)
            with self.assertRaises(SystemExit):
                check_ipa(path)
            self.config[APP]["GWMDeviceToken"] = "fixture"
            self.archive(path)
            with self.assertRaises(SystemExit):
                check_ipa(path)

    def test_shared_configuration_mismatch_and_unresolved_values(self):
        self.config[WIDGET]["GWMBusinessKey"] = "$(MISSING)"
        self.config[APP]["GWMAccountSecret32"] = "wrong-size"
        gaps = service_gaps(self.config)
        self.assertIn("inconsistent shared configuration", gaps)
        self.assertIn(f"{WIDGET}.GWMBusinessKey", gaps)
        self.assertIn(f"{APP}.GWMAccountSecret32", gaps)

    def test_sensitive_paths_and_test_bundles_are_rejected(self):
        for entry in ["session.json", "nested/dev_creds.json", "test.p12", "../key", "x.xctest/Info.plist",
                      "Diagnostics/data.jsonl", "profile.mobileprovision", "private.xcconfig"]:
            with self.subTest(entry=entry), self.assertRaises(SystemExit):
                check_members([f"Payload/{APP}.app/{entry}"])


if __name__ == "__main__":
    unittest.main()
