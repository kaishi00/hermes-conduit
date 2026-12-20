"""Linux source-contract checks for the guest composer's microphone (guest access stage 3).

The voice recorder is shared with the full app's composers. A guest chat acts
only on a take it started: closing a guest chat, or holding and letting go of
its mic, never stops, sends or throws away a recording another chat owns.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
COMPOSER = ROOT / "Conduit/Views/Guests/GuestComposer.swift"


class GuestComposerRecorderOwnership(unittest.TestCase):
    def setUp(self):
        self.source = COMPOSER.read_text()

    def test_take_ownership_is_tracked(self):
        self.assertIn("private var ownsTake: Bool", self.source)
        self.assertRegex(self.source, r"recorder\.sessionID\s*==\s*takeSession")

    def test_closing_cancels_only_its_own_take(self):
        disappear = re.search(r"\.onDisappear\s*\{[^\n]*\}", self.source)
        self.assertIsNotNone(disappear)
        self.assertIn("ownsTake", disappear.group(0))

    def test_finishing_checks_ownership_first(self):
        body = self.source.split("private func finishRecording() async {", 1)[1]
        before_stop = body.split("recorder.", 1)[0]
        self.assertIn("guard ownsTake else { return }", before_stop)

    def test_ownership_is_checked_again_after_each_wait(self):
        body = self.source.split("private func finishRecording() async {", 1)[1].split("\n    }\n", 1)[0]
        for mutation in ("recorder.cancel()", "await recorder.stop()"):
            before = body.split(mutation, 1)[0]
            last_wait = max(before.rfind("await "), 0)
            self.assertIn("ownsTake", before[last_wait:], mutation)

    def test_failed_start_still_shows_why(self):
        # A failed start resets the recorder's session before it sets the error.
        self.assertRegex(self.source, r"takeSession != nil && \(ownsTake \|\| recorder\.sessionID == nil\)")
        self.assertIn("if showsRecorderError, let error = recorder.errorMessage", self.source)

    def test_photo_picker_counts_staged_files(self):
        self.assertRegex(self.source, r"maxSelectionCount:\s*max\(1,\s*GuestFilesProtocol\.maxFilesPerSend\s*-\s*uploads\.items\.count\)")


if __name__ == "__main__":
    unittest.main()
