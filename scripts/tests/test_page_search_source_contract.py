"""Linux source-contract check for the pages' search field; not SwiftUI evidence.

iOS 26 puts a pushed page's `.searchable` field at the foot of an iPhone
screen, behind Conduit's floating tab bar and main button (the Skill Hub's
search, a tester's screenshot, 2026-11-11). Pages that can show with the tabs
up search through `pageSearchable`, which keeps the field under the title.
A bare `.searchable` is only for the screens listed here, where no tabs float
over the screen. Where the field lands is only observable on a simulator or a
device.
"""

from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SHELL = ROOT / "Conduit/Views/V2/V2Shell.swift"

# File (and for Code, enclosing view) -> the prompts of the bare `.searchable(` calls it may make, and why.
# Matched by prompt, not by count, so a page's search can't take a sheet's place.
BARE_SEARCH = {
    # The drawer shell (V2 off) has no tab bar.
    "Conduit/Views/SidebarView.swift": [
        "Search projects and pinned chats",
        "Search archived conversations",
        "Search scheduled jobs",
    ],
    # Add a provider is a sheet.
    "Conduit/Views/ProviderSettingsViews.swift": ["Search providers"],
    # The task composer's skill and parent-task pickers are sheets.
    "Conduit/Views/Kanban/KanbanTaskComposerView.swift": ["Search skills", "Search tasks"],
    # CodeCommandSheet presents command shortcuts in a sheet.
    ("Conduit/Views/V2/CodeTab.swift", "CodeCommandSheet"): ["Search shortcuts"],
    # The pet gallery (Settings, Appearance and Edit Bot) is a sheet.
    "Conduit/Views/BotPetViews.swift": ["Search pets"],
    # New chat in, past its menu, is a sheet.
    "Conduit/Views/V2/NewChatInPicker.swift": ["Search bots"],
}

# The pages that can show with the tabs up and search.
PAGE_SEARCH = [
    "Conduit/Views/Capabilities/SkillHubViews.swift",
    "Conduit/Views/Capabilities/PluginCatalogViews.swift",
    "Conduit/Views/Capabilities/HostedAppsViews.swift",
    "Conduit/Views/ModelChooserPage.swift",
    "Conduit/Views/V2/V2ArtifactsViews.swift",
    "Conduit/Views/V2/V2PagesViews.swift",
]


# CodeTab uses ordinary single-line Swift strings. Keep those intact so
# comment markers in string literals do not hide executable source.
def code_tab_without_comments(source):
    token = re.compile(r'"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*')
    block = re.compile(r'/\*|\*/')
    parts = []
    cursor = 0
    for_match = token.search(source, cursor)
    while for_match:
        start, end = for_match.span()
        parts.append(source[cursor:start])
        if for_match.group().startswith('"'):
            parts.append(for_match.group())
        else:
            if for_match.group() == "/*":
                depth = 1
                while depth:
                    nested = block.search(source, end)
                    if nested is None:
                        end = len(source)
                        break
                    end = nested.end()
                    depth += 1 if nested.group() == "/*" else -1
            parts.append(re.sub(r"[^\n]", " ", source[start:end]))
        cursor = end
        for_match = token.search(source, cursor)
    parts.append(source[cursor:])
    return "".join(parts)


class PageSearchSourceContractTests(unittest.TestCase):
    def test_page_search_sits_under_the_title(self):
        source = SHELL.read_text()
        start = source.index("func pageSearchable(")
        body = source[start:source.index("func ", start + 1)]
        self.assertIn("placement: .navigationBarDrawer(displayMode: .always)", body)

    def test_the_pages_under_the_tabs_search_through_it(self):
        for page in PAGE_SEARCH:
            with self.subTest(page=page):
                self.assertIn(".pageSearchable(", (ROOT / page).read_text())

    def test_code_shortcut_bare_search_is_inside_its_sheet(self):
        source = code_tab_without_comments((ROOT / "Conduit/Views/V2/CodeTab.swift").read_text())
        start = source.index("private struct CodeCommandSheet: View {")
        end = source.index("\n}", start)
        call = '.searchable(text: $query, prompt: AppLocalization.string("Search shortcuts"))'
        self.assertEqual(source.count(call), 1)
        self.assertTrue(start < source.index(call) < end, "Search shortcuts belongs to CodeCommandSheet")

    def test_only_screens_without_the_tabs_search_bare(self):
        found = {}
        for path in sorted((ROOT / "Conduit").rglob("*.swift")):
            source = path.read_text()
            relative = path.relative_to(ROOT).as_posix()
            code = relative == "Conduit/Views/V2/CodeTab.swift"
            owner = None
            if code:
                source = code_tab_without_comments(source)
            for line in source.splitlines():
                if code:
                    declaration = re.match(r"^(?:private )?struct (\w+): View \{", line)
                    if declaration:
                        owner = declaration.group(1)
                    elif line == "}":
                        owner = None
                if ".searchable(" in line:
                    prompt = re.search(r'string\("([^"]+)"(?:, table: \.\w+)?\)', line)
                    found.setdefault((relative, owner) if code else relative, []).append(
                        prompt.group(1) if prompt else line.strip()
                    )
        self.assertEqual(
            found,
            BARE_SEARCH,
            "A page that can show with the tabs up searches with pageSearchable; "
            "a bare .searchable is only for a sheet or the drawer shell (add it to BARE_SEARCH).",
        )


if __name__ == "__main__":
    unittest.main()
