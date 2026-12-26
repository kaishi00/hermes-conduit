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
        page, title, within, rows, _choices = self.card("voice", "Classic")
        self.assertIn(("Push to talk", None), rows)
        self.assertIn(("Speaks with", None), rows)
        self.assertEqual(within, ())
        # A card on a page a row opens names the card the row is in.
        _page, _title, within, _rows, _choices = self.card("chat", "Suggested replies")
        self.assertEqual([w[0] for w in within], ["Predictive"])

    def test_a_view_shared_by_two_cards_is_found_under_each(self):
        """TaggedModelChooserLink opens the Model page from Voice jobs too,
        though Voice replies (whose title is built at run time) reaches it
        first (issue 3967)."""
        under = [[w[0] for w in c[2]] for c in self.cards
                 if c[0] == "voice" and c[1][0] == "Pinned and recent"]
        self.assertIn(["Voice jobs"], under)

    def test_what_a_page_presents_over_itself_is_left_out(self):
        # Capabilities' cards are in its sheets and the pages its rows open,
        # none of them in a card on the page itself.
        self.assertFalse([c for c in self.cards if c[0] == "capabilities"])

    def test_string_titles_are_shown_as_written(self):
        # ConduitSettingsSection takes a String: a bare literal isn't a key.
        _page, title, _within, _rows, _choices = self.card("about", "Hermes Conduit")
        self.assertEqual(title[1], self.index.VERBATIM)

    def test_rows_in_helpers_menu_pickers_and_choices_are_found(self):
        # Read Aloud's voice row is a link row in a helper property.
        _page, _title, _within, rows, _choices = self.card("voice", "Read Aloud")
        self.assertIn(("Speaking voice", "voice"), rows)
        _page, _title, _within, _rows, choices = self.card("appearance", "Theme")
        self.assertEqual(choices[("Theme", None)], [("Dark", None), ("Light", None), ("System", None)])

    def test_a_row_drawn_by_a_view_of_its_own_is_its_cards(self):
        rows, choices = next((rows, choices) for page, title, _within, rows, choices in self.cards
                             if page == "voice" and title[0] == "GPT-Live")
        self.assertIn(("Voice", None), rows)
        self.assertIn(("Custom voice…", "voice"), choices[("Voice", None)])

    def test_the_parser_reads_menu_pickers_choices_and_helpers(self):
        source = '''
struct Page: View {
    var body: some View {
        ConduitSettingsSection(title: "Card", symbol: "a", tint: .red) {
            Picker("Look", selection: $look) { Text("Dark").tag(1); Text(verbatim: "Plain").tag(2) }
            extraRow
        }
    }
    private var extraRow: some View {
        ConduitMenuPicker(value: v, choices: [(id: 1, title: AppLocalization.string("First", table: .voice))], onSelect: { _ in }) {
            Text(verbatim: AppLocalization.string("Menu row", table: .voice))
        }
    }
}
'''
        i = self.index
        card = i.sections_in(source, 0, len(source))[0]
        self.assertEqual(i.controls_in(source, card[1], card[2]), [("Look", None)])
        self.assertEqual(i.choices_in(source, card[1], card[2]), {("Look", None): [("Dark", None), ("Plain", i.VERBATIM)]})
        helpers = i.helpers_in(source, 0, len(source))
        spans = i.row_spans(source, card[1], card[2], helpers, [card])
        rows = [r for a, b in spans for r in i.controls_in(source, a, b)]
        self.assertEqual(rows, [("Look", None), ("Menu row", "voice")])
        a, b = helpers["extraRow"]
        self.assertEqual(i.choices_in(source, a, b), {("Menu row", "voice"): [("First", "voice")]})

    def test_cards_on_a_page_a_helper_pushes_are_left_out(self):
        # Speaks with's page is built in helpers Voice's
        # .navigationDestination calls: its cards aren't on Voice itself,
        # and Voice draws no Advanced fold.
        titles = [c[1][0] for c in self.cards if c[0] == "voice"]
        self.assertNotIn("OpenAI-compatible service", titles)
        self.assertNotIn("Hands-free calls", titles)
        for page, title, within, _rows, _choices in self.cards:
            if page == "voice":
                self.assertNotIn(("Advanced", None), within, title)

    def test_no_view_lands_on_a_disclosure(self):
        # Landing on Advanced would hold another voice mode's card there
        # instead of falling back to Voice mode (the page opens it instead).
        for (struct, _helper), (title, _table) in self.index.DISCLOSURES.items():
            for path in (ROOT / "Conduit").rglob("*.swift"):
                source = path.read_text(encoding="utf-8")
                for anchor in (f'settingsSearchAnchor("{title}"', f'settingsSearchAnchor(AppLocalization.string("{title}")'):
                    self.assertNotIn(anchor, source, f"{path.name} lands on {struct}'s {title}")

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
