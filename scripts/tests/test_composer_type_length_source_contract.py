"""Linux source-contract checks for issue 4539; not a stack measurement.

iOS 27 decodes a view's type on the main thread's stack as the view first
draws. The composer's type, spelled out whole, ran that stack past its end
as a chat opened (builds 301 to 306, iPhone and iPad). ComposerBar and the
room's GroupRoomComposer cut their modifier chains into stages, each
starting from an erased `AnyView`, so no one type is long. These read the source for that cut. Only a device shows
whether the stack holds.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
BAR = ROOT / "Conduit/Views/Components/ComposerBar.swift"
ROOM = ROOT / "Conduit/Views/Components/GroupRoomComposer.swift"

STAGES = (
    "layoutStage",
    "requestStage",
    "voiceStage",
    "lifecycleStage",
    "sessionStage",
    "readsStage",
    "chromeStage",
)

ROOM_STAGES = ("chromeStage", "handlerStage", "pickerStage")

# Headroom over today's longest stage (11 modifiers, layoutStage and
# chromeStage). Past this, cut another stage.
MAX_MODIFIERS_PER_STAGE = 14


def stage_bodies(source, stages=STAGES):
    """Each stage function's text, up to the end of the function."""
    bodies = {}
    for name in stages:
        header = "private func {0}(_ content: AnyView) -> some View {{".format(name)
        start = source.index(header)
        end = source.index("\n    }\n", start)
        bodies[name] = source[start:end]
    return bodies


class ComposerTypeLengthSourceContractTests(unittest.TestCase):
    def setUp(self):
        self.source = BAR.read_text()

    def test_each_stage_starts_from_an_erased_view_and_stays_short(self):
        for name, body in stage_bodies(self.source).items():
            modifiers = len(re.findall(r"^        \.", body, flags=re.MULTILINE))
            self.assertGreater(modifiers, 0, name)
            self.assertLessEqual(modifiers, MAX_MODIFIERS_PER_STAGE, name)

    def test_the_composer_goes_through_every_stage(self):
        self.assertIn(
            "return voiceStage(AnyView(requestStage(AnyView(layoutStage(AnyView(content))))))",
            self.source,
        )
        self.assertIn(
            "readsStage(AnyView(sessionStage(AnyView(lifecycleStage(AnyView(composerWithRequestHandlers))))))",
            self.source,
        )
        self.assertIn("chromeStage(AnyView(composerStack))", self.source)
        self.assertIn("AnyView(composerFieldRow)", self.source)

    def test_the_room_composer_is_cut_the_same_way(self):
        room = ROOM.read_text()
        self.assertIn(
            "pickerStage(AnyView(handlerStage(AnyView(chromeStage(AnyView(stack))))))",
            room,
        )
        for name, body in stage_bodies(room, ROOM_STAGES).items():
            modifiers = len(re.findall(r"^        \.", body, flags=re.MULTILINE))
            self.assertGreater(modifiers, 0, name)
            self.assertLessEqual(modifiers, MAX_MODIFIERS_PER_STAGE, name)

    def test_both_glass_branches_hold_the_named_content(self):
        handlers = self.source[self.source.index("private var composerWithRequestHandlers"):]
        handlers = handlers[: handlers.index("\n    }\n")]
        self.assertEqual(handlers.count("ComposerGlassContent(bar: self)"), 2)
        self.assertNotIn("composerContent", handlers)


if __name__ == "__main__":
    unittest.main()
