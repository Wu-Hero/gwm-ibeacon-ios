"""Build checks use in-memory configuration and synthetic ZIPs, never live data."""
import io
import plistlib
import tempfile
import unittest
import zipfile
from contextlib import redirect_stdout
from pathlib import Path

from verify_ipa import (APP, WIDGET, GROUP, BUNDLE_IDS, CONFIG, ACCOUNT_LENGTHS, check_ipa,
                        check_members, service_gaps, write_release_config)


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

    def configured(self):
        values = {name: f"unit-{index}-value" for index, name in enumerate(CONFIG[APP].values())}
        values.update(GWM_ACCOUNT_SECRET32="a" * 32, GWM_ACCOUNT_SECRET36="b" * 36,
                      GWM_ACCOUNT_PASSWORD="sample$0+with=punctuation&symbols")
        self.config = {target: {key: values[name] for key, name in fields.items()}
                       for target, fields in CONFIG.items()}
        return values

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

    def test_complete_release_matches_inputs_without_printing_them(self):
        values = self.configured()
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()) as output:
            path = Path(directory, "test.ipa")
            self.archive(path)
            check_ipa(path, require_services=True, public=False, expected=values)
            self.assertIn("SERVICE_CHECK=PRESENT", output.getvalue())
            for value in values.values():
                self.assertNotIn(value, output.getvalue())
            with self.assertRaises(SystemExit):
                check_ipa(path)
            for name in values:
                with self.subTest(setting=name), self.assertRaises(SystemExit):
                    check_ipa(path, require_services=True, public=False, expected={**values, name: "changed"})

    def test_release_rejects_every_empty_template_or_inconsistent_target_field(self):
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()):
            path = Path(directory, "test.ipa")
            for target, fields in CONFIG.items():
                for key in fields:
                    for invalid in ("", "   ", "$(MISSING)", "${UNSET}", "<value>", "Placeholder", "demo"):
                        with self.subTest(target=target, key=key, invalid=invalid):
                            self.configured()
                            self.config[target][key] = invalid
                            self.archive(path)
                            with self.assertRaises(SystemExit):
                                check_ipa(path, require_services=True, public=False)
            self.configured()
            self.config[WIDGET]["GWMBusinessKey"] = "other-key-01"
            self.archive(path)
            with self.assertRaises(SystemExit):
                check_ipa(path, require_services=True, public=False)

    def test_release_rejects_each_fixed_field_with_wrong_length(self):
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()):
            path = Path(directory, "test.ipa")
            for name, length in ACCOUNT_LENGTHS.items():
                setting = next(key for key, value in CONFIG[APP].items() if value == name)
                for wrong in (length - 1, length + 1):
                    with self.subTest(setting=name, wrong_length=wrong):
                        self.configured()
                        self.config[APP][setting] = "z" * wrong
                        self.archive(path)
                        with self.assertRaises(SystemExit):
                            check_ipa(path, require_services=True, public=False)

    def test_override_validates_before_writing_and_never_overwrites(self):
        values = self.configured()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "Secrets.local.xcconfig")
            for name in values:
                incomplete = values.copy()
                del incomplete[name]
                with self.subTest(setting=name), self.assertRaisesRegex(SystemExit, name):
                    write_release_config(path, incomplete)
                self.assertFalse(path.exists())
            for invalid in ("\n#override", "a\rnew", "a\\", "bad//comment", 'a"b', "x$(inherited)", "demo"):
                with self.subTest(invalid=invalid), self.assertRaises(SystemExit):
                    write_release_config(path, {**values, "GWM_APP_KEY": invalid})
                self.assertFalse(path.exists())
            write_release_config(path, {**values, "OTHER_SETTING": "not-for-xcode"})
            original = path.read_bytes()
            with self.assertRaises(FileExistsError):
                write_release_config(path, {**values, "GWM_APP_KEY": "new-key"})
            self.assertEqual(path.read_bytes(), original)
            self.assertEqual(dict(row.split(" = ", 1) for row in path.read_text().splitlines()), values)

    def test_release_rejects_signatures_profiles_and_test_doubles(self):
        self.configured()
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "test.ipa")
            for member in ("_CodeSignature/CodeResources", "embedded.mobileprovision",
                           f"PlugIns/{WIDGET}.appex/_CodeSignature/CodeResources", "dev_creds.json"):
                self.archive(path)
                with zipfile.ZipFile(path, "a") as archive:
                    archive.writestr(f"Payload/{APP}.app/{member}", b"invalid")
                with self.subTest(member=member), self.assertRaises(SystemExit):
                    check_ipa(path, require_services=True, public=False)
            self.archive(path, fixture=True)
            with self.assertRaises(SystemExit):
                check_ipa(path, require_services=True, public=False)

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
