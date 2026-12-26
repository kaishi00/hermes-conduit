#!/usr/bin/env python3
"""Settings search's index, read from the Settings pages' own sources.

Settings > search (docs/FEATURE_MAP.md, Settings search) finds a setting by
the words its row shows and opens its page on the card it's in. Which cards
each page draws, and the rows in them, is read here from the sources rather
than kept by hand, so the index can't drift from the pages:

- Each `case .page:` of SettingsView's destinationView is a page, and every
  view it draws is walked, the views those draw too, to the leaves.
- Each `ConduitSettingsSection(title: "…")` met on the way is a card, found
  by its title. A card drawn inside another card (or on a page a row of that
  card opens, or in its sheet) also names the cards around it: when it isn't
  on screen, opening it lands on the outermost of them that is.
- A card's rows are the labels of the Toggles, Pickers, menu pickers,
  Steppers, link rows and fold rows in it, and a row is also found by the
  choices its picker offers where they're written out (Theme's Dark, Light,
  System); choices built from data (a provider list) aren't read.

The config pages (Approvals & safety, Memory, Advanced, Models' Speed &
limits) are built from data and index themselves at runtime, and a title
that isn't a literal string (a page drawn from Hermes' own list) isn't
indexed. Home's rows are read at runtime from home itself.

    python3 scripts/settings_search_index.py write   # after changing a card
    python3 scripts/settings_search_index.py check   # CI (scripts/tests)
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections import deque

VIEWS = os.path.join("Conduit", "Views")
SETTINGS_FILE = os.path.join(VIEWS, "AuxiliaryViews.swift")
OUTPUT = os.path.join(VIEWS, "SettingsSearchIndex.swift")
STRINGS = os.path.join("Conduit", "Strings")
LOCALIZABLE = os.path.join("Conduit", "Localizable.xcstrings")

# Views a Settings page draws that are screens of their own, not part of the
# page (a chat, the Bots list): walking into them would index cards that
# opening the page can't reach.
NOT_SETTINGS = {
    "ChatView", "V2ChatScreen", "ConnectionSetupView", "ModelPickerView",
    "ProfilePickerSheet", "SettingsView",
}

CONTROL_RE = re.compile(
    r"\b(Toggle|Picker|ConduitMenuPicker|Stepper|SettingsLinkRow|SettingsFoldRow|LabeledContent)\s*\(\s*(?:title:\s*)?")
# A card is a ConduitSettingsSection, or a section drawn its own way that
# anchors its title the same way (the Model page's Pinned and recent tiles).
SECTION_RE = re.compile(r"\b(?:ConduitSettingsSection|ModelQuickPickGrid)\s*\(")
STRUCT_RE = re.compile(r"^[ \t]*(?:@\w+\s+)*(?:(?:private|fileprivate|public|internal)\s+)?struct\s+(\w+)[^{\n]*", re.M)
REF_RE = re.compile(r"\b([A-Z]\w*)\s*(?:<[^<>(){}]*>)?\s*[({]")
CASE_RE = re.compile(r"^\s*case\s+\.(\w+)\s*:", re.M)
# What a page presents over itself: its cards aren't on the page, and
# opening the page can't land on them.
PRESENTED_RE = re.compile(r"\.(?:sheet|fullScreenCover|popover|navigationDestination|alert|confirmationDialog|inspector)\s*\(")

# Rows a card draws from a view of their own: they're that card's.
ROW_VIEWS = {"GPTLiveVoicePicker"}

# A card a page draws only in some states (another voice mode's) lands on
# the card that changes the state when it isn't drawn.
PAGE_FALLBACK = {
    "voice": "Voice mode",
}

# A section a page keeps collapsed: the cards it draws
# name it as the card around them, and the page opens it for a result under
# it. (struct, the helper that draws it): (its title's key, its table),
# None for the default table, as _swift_text takes them. The page doesn't
# anchor the section itself, so a card under it that isn't drawn falls back
# to PAGE_FALLBACK.
DISCLOSURES: dict = {}


def _skip_string(src: str, i: int) -> int:
    """Index just past the string literal opening at i (handles #"…"#,
    triple quotes and interpolations)."""
    hashes = 0
    while src[i] == "#":
        hashes += 1
        i += 1
    triple = src.startswith('"""', i)
    quote = '"""' if triple else '"'
    i += len(quote)
    close = quote + "#" * hashes
    while i < len(src):
        if src[i] == "\\" and src.startswith("#" * hashes, i + 1):
            j = i + 1 + hashes
            if j < len(src) and src[j] == "(":
                i = _match(src, j, "(", ")") + 1
                continue
            i = j + 1
            continue
        if src.startswith(close, i):
            return i + len(close)
        i += 1
    return i


def _match(src: str, i: int, open_: str, close: str) -> int:
    """Index of the bracket closing the one at i, skipping strings and
    comments."""
    depth = 0
    while i < len(src):
        c = src[i]
        if c == '"' or (c == "#" and src.startswith('"', i + 1)):
            i = _skip_string(src, i)
            continue
        if src.startswith("//", i):
            i = src.find("\n", i)
            if i < 0:
                return len(src)
            continue
        if src.startswith("/*", i):
            end = src.find("*/", i + 2)
            i = len(src) if end < 0 else end + 2
            continue
        if c == open_:
            depth += 1
        elif c == close:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(src)


VERBATIM = "verbatim"


def _literal(src: str, i: int, plain=None):
    """(key, table) of the words starting at i: `AppLocalization.string("…",
    table: .x)`, or a bare `"…"`, which is `plain`: None (a SwiftUI key, in
    Localizable) or VERBATIM (a String parameter, shown as written). None
    for anything else, or words with an interpolation."""
    m = re.compile(r'AppLocalization\s*\.\s*string\s*\(\s*').match(src, i)
    table = plain
    if m:
        i = m.end()
    if i >= len(src) or src[i] != '"' or src.startswith('"""', i):
        return None
    end = _skip_string(src, i)
    key = src[i + 1:end - 1]
    if "\\(" in key:
        return None
    if m:
        close = _match(src, m.end() - 1, "(", ")")
        rest = src[end:close]
        t = re.search(r"table:\s*\.(\w+)", rest)
        table = t.group(1) if t else None
    key = key.replace('\\"', '"').replace("\\\\", "\\")
    return key, table


class Source:
    def __init__(self, path: str, text: str):
        self.path = path
        self.text = text


def read_views(root: str):
    """{struct name: (source, body start, body end)} for every View struct."""
    structs = {}
    # Voice's own cards (Microphone and output) live beside its code, and
    # CarPlay & Watch's Apple Watch card beside the Watch's.
    for dirpath, _dirs, files in (w for d in (VIEWS, os.path.join("Conduit", "Voice"), os.path.join("Conduit", "Watch")) for w in os.walk(os.path.join(root, d))):
        for name in sorted(files):
            if not name.endswith(".swift") or name == os.path.basename(OUTPUT):
                continue
            path = os.path.join(dirpath, name)
            with open(path, encoding="utf-8") as f:
                src = Source(os.path.relpath(path, root), f.read())
            for m in STRUCT_RE.finditer(src.text):
                if not re.search(r":\s*[^{]*\bView\b", m.group(0)):
                    continue
                brace = src.text.find("{", m.end())
                if brace < 0:
                    continue
                structs.setdefault(m.group(1), (src, brace, _match(src.text, brace, "{", "}")))
    return structs


def sections_in(text: str, start: int, end: int):
    """[(title or None, span start, span end)] for each card in text[start:end],
    the span being its whole call with its trailing closure."""
    found = []
    for m in SECTION_RE.finditer(text, start, end):
        paren = m.end() - 1
        close = _match(text, paren, "(", ")")
        args = text[m.end():close]
        t = re.match(r"\s*title:\s*", args)
        title = _literal(text, m.end() + t.end(), VERBATIM) if t else None
        j = close + 1
        while j < len(text) and text[j] in " \t\n":
            j += 1
        span_end = _match(text, j, "{", "}") if j < len(text) and text[j] == "{" else close
        found.append((title, m.start(), span_end))
    return found


def _label_closure(text: str, close: int):
    """The words of a `{ Text("…") }` label closure right after close, a
    Text(verbatim:) shown as written."""
    t = re.match(r"\s*\{\s*Text\s*\(\s*(verbatim:\s*)?", text[close + 1:close + 200])
    if not t:
        return None
    return _literal(text, close + 1 + t.end(), VERBATIM if t.group(1) else None)


def _texts(text: str, start: int, end: int, plain=None):
    """The literal words of each Text(…) in text[start:end]."""
    out = []
    for t in re.finditer(r"\bText\s*\(\s*(verbatim:\s*)?", text[:end]):
        if t.start() < start:
            continue
        words = _literal(text, t.end(), VERBATIM if t.group(1) else plain)
        if words and words not in out:
            out.append(words)
    return out


def _control_calls(text: str, start: int, end: int):
    """(label, choices) of each row in text[start:end]: a control's label
    and, for a picker, the choices it offers that are written out."""
    for m in CONTROL_RE.finditer(text, start, end):
        kind = m.group(1)
        paren = m.start() + m.group(0).index("(")
        close = _match(text, paren, "(", ")")
        # The Settings rows take a String; SwiftUI's controls a key.
        label = _literal(text, m.end(), VERBATIM if kind.startswith("Settings") else None)
        if label is None and kind in ("Toggle", "ConduitMenuPicker"):
            # Toggle(isOn:) { Text("…") }, ConduitMenuPicker(…) { Text("…") }
            label = _label_closure(text, close)
        choices = []
        if kind == "Picker":
            # Picker("…", selection:) { Text("A").tag(a) … }
            j = close + 1
            while j < len(text) and text[j] in " \t\n":
                j += 1
            if j < len(text) and text[j] == "{":
                choices = _texts(text, j, _match(text, j, "{", "}"))
        elif kind == "ConduitMenuPicker":
            # choices: [(id: a, title: "A")], a String each.
            for c in re.finditer(r"\btitle:\s*", text[:close]):
                if c.start() < paren:
                    continue
                words = _literal(text, c.end(), VERBATIM)
                if words and words not in choices:
                    choices.append(words)
        yield label, choices


def controls_in(text: str, start: int, end: int):
    """Localized labels of the rows in text[start:end]."""
    labels = []
    for label, _choices in _control_calls(text, start, end):
        if label and label not in labels:
            labels.append(label)
    return labels


def choices_in(text: str, start: int, end: int):
    """{row label: the choices it offers} for the rows in text[start:end]
    whose choices are written out."""
    out = {}
    for label, choices in _control_calls(text, start, end):
        choices = [c for c in choices if c != label]
        if label and choices:
            out.setdefault(label, [])
            out[label] += [c for c in choices if c not in out[label]]
    return out


def presented_in(text: str, start: int, end: int):
    """Spans of what text[start:end] presents over itself."""
    spans = []
    for m in PRESENTED_RE.finditer(text, start, end):
        close = _match(text, m.end() - 1, "(", ")")
        j = close + 1
        while j < len(text) and text[j] in " \t\n":
            j += 1
        spans.append((m.start(), _match(text, j, "{", "}") if j < len(text) and text[j] == "{" else close))
    return spans


def links_in(text: str, start: int, end: int):
    """Spans of the NavigationLinks in text[start:end], with their closures."""
    spans = []
    for m in re.finditer(r"\bNavigationLink\s*(?:\(|\{)", text[:end]):
        if m.start() < start:
            continue
        j = m.end() - 1
        last = j
        while j < len(text) and text[j] in "({":
            last = _match(text, j, text[j], ")" if text[j] == "(" else "}")
            j = last + 1
            while j < len(text) and text[j] in " \t\n":
                j += 1
            lab = re.match(r"label:\s*", text[j:j + 12])
            if lab:
                j += lab.end()
            elif j < len(text) and text[j] == "(":
                break
        spans.append((m.start(), last))
    return spans


def pages(root: str, structs):
    """[(page, text, start, end)]: each destinationView case's code."""
    with open(os.path.join(root, SETTINGS_FILE), encoding="utf-8") as f:
        text = f.read()
    fn = text.index("private func destinationView(")
    body = text.index("{", text.index("some View", fn))
    end = _match(text, body, "{", "}")
    switch = text.index("switch destination", body)
    cases = list(CASE_RE.finditer(text, switch, end))
    out = []
    for n, m in enumerate(cases):
        stop = cases[n + 1].start() if n + 1 < len(cases) else end
        out.append((m.group(1), text, m.end(), stop))
    return out


HELPER_RE = re.compile(
    r"\b(?:var\s+(\w+)\s*:\s*some\s+View|func\s+(\w+)\s*\([^{]*?\)\s*->\s*some\s+View)\s*\{")


def helpers_in(text: str, start: int, end: int):
    """{name: (body start, body end)} of the view properties and functions
    in text[start:end] (a struct's body)."""
    out = {}
    for m in HELPER_RE.finditer(text, start, end):
        name = m.group(1) or m.group(2)
        if name != "body":
            out.setdefault(name, (m.end() - 1, _match(text, m.end() - 1, "{", "}")))
    return out


def row_spans(text: str, a: int, b: int, helpers, secs, depth=0):
    """text[a:b] and the bodies of the struct's own view properties and
    functions it draws (a row built in a helper), but not a helper that
    draws a card of its own: its rows are that card's."""
    spans = [(a, b)]
    if depth > 4:
        return spans
    for name, (ha, hb) in helpers.items():
        if ha <= a <= hb:
            continue
        if not re.search(r"(?<![.\w])(?:self\.)?" + re.escape(name) + r"\b(?!\s*:)", text[a:b]):
            continue
        if any(ha <= sa <= hb for _t, sa, _sb in secs):
            continue
        spans += row_spans(text, ha, hb, helpers, secs, depth + 1)
    return spans


def _masked(text: str, a: int, b: int, args: str) -> str:
    """text with the blocks in text[a:b] that a call passing `args` doesn't
    draw blanked out: `if kind == .stt … {…}` when args pass `kind: .tts`."""
    out = text
    for m in re.finditer(r"\bif\s+(\w+)\s*==\s*\.(\w+)\s*[,{]", text[:b]):
        if m.start() < a:
            continue
        passed = re.search(r"\b" + re.escape(m.group(1)) + r":\s*\.(\w+)", args)
        if not passed or passed.group(1) == m.group(2):
            continue
        brace = text.index("{", m.end() - 1)
        end = _match(text, brace, "{", "}")
        out = out[:brace] + " " * (end + 1 - brace) + out[end + 1:]
    return out


def _called(text: str, spans, helpers):
    """The struct's own helpers that text's spans name."""
    return [name for name in helpers
            if any(re.search(r"(?<![.\w])(?:self\.)?" + re.escape(name) + r"\b(?!\s*:)", text[a:b + 1])
                   for a, b in spans)]


def pushed_helper_spans(text: str, start: int, end: int, presented, helpers):
    """The bodies of helpers drawn only by what the page presents or pushes
    (Voice's Listens with and Speaks with pages, built in helpers its
    .navigationDestination calls): like the presented closure, not on the
    page."""
    if not presented:
        return []
    pushed = set()
    for name in _called(text, presented, helpers):
        pushed |= {span for span in reached_spans(text, name, helpers)}
    body = re.search(r"\bvar\s+body\s*:\s*some\s+View\s*\{", text[start:end])
    if not body:
        return []
    b0 = start + body.end() - 1
    b1 = _match(text, b0, "{", "}")
    # What the body draws outside what it presents.
    masked = list(text)
    for a, b in presented:
        for i in range(max(a, b0), min(b, b1) + 1):
            masked[i] = " "
    masked = "".join(masked)
    on_page = set()
    for name in _called(masked, [(b0, b1)], helpers):
        on_page |= {span for span in reached_spans(text, name, helpers)}
    return sorted(pushed - on_page)


def reached_spans(text: str, helper: str, helpers):
    """The bodies of `helper` and of the struct's own view helpers it draws,
    to the leaves."""
    spans, todo, seen = [], [helper], set()
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        a, b = helpers[name]
        spans.append((a, b))
        for other in helpers:
            if other not in seen and re.search(r"(?<![.\w])(?:self\.)?" + re.escape(other) + r"\b(?!\s*:)", text[a:b]):
                todo.append(other)
    return spans


def build(root: str):
    structs = read_views(root)
    cards = []  # (page, title, within, rows, {row: choices})
    for page, text, start, end in pages(root, structs):
        seen_cards = set()
        visited = set()
        # A view reached under two cards (TaggedModelChooserLink under Voice
        # jobs and Voice replies) is walked once per card it lands on, never
        # back into a view on its own path; under no card only if it wasn't
        # reached before.
        queue = deque([(text, start, end, (), None, ())])
        while queue:
            text_, s, e, chain, struct, path = queue.popleft()
            helpers = helpers_in(text_, s, e)
            presented = presented_in(text_, s, e)
            presented += pushed_helper_spans(text_, s, e, presented, helpers)

            def on_page(offset, presented=presented):
                return not any(a <= offset <= b for a, b in presented)

            links = links_in(text_, s, e)
            secs = [x for x in sections_in(text_, s, e) if on_page(x[1])]

            disclosed = [(title, spans) for (owner, helper), title in DISCLOSURES.items()
                         if owner == struct and helper in helpers
                         for spans in [reached_spans(text_, helper, helpers)]]

            def enclosing(offset, secs=secs, disclosed=disclosed):
                return (tuple(t for t, spans in disclosed if any(a <= offset <= b for a, b in spans))
                        + tuple(t for t, a, b in secs if a <= offset <= b and t))

            # A card a helper draws under the title it's called with
            # (providerSection(title: "Speech to text", …)): one card per
            # call that writes the title out.
            cards_here = []
            for title, a, b in secs:
                if title:
                    cards_here.append((title, a, b, ()))
                    continue
                args = text_[a:text_.index("(", a) + 40]
                param = re.search(r"\(\s*title:\s*(\w+)\s*[,)]", args)
                owner = next((n for n, (ha, hb) in helpers.items() if ha <= a <= hb), None)
                if not param or not owner:
                    continue
                for call in re.finditer(r"(?<![.\w])" + re.escape(owner) + r"\s*\(\s*" + param.group(1) + r":\s*", text_[:e]):
                    if call.start() < s or not on_page(call.start()):
                        continue
                    called = _literal(text_, call.end(), VERBATIM)
                    if called:
                        args = text_[call.end():_match(text_, text_.index("(", call.start()), "(", ")")]
                        cards_here.append((called, a, b, enclosing(call.start()), args))
            for title, a, b, called_in, *call_args in cards_here:
                outer = chain + called_in + tuple(t for t in enclosing(a) if t != title)
                outer = tuple(dict.fromkeys(outer))
                inner = [x for x in secs if x[1] > a and x[2] <= b]
                rows, choices = [], {}
                # A helper's card leaves out what it draws only for another
                # caller (`if kind == .stt` when this call passes .tts).
                scan = _masked(text_, a, b, call_args[0]) if call_args else text_
                for ra, rb in row_spans(scan, a, b, helpers, secs):
                    rows += [r for r in controls_in(scan, ra, rb) if r not in rows]
                    for r, cs in choices_in(scan, ra, rb).items():
                        choices.setdefault(r, [])
                        choices[r] += [c for c in cs if c not in choices[r]]
                for m in REF_RE.finditer(scan, a, b):
                    if m.group(1) not in ROW_VIEWS or not on_page(m.start()):
                        continue
                    src, bs, be = structs[m.group(1)]
                    rows += [r for r in controls_in(src.text, bs, be) if r not in rows]
                    for r, cs in choices_in(src.text, bs, be).items():
                        choices.setdefault(r, [])
                        choices[r] += [c for c in cs if c not in choices[r]]
                # Rows of cards drawn inside this one are theirs.
                for _t, ia, ib in inner:
                    for r in controls_in(text_, ia, ib):
                        if r in rows:
                            rows.remove(r)
                choices = {r: c for r, c in choices.items() if r in rows}
                if (title, outer) in seen_cards:
                    continue
                seen_cards.add((title, outer))
                cards.append((page, title, outer, rows, choices))
            for m in REF_RE.finditer(text_, s, e):
                name = m.group(1)
                if name not in structs or name in path or name in NOT_SETTINGS or not on_page(m.start()):
                    continue
                # A sheet, built where its .sheet can't be seen (a helper
                # function): not on the page.
                if name.endswith("Sheet"):
                    continue
                # A page a link opens: its cards land on the card the link is
                # in, and a link in no card leads off the page for good.
                if not (chain + enclosing(m.start())) and any(a <= m.start() <= b for a, b in links):
                    continue
                lands = chain + enclosing(m.start())
                if (name, lands) in visited or (not lands and any(n == name for n, _ in visited)):
                    continue
                visited.add((name, lands))
                src, bs, be = structs[name]
                queue.append((src.text, bs, be, lands, name, path + (name,)))
    return cards


def _swift_string(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _swift_text(t) -> str:
    key, table = t
    if table == VERBATIM:
        return f".verbatim({_swift_string(key)})"
    return f".key({_swift_string(key)}{', .' + table if table else ''})"


def render(cards) -> str:
    lines = [
        "// Generated by scripts/settings_search_index.py from the Settings pages'",
        "// sources: don't edit. After adding, renaming or moving a card on a",
        "// Settings page, run `python3 scripts/settings_search_index.py write`;",
        "// scripts/tests fails while this file is behind the pages.",
        "",
        "extension SettingsSearch {",
        "    /// Every card on the Settings pages, with the cards around it and its rows.",
        "    static let cards: [Card] = [",
    ]
    for page, title, within, rows, choices in cards:
        w = ", ".join(_swift_text(t) for t in within)
        r = ", ".join(_swift_text(t) for t in rows)
        c = ""
        if choices:
            c = ", choices: [" + ", ".join(
                f"{_swift_text(row)}: [{', '.join(_swift_text(t) for t in ts)}]" for row, ts in choices.items()) + "]"
        lines.append(f"        Card(page: .{page}, title: {_swift_text(title)}, within: [{w}], rows: [{r}]{c}),")
    lines += [
        "    ]",
        "",
        "    /// The card a page's other cards land on when they aren't drawn (another",
        "    /// voice mode's): the one that changes what the page draws.",
        "    static let pageFallbacks: [SettingsDestination: Words] = [",
    ]
    for page, key in sorted(PAGE_FALLBACK.items()):
        title = next((t for p, t, *_rest in cards if p == page and t[0] == key), None)
        if title is None:
            raise SystemExit(f"PAGE_FALLBACK names “{key}” on .{page}, which draws no such card")
        lines.append(f"        .{page}: {_swift_text(title)},")
    lines += ["    ]", "}", ""]
    return "\n".join(lines)


def catalog_keys(root: str):
    """{table case or None: keys}."""
    keys = {}
    with open(os.path.join(root, LOCALIZABLE), encoding="utf-8") as f:
        keys[None] = set(json.load(f)["strings"])
    for name in os.listdir(os.path.join(root, STRINGS)):
        if name.endswith(".xcstrings"):
            with open(os.path.join(root, STRINGS, name), encoding="utf-8") as f:
                case = name[:-len(".xcstrings")]
                keys[case[0].lower() + case[1:]] = set(json.load(f)["strings"])
    return keys


def problems(root: str, cards):
    """Keys the index names that their table doesn't have: the page's call
    names another table, or the key is missing there too."""
    keys = catalog_keys(root)
    out = []
    for page, title, within, rows, choices in cards:
        for key, table in (title, *within, *rows, *(c for cs in choices.values() for c in cs)):
            if table == VERBATIM:
                continue
            if key not in keys.get(table, ()):
                out.append(f".{page}: “{key}” isn't in the {table or 'Localizable'} table")
    return sorted(set(out))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=("write", "check", "print"))
    parser.add_argument("--repo-root", default=".")
    args = parser.parse_args()
    cards = build(args.repo_root)
    rendered = render(cards)
    path = os.path.join(args.repo_root, OUTPUT)
    if args.mode == "print":
        sys.stdout.write(rendered)
        return 0
    if args.mode == "write":
        with open(path, "w", encoding="utf-8") as f:
            f.write(rendered)
        print(f"wrote {OUTPUT}: {len(cards)} cards")
        return 0
    try:
        with open(path, encoding="utf-8") as f:
            current = f.read()
    except FileNotFoundError:
        current = ""
    if current != rendered:
        print(f"{OUTPUT} is behind the Settings pages: run python3 scripts/settings_search_index.py write")
        return 1
    print(f"{OUTPUT} is current: {len(cards)} cards")
    return 0


if __name__ == "__main__":
    sys.exit(main())
