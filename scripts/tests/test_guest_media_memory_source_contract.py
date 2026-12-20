"""Linux source-contract checks for the guest chat's pictures (guest access stage 3).

An owner may send pictures up to 16 MB, and a guest may pick a long video.
The guest views decode pictures as small copies off the main actor and take
picked photos and videos as files, so neither is ever held whole in memory.
"""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
GUEST_VIEWS = sorted((ROOT / "Conduit/Views/Guests").glob("*.swift"))


class GuestMediaMemorySourceContract(unittest.TestCase):
    def test_guest_views_exist(self):
        self.assertTrue(GUEST_VIEWS)

    def test_no_full_size_picture_decodes(self):
        for path in GUEST_VIEWS:
            with self.subTest(path=path.name):
                self.assertNotIn("UIImage(contentsOfFile:", path.read_text())

    def test_picked_media_never_loads_as_data(self):
        for path in GUEST_VIEWS:
            with self.subTest(path=path.name):
                self.assertNotIn("loadTransferable(type: Data.self)", path.read_text())


if __name__ == "__main__":
    unittest.main()
