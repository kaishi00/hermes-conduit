"""VoiceOver contracts read from the Swift sources, on every PR.

A PR's Mac job only builds, and the app's own tests run nightly, so what can
be told from the source is checked here: a tap gesture VoiceOver can't see,
and a chat that no longer says what waits in it. How it sounds needs
a phone (CONTRIBUTING.md, "VoiceOver and keyboard").
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCREENS = ("Conduit/Views", "Conduit/Cards")

# What makes a tap reachable, within the view's own modifiers around it.
# VoiceOver's double-tap reaches a tap gesture by itself; what has to be there
# is that it can be pressed.
REACHABLE = re.compile(
    r"\.accessibility(Action|Actions|AdjustableAction|Hidden|Representation)\b"
    r"|\.accessibilityAddTraits\([^\n]*\.is(Button|Link)\b"
)
BEFORE, AFTER = 12, 16

# Taps with another way to do the same, or that only put something away:
# "file: the line": why.
KNOWN = {
    "Conduit/Cards/FloatingLiveCardOverlay.swift: .onTapGesture { onOpenChat(state) }":
        "the card's header has the Open Chat button",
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
            "A tap gesture is invisible to VoiceOver. Use a Button, or add .accessibilityAddTraits(.isButton), "
            "and .accessibilityAction when it isn't one tap in the middle. If the same can be done another way, add it to KNOWN and say how.",
        )
        self.assertEqual(set(KNOWN) - set(flagged), set(), "KNOWN lists taps that are gone")

    def test_a_bare_tap_is_found_and_a_named_one_is_not(self):
        bare = "Image(name)\n    .onTapGesture { pick() }\n"
        self.assertEqual(len(taps_out_of_reach(bare)), 1)
        self.assertEqual(taps_out_of_reach(bare + "    .accessibilityAction { pick() }\n"), [])
        self.assertEqual(taps_out_of_reach(bare + "    .accessibilityAddTraits(.isButton)\n"), [])
        # A name, or being a picture, doesn't say that it can be pressed.
        self.assertEqual(len(taps_out_of_reach(bare + "    .accessibilityElement()\n    .accessibilityAddTraits(.isImage)\n")), 1)
        self.assertEqual(taps_out_of_reach("// .onTapGesture { }\n"), [])
        self.assertEqual(len(taps_out_of_reach(bare + "    // .accessibilityAction { }\n")), 1)


def hidden_buttons(source: str) -> list[int]:
    """Lines where a view hides its parts from VoiceOver with a button, a menu
    or a tap among them, and offers no action in their place."""
    lines = [line.split("//")[0] for line in source.split("\n")]
    indent = lambda text: len(text) - len(text.lstrip())
    found = []
    for at, line in enumerate(lines):
        if ".accessibilityElement(children: .ignore)" not in line:
            continue
        depth = indent(line)
        above, below = [], []
        for text in reversed(lines[:at]):
            starts = indent(text) == depth and not text.strip().startswith((".", "}", ")"))
            if text.strip() and indent(text) < depth:
                break
            above.append(text)
            # The view the modifiers are on: a Button is named by them, not hidden.
            if text.strip() and starts:
                above.pop()
                break
        for text in lines[at + 1:]:
            # The next view's actions aren't this one's.
            if text.strip() and (indent(text) < depth or indent(text) == depth and not text.strip().startswith((".", "}", ")"))):
                break
            below.append(text)
        chain = "\n".join(above + below)
        if re.search(r"^\s*(Button|Menu)\b|\.onTapGesture", "\n".join(above), re.M) and not re.search(
            r"\.accessibility(Action|Actions|AdjustableAction|Representation)\b|\.richSourceAction\(", chain
        ):
            found.append(at + 1)
    return found


class HiddenButtons(unittest.TestCase):
    def test_no_view_hides_its_button_from_voiceover(self):
        flagged = [
            f"{path.relative_to(ROOT).as_posix()}:{number}"
            for folder in SCREENS
            for path in sorted((ROOT / folder).rglob("*.swift"))
            for number in hidden_buttons(path.read_text(encoding="utf-8"))
        ]
        self.assertEqual(
            flagged, [],
            "children: .ignore hides the button inside from VoiceOver. Make the whole view the button, or add "
            ".accessibilityAction(named:) with what it does.",
        )

    def test_a_hidden_button_is_found_and_one_offered_as_an_action_is_not(self):
        hidden = (
            "        ZStack {\n            Button { retry() } label: { Text(words) }\n        }\n"
            "        .accessibilityElement(children: .ignore)\n        .accessibilityLabel(name)\n"
        )
        self.assertEqual(hidden_buttons(hidden), [4])
        self.assertEqual(hidden_buttons(hidden + "        .accessibilityAction { retry() }\n"), [])
        self.assertEqual(hidden_buttons(hidden + "        Text(other).accessibilityAction { unrelated() }\n"), [4])
        whole = "        Button { open() } label: {\n            Image(name)\n        }\n        .accessibilityElement(children: .ignore)\n"
        self.assertEqual(hidden_buttons(whole), [])


class ReviewOptions(unittest.TestCase):
    def test_a_review_picture_is_a_button_that_says_whether_it_is_picked(self):
        source = (ROOT / "Conduit/Cards/RichReviewCardViews.swift").read_text(encoding="utf-8")
        panel = source.split("private func optionPanel(", 1)[1].split("\n    private func ", 1)[0]
        self.assertNotIn(".onTapGesture", panel)
        self.assertIn(".accessibilityAddTraits(selected ? .isSelected : [])", panel)


class OpenChat(unittest.TestCase):
    """The open chat says what it waits on and each reply that ends."""

    def test_the_chat_screen_has_its_announcer(self):
        chat = (ROOT / "Conduit/Views/ChatView.swift").read_text(encoding="utf-8")
        self.assertIn(".modifier(OpenChatAnnouncer(", chat)

    def test_every_kind_of_card_that_waits_has_words(self):
        source = (ROOT / "Conduit/Services/ChatAnnouncements.swift").read_text(encoding="utf-8")
        waiting = source.split("static func waiting(", 1)[1].split("\n    }\n", 1)[0]
        for card in ("message.approval", "message.clarify", "message.inputPrompt", "message.connection"):
            self.assertIn(card, waiting)


if __name__ == "__main__":
    unittest.main()
