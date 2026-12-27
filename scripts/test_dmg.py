import plistlib
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

if __package__:
    from . import build, dmg
else:
    import build
    import dmg


class FinderLayoutTests(unittest.TestCase):
    def test_template_round_trip(self):
        # The reference Alias was checked independently in Finder.
        self.assertEqual(dmg.layout_for_volume("Bear 0.0.0"), dmg.TEMPLATE.read_bytes())

    def test_version_changes_rewrite_alias_and_preserve_layout(self):
        for volume in ("Bear 1.1.0", "Bear 10.1.0", "Bear 65534.65534.65534"):
            with self.subTest(volume=volume):
                data = dmg.layout_for_volume(volume)
                dmg.validate_layout(data, volume)
                self.assertIn(volume.encode("utf-16be"), data)
                self.assertIn(b"/Volumes/" + volume.encode(), data)
                self.assertIn(volume.encode() + b":.background:\0install.svg", data)
                self.assertIn(b"/.background/install.svg", data)
                self.assertNotIn(b"Bear 0.0.0", data)
                self.assertNotIn(b"/Users/", data)
                self.assertNotIn(b"/Volumes/dmg.", data)
                self.assertEqual(data, dmg.layout_for_volume(volume))
                with self.assertRaises(ValueError):
                    dmg.validate_layout(data, "Bear 1.1.1")

    def test_rejects_broken_structure_and_wrong_finder_settings(self):
        volume = "Bear 1.1.0"
        data = dmg.layout_for_volume(volume)
        with self.assertRaises(ValueError):
            dmg.validate_layout(data[:100], volume)
        for old, new in (
            (b"Bud1", b"Bad1"),
            (b"DSDB", b"DSXX"),
            (b"icvpblob", b"icvplong"),
            (b"icnv", b"lsvw"),
            (b"660, 400", b"640, 400"),
            (struct.pack(">d", 128), struct.pack(">d", 100)),
            (struct.pack(">d", 16), struct.pack(">d", 12)),
            (struct.pack(">II", 165, 180), struct.pack(">II", 160, 180)),
            (struct.pack(">II", 495, 180), struct.pack(">II", 495, 181)),
            (b"/.background/install.svg", b"/.background/missing.svg"),
            (b"/Volumes/Bear 1.1.0", b"/Volumes/Bear 1.0.0"),
        ):
            with self.subTest(field=old):
                self.assertIn(old, data)
                with self.assertRaises(ValueError):
                    dmg.validate_layout(data.replace(old, new, 1), volume)

    def test_failed_last_image_does_not_publish_partial_release(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(build, "ROOT", Path(tmp)), \
                patch.object(build, "build_macos_app"), patch.object(build.sys, "platform", "darwin"), \
                patch.object(build, "create_dmg", side_effect=lambda app, image, volume: image.touch()), \
                patch.object(build, "verify_dmg", side_effect=[None, None, ValueError("bad layout")]) as verify:
            with self.assertRaisesRegex(ValueError, "bad layout"):
                build.macos_release("10.20.30", ad_hoc=True)
            self.assertEqual(verify.call_args.args[1], "Bear 10.20.30")
            self.assertEqual(list((Path(tmp) / ".release").iterdir()), [])


@unittest.skipUnless(sys.platform == "darwin", "requires macOS disk images")
class DiskImageTests(unittest.TestCase):
    def check_image(self, volume):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = root / "source/Bear.app"
            executable = bundle / "Contents/MacOS/Bear"
            executable.parent.mkdir(parents=True)
            executable.write_text("#!/bin/sh\nexit 0\n")
            executable.chmod(0o755)
            info = {"CFBundleExecutable": "Bear", "CFBundleIdentifier": "iuxt.bear",
                    "CFBundleShortVersionString": volume.split()[-1], "CFBundlePackageType": "APPL"}
            (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            image = root / "test.dmg"
            dmg.create_dmg(bundle, image, volume)
            dmg.verify_dmg(image, volume)

    def test_create_dmg(self):
        if not dmg.find_create_dmg():
            self.skipTest("Homebrew create-dmg unavailable")
        self.check_image("Bear 1.1.0")

    def test_hdiutil_fallback(self):
        with patch.object(dmg, "find_create_dmg", return_value=None):
            self.check_image("Bear 10.20.30")


if __name__ == "__main__":
    unittest.main()
