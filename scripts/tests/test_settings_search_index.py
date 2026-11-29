"""Settings search's index (docs/FEATURE_MAP.md, Settings search).

Conduit/Views/SettingsSearchIndex.swift is read from the Settings pages'
sources by scripts/settings_search_index.py, so it can't drift from the
cards they draw: these fail while it's behind them, or names a key its
table doesn't have. They read source, not a running app: landing on a card
is checked on a simulator or a device.
"""

from pathlib import Path
import importlib.util
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "settings_search_index.py"


def load():
    spec = importlib.util.spec_from_file_location("settings_search_index", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SettingsSearchIndexTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.index = load()
        cls.cards = cls.index.build(str(ROOT))

    def test_generated_file_is_current(self):
        current = (ROOT / self.index.OUTPUT).read_text(encoding="utf-8")
        self.assertEqual(
            current, self.index.render(self.cards),
            "SettingsSearchIndex.swift is behind the Settings pages: "
            "run python3 scripts/settings_search_index.py write")

    def test_every_key_is_in_its_table(self):
        self.assertEqual(self.index.problems(str(ROOT), self.cards), [])

    def card(self, page, title):
        for card in self.cards:
            if card[0] == page and card[1][0] == title:
                return card
        self.fail(f"no card “{title}” on .{page}")

    def test_cards_and_their_rows_are_found(self):
        page, title, within, rows = self.card("voice", "Conversation")
        self.assertIn(("Push to talk", None), rows)
        self.assertEqual(within, ())
        # A card on a page a row opens names the card the row is in.
        _page, _title, within, _rows = self.card("chat", "Suggested replies")
        self.assertEqual([w[0] for w in within], ["Predictive"])

    def test_what_a_page_presents_over_itself_is_left_out(self):
        # Capabilities' cards are in its sheets and the pages its rows open,
        # none of them in a card on the page itself.
        self.assertFalse([c for c in self.cards if c[0] == "capabilities"])

    def test_string_titles_are_shown_as_written(self):
        # ConduitSettingsSection takes a String: a bare literal isn't a key.
        _page, title, _within, _rows = self.card("about", "Hermes Conduit")
        self.assertEqual(title[1], self.index.VERBATIM)

    def test_the_parser_reads_nesting_presentations_and_links(self):
        source = '''
struct Page: View {
    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Outer", table: .settings), symbol: "a", tint: .red) {
            Toggle("Row one", isOn: $one)
            NavigationLink { Sub() } label: { SettingsLinkRow(title: "Open sub") }
        }
        NavigationLink { Lost() } label: { Text("x") }
        .sheet(isPresented: $shown) { Presented() }
    }
}
struct Sub: View {
    var body: some View {
        ConduitSettingsSection(title: "Inner", symbol: "b", tint: .red) {
            Toggle(isOn: $two) { Text("Row two") }
        }
    }
}
struct Lost: View { var body: some View { ConduitSettingsSection(title: "Lost", symbol: "c", tint: .red) {} } }
struct Presented: View { var body: some View { ConduitSettingsSection(title: "Presented", symbol: "c", tint: .red) {} } }
'''
        i = self.index
        sections = i.sections_in(source, 0, len(source))
        self.assertEqual([s[0] for s in sections], [
            ("Outer", "settings"), ("Inner", i.VERBATIM), ("Lost", i.VERBATIM), ("Presented", i.VERBATIM)])
        outer = sections[0]
        self.assertEqual(i.controls_in(source, outer[1], outer[2]), [("Row one", None), ("Open sub", i.VERBATIM)])
        inner = sections[1]
        self.assertEqual(i.controls_in(source, inner[1], inner[2]), [("Row two", None)])
        presented = i.presented_in(source, 0, len(source))
        self.assertTrue(any(a <= source.index("Presented()") <= b for a, b in presented))
        links = i.links_in(source, 0, len(source))
        self.assertTrue(any(a <= source.index("Lost()") <= b for a, b in links))
        self.assertTrue(any(a <= source.index("Sub()") <= b for a, b in links))


if __name__ == "__main__":
    unittest.main()
