"""Check branding of native build inputs without changing the source checkout."""

from pathlib import Path
import tempfile
import unittest

import branding


class BrandingTest(unittest.TestCase):
    """Use a minimal staged tree matching the stock interface."""

    def test_installs_art_and_preserves_technical_and_upstream_references(self):
        with tempfile.TemporaryDirectory() as working:
            source = Path(working)
            originals = {
                "priv/static/favicon.ico": b"old root icon",
                "priv/static/images/brand/favicon.svg": b"old svg icon",
                "priv/static/images/brand/logo-with-text.png": b"old email art",
                "priv/static/images/readme/logo.svg": b"old README art",
                "lib/tymeslot_web/components/site_components.ex": b'''
    <a href="https://github.com/tymeslot/tymeslot">Tymeslot</a>
    alias Tymeslot.Profiles
    "Tell Tymeslot:"
    "Install the official Tymeslot plugin"
    "/invite @Tymeslot"
    "X-Tymeslot-Token"
    "TymeslotBooking"
''',
                "priv/gettext/fr/LC_MESSAGES/test.po": b'''
msgid "Welcome to Tymeslot"
msgstr "Bienvenue sur Tymeslot"

msgid "Install the official Tymeslot plugin"
msgstr "Plugin officiel Tymeslot"
''',
            }
            for name, contents in originals.items():
                path = source / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(contents)

            branding.apply(source)

            footer = (source / "lib/tymeslot_web/components/site_components.ex").read_text()
            self.assertIn('href="https://github.com/pavelsg/tymeslot">Dayrill</a>', footer)
            self.assertIn("alias Tymeslot.Profiles", footer)
            self.assertIn('"Tell Dayrill:"', footer)
            self.assertIn("the official Tymeslot plugin", footer)
            self.assertIn("/invite @Tymeslot", footer)
            self.assertIn("X-Tymeslot-Token", footer)
            self.assertIn("TymeslotBooking", footer)
            catalog = (source / "priv/gettext/fr/LC_MESSAGES/test.po").read_text()
            self.assertIn('msgid "Welcome to Dayrill"\nmsgstr "Bienvenue sur Dayrill"', catalog)
            self.assertIn('msgstr "Plugin officiel Tymeslot"', catalog)
            self.assertFalse((source / "priv/static/images/readme").exists())
            for installed, asset in (
                ("priv/static/favicon.ico", "favicon.ico"),
                ("priv/static/images/brand/favicon.svg", "logo.svg"),
                ("priv/static/images/brand/logo-with-text.png", "logo-with-text.png"),
            ):
                self.assertEqual((source / installed).read_bytes(), (branding.ASSETS / asset).read_bytes())
