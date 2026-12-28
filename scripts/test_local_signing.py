import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

if __package__:
    from . import build
else:
    import build


class LocalSigningTests(unittest.TestCase):
    def test_identity_precedence_and_missing_configuration(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(build, "ROOT", Path(tmp)), \
                patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(build.local_signing_identity())
            identity = Path(tmp) / ".dev-build/signing-identity"
            identity.parent.mkdir()
            identity.write_text("local certificate\n")
            self.assertEqual(build.local_signing_identity(), "local certificate")
            os.environ["BEAR_LOCAL_SIGN_IDENTITY"] = "override"
            self.assertEqual(build.local_signing_identity(), "override")
            for invalid in (" ", "-"):
                os.environ["BEAR_LOCAL_SIGN_IDENTITY"] = invalid
                with self.assertRaises(ValueError):
                    build.local_signing_identity()

    def test_local_image_keeps_build_files_out_and_skips_install(self):
        def package(bundle, image, volume):
            self.assertEqual(list(bundle.parent.iterdir()), [bundle])
            self.assertNotEqual(bundle.parent, image.parent)
            image.touch()

        with tempfile.TemporaryDirectory() as tmp, patch.object(build, "ROOT", Path(tmp)), \
                patch.object(build.sys, "platform", "darwin"), \
                patch.object(build, "local_signing_identity", return_value="local certificate"), \
                patch.object(build, "build_macos_app", side_effect=lambda app, *a, **kw: app.mkdir(parents=True)) as app, \
                patch.object(build, "create_dmg", side_effect=package), patch.object(build, "verify_dmg"), \
                patch.object(build, "run") as run, patch.object(build, "install_app") as install:
            build.macos_local("1.2.3", dmg=True)
            self.assertEqual(app.call_args.kwargs["identity"], "local certificate")
            self.assertTrue(app.call_args.kwargs["development"])
            self.assertIn("local certificate", run.call_args_list[0].args)
            self.assertEqual(len(list((Path(tmp) / ".dev-build").glob("*.dmg"))), 1)
            install.assert_not_called()

    def test_development_release_signs_all_apps_and_images_without_notarization(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(build, "ROOT", Path(tmp)), \
                patch.object(build.sys, "platform", "darwin"), \
                patch.object(build, "local_signing_identity", return_value="development certificate"), \
                patch.object(build, "build_macos_app") as app, patch.object(build, "notarize") as notarize, \
                patch.object(build, "create_dmg", side_effect=lambda bundle, dmg, volume: dmg.touch()), \
                patch.object(build, "verify_dmg"), patch.object(build, "run") as run:
            build.macos_release("1.2.3", ad_hoc=False, development=True)
            self.assertEqual([c.kwargs["arch"] for c in app.call_args_list], list(build.RELEASE_TARGETS))
            for call in app.call_args_list:
                self.assertTrue(call.kwargs["development"])
                self.assertEqual(call.kwargs["identity"], "development certificate")
            sign = [c.args for c in run.call_args_list if "--sign" in c.args]
            self.assertEqual(len(sign), 3)
            for command in sign:
                self.assertIn("development certificate", command)
                self.assertIn("--timestamp=none", command)
            notarize.assert_not_called()

    def test_development_release_fails_without_identity(self):
        with patch.object(build.sys, "platform", "darwin"), \
                patch.object(build, "local_signing_identity", return_value=None):
            with self.assertRaisesRegex(ValueError, "signing identity"):
                build.macos_release("1.2.3", ad_hoc=False, development=True)
