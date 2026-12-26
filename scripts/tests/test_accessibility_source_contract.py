"""VoiceOver contracts read from the Swift sources, on every PR.

A PR's Mac job only builds, and the app's own tests run nightly, so what can
be told from the source is checked here: a tap gesture VoiceOver can't see,
and a card that Hermes waits on drawn without being said. How it sounds needs
a phone (CONTRIBUTING.md, "VoiceOver and keyboard").
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCREENS = ("Conduit/Views", "Conduit/Cards")

# What makes a tap reachable, within the view's own modifiers around it.
REACHABLE = re.compile(
    r"\.accessibility(AddTraits|Action|AdjustableAction|Hidden|Element|Representation|ActivationPoint)\b"
)
BEFORE, AFTER = 12, 16

# Taps with another way to do the same, or that only put something away:
# "file: the line": why.
KNOWN = {
    "Conduit/Cards/RichReviewCardViews.swift: .onTapGesture(perform: onSelect)":
        "the whole tile is one button with the same action, further down",
    "Conduit/Views/Components/HTMLPreviewBlock.swift: .onTapGesture { openFullScreen() }":
        "PreviewPageAccessibility names the page and opens it",
    "Conduit/Views/Components/ReasoningEffortSteps.swift: .onTapGesture(coordinateSpace: .local) { location in":
        "the control is adjustable as a whole",
    "Conduit/Views/SelectionFixtureView.swift: .onTapGesture {}":
        "a test fixture, not a screen",
    "Conduit/Views/TranscriptView.swift: .onTapGesture {":
        "only puts the keyboard away",
}


def taps_out_of_reach(source: str) -> list[tuple[int, str]]:
    """(line number, text) of each onTapGesture with nothing near it that
    tells VoiceOver of the tap."""
    lines = source.split("\n")
    found = []
    for at, line in enumerate(lines):
        code = line.split("//")[0]
        if ".onTapGesture" not in code:
            continue
        near = "\n".join(l.split("//")[0] for l in lines[max(0, at - BEFORE): at + AFTER])
        if not REACHABLE.search(near):
            found.append((at + 1, line.strip()))
    return found


class TapGestures(unittest.TestCase):
    def test_every_tap_gesture_can_be_reached_with_voiceover(self):
        flagged = {}
        for folder in SCREENS:
            for path in sorted((ROOT / folder).rglob("*.swift")):
                name = path.relative_to(ROOT).as_posix()
                for number, text in taps_out_of_reach(path.read_text(encoding="utf-8")):
                    flagged[f"{name}: {text}"] = number
        new = {key: number for key, number in flagged.items() if key not in KNOWN}
        self.assertEqual(
            new, {},
            "A tap gesture is invisible to VoiceOver. Use a Button, or add .accessibilityAddTraits(.isButton) "
            "and .accessibilityAction. If the same can be done another way, add it to KNOWN and say how.",
        )
        self.assertEqual(set(KNOWN) - set(flagged), set(), "KNOWN lists taps that are gone")

    def test_a_bare_tap_is_found_and_a_named_one_is_not(self):
        bare = "Image(name)\n    .onTapGesture { pick() }\n"
        self.assertEqual(len(taps_out_of_reach(bare)), 1)
        self.assertEqual(taps_out_of_reach(bare + "    .accessibilityAddTraits(.isButton)\n"), [])
        self.assertEqual(taps_out_of_reach("// .onTapGesture { }\n"), [])
        self.assertEqual(len(taps_out_of_reach(bare + "    // .accessibilityAction { }\n")), 1)


class ReviewOptions(unittest.TestCase):
    def test_a_review_picture_says_it_can_be_picked_and_whether_it_is(self):
        source = (ROOT / "Conduit/Cards/RichReviewCardViews.swift").read_text(encoding="utf-8")
        panel = source.split("private func optionPanel(", 1)[1].split("\n    private func ", 1)[0]
        self.assertIn(".isButton, .isSelected", panel)
        self.assertIn(".accessibilityAction { choose(option.id, in: decision) }", panel)


class Waits(unittest.TestCase):
    """Each card Hermes waits on is said as it comes into the open chat."""

    def test_every_waiting_card_that_is_added_is_announced(self):
        source = (ROOT / "Conduit/Services/AppState+Clarify.swift").read_text(encoding="utf-8")
        for function in ("applyApprovalActivity", "applyClarifyActivity", "applyInputPromptActivity", "applyConnectionActivity"):
            body = source.split(f"func {function}(", 1)[1].split("\n    }\n", 1)[0]
            self.assertIn("announceWaiting(", body, function)


if __name__ == "__main__":
    unittest.main()
