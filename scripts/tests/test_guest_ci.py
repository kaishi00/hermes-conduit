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

    def test_guest_files_and_the_gates_own_files(self):
        for path in ("Conduit/Services/Guests/RoomEnvelope.swift",
                     "Conduit/Views/Guests/OwnerGuestsModel.swift",
                     "Conduit/Services/GuestsClient.swift",
                     "ConduitTests/GuestAccessTests+Views.swift",
                     "ConduitTests/Fixtures/guest_vectors.json",
                     "project.yml", "scripts/guest-ci.py", "scripts/smoke-test-sources.py",
                     ".github/workflows/ci.yml"):
            self.commit(path, "unrelated")
            self.assertTrue(needs_guest(), path)

    def test_a_guest_line_added_edited_or_removed(self):
        path = "Conduit/Services/Push.swift"
        for body in ("GuestNotifications.handle()", "guestNotifications.handle(1)", "removed"):
            self.commit(path, body)
            self.assertTrue(needs_guest(), body)
        self.commit(path, "still unrelated")
        self.assertFalse(needs_guest())

    def test_a_change_beside_a_guest_line_counts_and_one_far_from_it_does_not(self):
        path = "Conduit/Services/AppState.swift"
        lines = ["guestSession.start()"] + [f"line {n}" for n in range(1, 60)]
        self.commit(path, "\n".join(lines))
        lines[10] = "edited"
        self.commit(path, "\n".join(lines))
        self.assertTrue(needs_guest())
        lines[40] = "edited"
        self.commit(path, "\n".join(lines))
        self.assertFalse(needs_guest())

    def test_a_change_inside_a_guest_declaration_counts(self):
        path = "Conduit/Views/RootView.swift"
        lines = ["struct GuestRoot {"] + [f"    let a{n} = {n}" for n in range(1, 60)] + ["}"]
        self.commit(path, "\n".join(lines))
        lines[40] = "    let edited = 1"
        self.commit(path, "\n".join(lines))
        self.assertTrue(needs_guest())

    def test_a_guest_strings_translation_counts_and_another_strings_does_not(self):
        path = "Conduit/Strings/Rooms.xcstrings"
        entry = '"%s": {\n' + "\n".join(f'"l{n}": "x"' for n in range(12)) + '\n"de": "%s"\n}\n'
        self.commit(path, '"Guests": {\n"de": "Gäste"\n}\n' + entry % ("Rooms", "Räume"))
        self.commit(path, '"Guests": {\n"de": "Die Gäste"\n}\n' + entry % ("Rooms", "Räume"))
        self.assertTrue(needs_guest())
        self.commit(path, '"Guests": {\n"de": "Die Gäste"\n}\n' + entry % ("Rooms", "Zimmer"))
        self.assertFalse(needs_guest())

    def test_unrelated_changes_still_build_only(self):
        for path in ("docs/Guests.md", "Conduit/Other.swift", "Conduit/Strings/Rooms.xcstrings"):
            self.commit(path, "other")
            self.assertFalse(needs_guest(), path)
