"""Exercise the PR gate with actual merge-tree diffs, without GitHub or Xcode."""
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


needs_guest = runpy.run_path(str(Path(__file__).resolve().parents[1] / "guest-ci.py"))["needs_guest"]


class GuestGateTests(unittest.TestCase):
    def setUp(self):
        # A caller's Git hook may export an absolute GIT_DIR or index path.
        # Keep both fixture writes and selector reads inside the temporary repo.
        clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        env = patch.dict(os.environ, clean, clear=True)
        env.start()
        self.addCleanup(env.stop)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(tmp.name)
        subprocess.run(["git", "init", "-q"], check=True)
        self.commit("Conduit/Views/Login/LoginScreens.swift", "let open = GuestJoin()")

    def commit(self, path, body):
        file = Path(path)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(body, encoding="utf-8")
        subprocess.run(["git", "add", "."], check=True)
        subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                        "commit", "-qm", "test"], check=True)

    def test_paths_and_shared_code(self):
        for path in ("Conduit/Services/Guests/RoomEnvelope.swift",
                     "Conduit/Views/Guests/OwnerGuestsModel.swift",
                     "Conduit/Services/GuestsClient.swift",
                     "ConduitTests/GuestAccessTests+Views.swift",
                     "ConduitTests/Fixtures/guest_vectors.json",
                     ".github/workflows/ci.yml", "Conduit/Views/Login/LoginScreens.swift"):
            self.commit(path, "removed")
            self.assertTrue(needs_guest(), path)
        self.commit("Conduit/Services/Push.swift", "GuestNotifications.handle()")
        self.assertTrue(needs_guest())
        self.commit("Conduit/Other.swift", "unrelated")
        self.assertFalse(needs_guest())
        self.commit("Conduit/Strings/Rooms.xcstrings", '"Guests": {\n"de": "Gäste"\n}')
        self.assertTrue(needs_guest())
        self.commit("Conduit/Strings/Rooms.xcstrings", '"Guests": {\n"de": "Die Gäste"\n}')
        self.assertTrue(needs_guest())

    def test_unrelated_changes_still_build_only(self):
        for path in ("docs/Guests.md", "Conduit/Other.swift", "Conduit/Strings/Rooms.xcstrings"):
            self.commit(path, "other")
            self.assertFalse(needs_guest(), path)
