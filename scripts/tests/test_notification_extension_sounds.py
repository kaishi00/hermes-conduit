"""iOS plays a sound a notification extension set from the extension's own files,
so ConduitNotificationService carries each folder of sounds it can name. The app's
unit tests can't see that: their nightly build has no extensions."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class NotificationExtensionSoundsTest(unittest.TestCase):
    def test_the_extension_carries_the_sounds_it_sets(self):
        project = (ROOT / "project.yml").read_text(encoding="utf-8")
        target = re.search(r"^  ConduitNotificationService:\n(.*?)(?=^  \S|\Z)", project, re.M | re.S).group(1)
        for folder in ("Conduit/Resources/NotificationSounds", "Conduit/Resources/GuestReminderRing"):
            self.assertRegex(target, rf"- path: {folder}\n\s+buildPhase: resources")
            self.assertTrue(any((ROOT / folder).iterdir()), folder)


if __name__ == "__main__":
    unittest.main()
