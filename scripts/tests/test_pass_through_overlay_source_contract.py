"""Linux source-contract checks for hosted UIKit overlays; not runtime evidence.

A UIKit view hosted in SwiftUI (a UIViewRepresentable or
UIViewControllerRepresentable) over other content took every touch on iOS 17
while it was meant to be invisible, even with its UIKit views passing touches
through by `hitTest`: the Bot Chat cover over the chat left the composer,
the transcript's scroll and every row button dead there (App Store review,
iOS 17.7, 2026-11-29). CI runs no iOS 17 simulator, so these hold the rule in
the source: such an overlay is turned off on the SwiftUI side too, by
`allowsHitTesting`, while it should take no touches, and every UIView that
passes touches through is listed with why it's safe.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Conduit"
SCREEN = SOURCES / "Views/V2/V2ConversationScreen.swift"
COVER = SOURCES / "Views/V2/BotChatCoverFade.swift"

HIT_TEST = re.compile(r"override func hitTest\(")

# Every hitTest override in the app that deliberately answers nil where
# super would have answered the view itself, so the touch goes to whatever is
# under it (found by its text: a literal or ternary nil), with why it's safe
# on iOS 17. One at the root of a SwiftUI representable that stays mounted
# over other content while it should take no touches needs an
# allowsHitTesting gate where SwiftUI places it.
# Keyed by file and the class whose hitTest it is, so a second one in a
# reviewed file is new too.
REVIEWED = {
    ("Conduit/Views/V2/BotChatCoverFade.swift", "PassThroughView"):
        "the Bot Chat cover's root; gated by BotChatCoverTakesTouches (checked below)",
    ("Conduit/Views/Components/ImageGalleryViewer.swift", "ImageGalleryBarView"):
        "the gallery's chrome, inside the gallery's own UIKit view controller",
    ("Conduit/Views/Components/MarkdownSelectionHandles.swift", "MarkdownSelectionHandleContainerView"):
        "the cross-block selection chrome's root (a representable over the chat), mounted "
        "only while a selection shows (MarkdownSelectionChromeRoot), never hidden in place",
}
# The type a hitTest belongs to: the nearest class or extension declared
# before it ("class var" and "class func" aren't declarations).
DECLARATION = re.compile(r"\b(?:class|extension)\s+(?!var\b|func\b|let\b)(\w+)")


def braced(source, start):
    """The text from `start` through the brace that closes the first one after it."""
    opening = source.index("{", start)
    depth = 0
    for index in range(opening, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"unbalanced braces after offset {start}")


def pass_through_classes(source):
    """The classes in `source` whose hitTest override can answer nil."""
    names = []
    for match in HIT_TEST.finditer(source):
        if re.search(r"\breturn\s+nil\b|[?:]\s*nil\b", braced(source, match.start())):
            classes = DECLARATION.findall(source[:match.start()])
            names.append(classes[-1] if classes else "?")
    return names


def call_end(source, start):
    """The offset just past the parenthesis that closes the call at `start`."""
    depth = 0
    for index in range(source.index("(", start), len(source)):
        if source[index] == "(":
            depth += 1
        elif source[index] == ")":
            depth -= 1
            if depth == 0:
                return index + 1
    raise AssertionError(f"unbalanced parentheses after offset {start}")


def without_comments(text):
    return re.sub(r"//[^\n]*", "", text)


class PassThroughOverlaySourceContractTests(unittest.TestCase):
    def test_the_bot_chat_cover_takes_touches_only_while_it_shows(self):
        screen = SCREEN.read_text()
        start = screen.find("BotChatCoverHost(")
        if start == -1:
            self.fail("V2ConversationScreen no longer places BotChatCoverHost: update this check")
        following = without_comments(screen[call_end(screen, start):]).lstrip()
        self.assertTrue(
            following.startswith(".modifier(BotChatCoverTakesTouches(shown: coverFade.shown))"),
            "the cover's host is gated by BotChatCoverTakesTouches right where it's placed",
        )
        # The gate first, then the whole screen: with the full-bleed modifier
        # gone, or moved inside the gate, the cover's backdrop stops at the
        # safe area and leaves the top and side strips uncovered (issue
        # 4226); the layout test builds a probe of its own, so only this
        # sees the screen's chain.
        gate = ".modifier(BotChatCoverTakesTouches(shown: coverFade.shown))"
        after_gate = following[len(gate):].lstrip()
        self.assertTrue(
            after_gate.startswith(".modifier(BotChatCoverFullBleed())"),
            "the gated cover is given the whole screen by BotChatCoverFullBleed, outside the gate",
        )
        self.assertEqual(
            without_comments(screen).count("BotChatCoverFullBleed()"), 1,
            "BotChatCoverFullBleed is applied once, to the gated cover",
        )
        cover = COVER.read_text()
        start = cover.find("struct BotChatCoverFullBleed")
        if start == -1:
            self.fail("BotChatCoverFullBleed is gone: the cover stops at the safe area (issue 4226)")
        self.assertIn("content.ignoresSafeArea()", braced(cover, start))
        start = cover.find("struct BotChatCoverTakesTouches")
        if start == -1:
            self.fail("BotChatCoverTakesTouches is gone: the hidden cover takes every touch on iOS 17")
        self.assertIn("content.allowsHitTesting(shown.covers)", braced(cover, start))

    def test_every_pass_through_view_is_reviewed(self):
        found = set()
        for path in sorted(SOURCES.rglob("*.swift")):
            for name in pass_through_classes(path.read_text(errors="replace")):
                found.add((str(path.relative_to(ROOT)), name))
        for view in sorted(found - REVIEWED.keys()):
            with self.subTest(view=view):
                self.fail(
                    "a UIView whose hitTest passes touches through: hosted at the root of a "
                    "SwiftUI representable over other content, it still takes them all on "
                    "iOS 17, so review it (gate it with allowsHitTesting where SwiftUI places "
                    "it, if it's one), then add it to REVIEWED with why it's safe"
                )
        self.assertEqual(sorted(REVIEWED.keys() - found), [],
                         "a reviewed view no longer passes touches through: drop it from REVIEWED")


if __name__ == "__main__":
    unittest.main()
