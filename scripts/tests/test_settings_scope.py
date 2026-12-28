"""Settings scope (docs/FEATURE_MAP.md, Settings scope; issue 5553).

SettingsPageScope.of (Conduit/Views/SettingsScope.swift) names cards and rows
by their keys. These fail on a name its page doesn't draw, on a row that
doesn't say its own scope, and on a page that never says it: a renamed card
would otherwise fall back to its page's scope and say something false. They
read source, not a running app.
"""

from pathlib import Path
import re
import unittest

from test_settings_search_index import load

ROOT = Path(__file__).resolve().parents[2]
VIEWS = ROOT / "Conduit" / "Views"
SETS_NOTHING = {"usage", "screenQuestion", "about", "conduitDesktop"}
STRING = r'"((?:[^"\\]|\\.)*)"'


def page_scopes():
    """{page: (cards, {(card, row)})} as SettingsPageScope.of writes them."""
    source = (VIEWS / "SettingsScope.swift").read_text(encoding="utf-8")
    body = source[source.index("static func of("):source.index("/// A page's scopes as it shows them")]
    pages = {}
    for case in re.split(r"\n        case ", body)[1:]:
        names, _, rest = case.partition(":")
        names = re.findall(r"\.(\w+)", names)
        if "return nil" in rest:
            pages.update({name: None for name in names})
            continue
        cards_part, _, rows_part = rest.partition("rows: [")
        cards = set(re.findall(STRING + r": \.", cards_part))
        rows = {(card, row)
                for card, inner in re.findall(STRING + r": \[(.*?)\]", rows_part, re.S)
                for row in re.findall(STRING + r": \.", inner)}
        pages.update({name: (cards, rows) for name in names})
    return pages


class SettingsScopeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pages = page_scopes()
        cls.cards = load().build(str(ROOT))
        cls.sources = {path: path.read_text(encoding="utf-8") for path in VIEWS.rglob("*.swift")}

    def test_every_page_has_an_answer(self):
        source = self.sources[VIEWS / "AuxiliaryViews.swift"]
        names = re.search(r"enum SettingsDestination: Hashable \{\s*case ([^\n]+)", source).group(1)
        self.assertEqual(set(names.split(", ")), set(self.pages))
        self.assertEqual({page for page, scope in self.pages.items() if scope is None}, SETS_NOTHING,
                         "only a page that sets nothing may have no scope")

    def test_every_card_is_on_its_page(self):
        for page, scope in self.pages.items():
            if scope is None:
                continue
            drawn = {card[1][0] for card in self.cards if card[0] == page}
            named = scope[0] | {card for card, _row in scope[1]}
            self.assertEqual(named - drawn, set(), f"SettingsPageScope.of(.{page}) names cards the page doesn't draw")

    def test_every_row_says_its_own(self):
        named = {(card, row) for scope in self.pages.values() if scope for card, row in scope[1]}
        said = {(card, row) for source in self.sources.values()
                for row, card in re.findall(rf"SettingsRowScopeLine\({STRING}, in: {STRING}[,)]", source)}
        self.assertEqual(named, said)
        for card, row in named:
            self.assertTrue(
                any(re.search(r'(?:Text|Toggle|string)\(' + re.escape(f'"{row}"'), source) for source in self.sources.values()),
                f"no row “{row}” is drawn")

    def test_every_page_says_its_scope(self):
        """The pages through ProfileConfigSettingsPage (Models, Chat, Memory,
        Approvals, Advanced) say it there."""
        says = set()
        for source in self.sources.values():
            for marker in re.finditer(r"SettingsDetailContainer\((?:compact: true, )?saysScope: true\)", source):
                says.add(re.findall(r"^(?:\w+ )*struct (\w+)[^\n]*: View\b", source[:marker.start()], re.M)[-1])
        opens = self.sources[VIEWS / "AuxiliaryViews.swift"]
        shared, own = {"model", "chat", "memory", "workspace", "advanced"}, {"voice", "capabilities"}
        # CarPlay & Watch is drawn by SettingsView itself.
        expected = {"ProfileConfigSettingsPage", "SettingsView"}
        for page in {page for page, scope in self.pages.items() if scope} - shared - own - {"carPlayWatch"}:
            view = re.search(rf"case \.{page}:\n(?:\s*//[^\n]*\n)*\s*(\w+)\(", opens)
            self.assertIsNotNone(view, f"no view is opened for .{page}")
            expected.add(view.group(1))
        self.assertEqual(says, expected)
        for name in ("VoiceSettingsView.swift", "CapabilitiesView.swift"):
            self.assertIn("SettingsPageScopeLine()", self.sources[VIEWS / name])


if __name__ == "__main__":
    unittest.main()
