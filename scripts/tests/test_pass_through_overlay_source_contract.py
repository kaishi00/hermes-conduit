"""Linux source-contract checks for hosted UIKit overlays; not runtime evidence.

A UIKit view hosted in SwiftUI (a UIViewRepresentable or
UIViewControllerRepresentable) over other content took every touch on iOS 17
while it was meant to be invisible, even with its UIKit views passing touches
through by `hitTest`: the Bot Chat cover over the chat left the composer,
the transcript's scroll and every row button dead there (App Store review,
iOS 17.7, 2026-11-29). CI runs no iOS 17 simulator, so these hold the rule in
the source: such an overlay is turned off on the SwiftUI side too, by
`allowsHitTesting`, while it should take no touches.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Conduit"
SCREEN = SOURCES / "Views/V2/V2ConversationScreen.swift"
COVER = SOURCES / "Views/V2/BotChatCoverFade.swift"

# A UIView that hands a touch on itself to whatever is under it.
PASS_THROUGH = re.compile(r"override func hitTest\([^)]*\)[^{]*\{[^}]*===?\s*self\s*\?\s*nil", re.S)


class PassThroughOverlaySourceContractTests(unittest.TestCase):
    def test_the_bot_chat_cover_takes_touches_only_while_it_shows(self):
        screen = SCREEN.read_text()
        start = screen.index("BotChatCoverHost(")
        call = screen[start:screen.index("\n        }\n", start)]
        self.assertIn(".modifier(BotChatCoverTakesTouches(shown: coverFade.shown))", call)
        cover = COVER.read_text()
        modifier = cover[cover.index("struct BotChatCoverTakesTouches"):]
        modifier = modifier[:modifier.index("\n}\n")]
        self.assertIn("content.allowsHitTesting(shown.covers)", modifier)

    def test_every_pass_through_view_is_gated_on_the_swiftui_side(self):
        found = []
        for path in sorted(SOURCES.rglob("*.swift")):
            source = path.read_text(errors="replace")
            if not PASS_THROUGH.search(source):
                continue
            found.append(path)
            with self.subTest(file=str(path.relative_to(ROOT))):
                self.assertIn(
                    "allowsHitTesting(", source,
                    "a hosted UIKit view passing touches through by hitTest still takes "
                    "them all on iOS 17: gate it with allowsHitTesting where SwiftUI "
                    "places it, in the same file",
                )
        self.assertIn(COVER, found, "the pattern should still find the Bot Chat cover")


if __name__ == "__main__":
    unittest.main()
