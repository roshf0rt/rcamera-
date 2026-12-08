import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
import zipfile

spec = importlib.util.spec_from_file_location("make_rwater_source", Path(__file__).with_name("make_rwater_source.py"))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class FeatherSourceTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.ipa = Path(self.directory.name) / "test.ipa"

    def archive(self, **overrides):
        # A ZIP fixture for metadata tests, never a build or a deliverable IPA.
        info = {
            "CFBundleIdentifier": "com.rcamera.rwater",
            "CFBundleExecutable": "RWater",
            "CFBundleShortVersionString": "0.1.140",
            "CFBundleVersion": "140",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "MinimumOSVersion": "17.0",
        }
        info.update(overrides)
        with zipfile.ZipFile(self.ipa, "w") as archive:
            archive.writestr("Payload/RWater.app/Info.plist", plistlib.dumps(info))
            archive.writestr("Payload/RWater.app/RWater", b"metadata-test-fixture")

    def test_source_uses_real_ipa_version_size_and_release_asset(self):
        self.archive()
        source = module.make_source(self.ipa, "roshf0rt/rcamera-", "rwater-latest", "RWater-0.1.140.ipa", "2026-12-08T16:00:00Z")
        app = source["apps"][0]
        self.assertEqual(app["version"], "0.1.140")
        self.assertEqual(app["size"], self.ipa.stat().st_size)
        self.assertEqual(app["bundleIdentifier"], "com.rcamera.rwater")
        self.assertEqual(app["downloadURL"], "https://github.com/roshf0rt/rcamera-/releases/download/rwater-latest/RWater-0.1.140.ipa")
        self.assertEqual(source["sourceURL"], "https://github.com/roshf0rt/rcamera-/releases/download/rwater-latest/rwater.json")

    def test_rejects_rcamera_instead_of_publishing_it_as_rwater(self):
        self.archive(CFBundleIdentifier="com.rcamera.app")
        with self.assertRaisesRegex(ValueError, "not RWater"):
            module.make_source(self.ipa, "roshf0rt/rcamera-", "rwater-latest", "RWater.ipa")

    def test_rejects_a_simulator_build(self):
        self.archive(CFBundleSupportedPlatforms=["iPhoneSimulator"])
        with self.assertRaisesRegex(ValueError, "device build"):
            module.make_source(self.ipa, "roshf0rt/rcamera-", "rwater-latest", "RWater.ipa")

    def test_rejects_an_archive_without_an_executable(self):
        self.archive(CFBundleExecutable="Missing")
        with self.assertRaisesRegex(ValueError, "no application executable"):
            module.make_source(self.ipa, "roshf0rt/rcamera-", "rwater-latest", "RWater.ipa")


if __name__ == "__main__":
    unittest.main()
