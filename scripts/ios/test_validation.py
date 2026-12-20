"""Portable regression tests for versioning, simulators and the IPA inspection gate."""
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import archive
import simulator
from verify import check_ipa


class SimulatorTests(unittest.TestCase):
    def test_select_both_families_only_on_27(self):
        old = "com.apple.CoreSimulator.SimRuntime.iOS-26-6"
        current = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
        devices = {
            old: [{"name": "iPhone 16", "isAvailable": True, "deviceTypeIdentifier": "old"}],
            current: [
                {"name": "iPhone 17e", "isAvailable": True, "deviceTypeIdentifier": "compact"},
                {"name": "iPhone 17", "isAvailable": True, "deviceTypeIdentifier": "phone"},
                {"name": "iPad Pro 13-inch (M5)", "isAvailable": True, "deviceTypeIdentifier": "pad"},
            ],
        }
        self.assertEqual(simulator.device_type(devices, "iPhone"), ("phone", current))
        self.assertEqual(simulator.device_type(devices, "iPad"), ("pad", current))
        with self.assertRaises(RuntimeError):
            simulator.device_type({old: devices[old]}, "iPhone")

    def test_build_before_boot_and_keep_the_same_test_bundles(self):
        common = ["xcodebuild", "-derivedDataPath", "scratch", "-destination", "id=fixture"]
        build, boot, test = simulator.test_commands(common, "fixture", "results.xcresult")
        self.assertEqual(build[:len(common)], common)
        self.assertEqual(build[-1], "build-for-testing")
        self.assertEqual(boot, ["xcrun", "simctl", "bootstatus", "fixture", "-b"])
        self.assertEqual(test, common + ["-resultBundlePath", "results.xcresult", "test-without-building"])

    def test_both_connected_tests_must_pass(self):
        tests = [{"nodeType": "Test Case", "result": "Passed", "nodeIdentifier": name}
                 for name in ("SSHLoopbackTests/testSSHOpenCode()", "ConnectedTests/testConnectedJourney()")]
        simulator.check_results([{"children": tests}])
        with self.assertRaises(ValueError):
            simulator.check_results(tests[:1])
        tests[0]["result"] = "Skipped"
        with self.assertRaises(ValueError):
            simulator.check_results(tests)


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.file = Path(tmp.name) / "Lagoon.ipa"

    def make_ipa(self, *, live=False, extra=None, flag=None, widget_id=None, build="27"):
        root = "Payload/Lagoon.app/"
        base = {"CFBundleVersion": build, "CFBundleShortVersionString": "1.2.3", "LagoonVersion": "1.2.3-rc.4",
                "MinimumOSVersion": "17.0", "DTPlatformName": "iphoneos", "UIDeviceFamily": [1, 2]}
        host = "net.igng.lagoon"
        with zipfile.ZipFile(self.file, "w") as z:
            def bundle(path, executable, identifier, **extra):
                info = dict(base, CFBundleIdentifier=identifier, CFBundleExecutable=executable, **extra)
                z.writestr(path + "Info.plist", plistlib.dumps(info))
                z.writestr(path + "PrivacyInfo.xcprivacy", b"manifest")
                entry = zipfile.ZipInfo(path + executable)
                entry.external_attr = 0o100755 << 16
                z.writestr(entry, b"executable")

            app = {"BGTaskSchedulerPermittedIdentifiers": [host + ".refresh"]}
            if live or flag is not None:
                app["NSSupportsLiveActivities"] = True if flag is None else flag
            bundle(root, "Lagoon" if live else "LagoonCore", host, **app)
            z.writestr(root + "ThirdPartyNotices.txt", "notices")
            if live:
                widget = root + "PlugIns/LagoonActivity.appex/"
                bundle(widget, "LagoonActivity", widget_id or host + ".activity",
                       NSExtension={"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"})
            if extra:
                z.writestr(root + extra, "unexpected")

    def check(self, variant):
        check_ipa(self.file, variant, "1.2.3-rc.4", "27")

    def test_both_packages(self):
        self.make_ipa()
        self.check("Core")
        self.make_ipa(live=True)
        self.check("Live")
        with self.assertRaises(ValueError):
            self.check("Core")

    def test_package_rejects_test_data_profiles_and_wrong_versions(self):
        for options in ({"extra": "Loopback.json"}, {"extra": "embedded.mobileprovision"},
                        {"extra": "_CodeSignature/CodeResources"}, {"extra": "../Other.app/Info.plist"},
                        {"extra": "PlugIns/Other.appex/Info.plist"}, {"flag": False}, {"build": "2"}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.make_ipa(**options)
                self.check("Core")

    def test_missing_or_wrong_live_support(self):
        for options in ({"live": True, "widget_id": "other"}, {"live": True, "flag": False}, {}):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.make_ipa(**options)
                self.check("Live")

    def test_untagged_review_and_explicit_tag_checks(self):
        with patch.object(archive, "git", return_value="123abc"):
            self.assertEqual(archive.version_for(), "0.1.0-dev.123abc")
            with patch.object(archive, "validate_notes") as validate:
                self.assertEqual(archive.version_for("v1.2.3-rc.4"), "1.2.3-rc.4")
                validate.assert_called_once()
        with self.assertRaises(ValueError):
            archive.version_for("v1.2.3-rc.4/other")
        with patch.object(archive, "git", side_effect=["tag", "head"]), self.assertRaises(ValueError):
            archive.version_for("v1.2.3")


if __name__ == "__main__":
    unittest.main()
