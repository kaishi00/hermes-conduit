#!/usr/bin/env python3
"""List the docs/FEATURE_MAP.md entries a change most likely touches.

Reads the changed paths from standard input, one per line:

    git diff --no-renames --name-only origin/main... | python3 scripts/affected-features.py

An entry counts when it names a changed file outside its Checked line, and a
file counts for less the more entries name it: `AppState.swift` is in dozens,
so alone it says little. The five best are listed, without those far behind
the first. It's a hint, never a check: it can list an entry the change doesn't
touch, and it misses a feature whose entry doesn't name the file, so the
source files no entry names are listed too. It always exits 0 on readable
input.

hermes-conduit-desktop and hermes-conduit-notifier run this copy on their own
PRs, with --prefix desktop/ or notifier/, as the map names their files. With
--review it writes the short excerpt the AI reviewers get: the entries' Must
preserve lines, how people find the feature (their Discovery line and its
guides, docs/guides/) and the start of their rulings, never the whole map. The
paths come from the PR's author, so that excerpt repeats only text of the map
and the guides beside it.
"""

import argparse
import collections
import importlib.util
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MUST_PRESERVE = "**Must preserve**"
RULINGS = "**Rulings**"
DISCOVERY = "**Discovery:**"
GUIDE = re.compile(r"`docs/guides/([a-z0-9-]+)\.json`")
CHECKED = "**Checked:**"
# Most PRs edit the map itself, which says nothing about what they change.
THE_MAP = "docs/FEATURE_MAP.md"
MAX_ENTRIES = 5
# An entry scoring under this share of the first one's is left out. Replayed
# on 128 merged PRs that name their entries, against the map before each: one
# of them was listed for 112, with this cut or without it, and the cut left
# out a quarter of the entries those PRs don't name. About a third of what is
# listed is an entry the PR names, so it stays a hint.
MIN_SHARE = 0.2
# The reviewers' excerpt, in UTF-8 bytes: it joins a prompt that Linux caps at
# 128 KB with the earlier rounds.
REVIEW_CAP = 5000
REVIEW_RULINGS = 4
RULING_CHARS = 260
SOURCE = re.compile(r"\.(swift|py|tsx?|mjs|js|css|sh)$")
TEST = re.compile(r"(^|/)(tests?|Conduit(UI)?Tests)/")


def _feature_map():
    """scripts/check-feature-map.py, which reads the map's entries and paths."""
    spec = importlib.util.spec_from_file_location(
        "check_feature_map", os.path.join(HERE, "check-feature-map.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


Entry = collections.namedtuple("Entry", "name line preserve rulings discovery")


def bullets(lines, label):
    """The list under a part's label, each item on one line."""
    found, inside = [], False
    for line in lines:
        if line.startswith("**"):
            inside = line.startswith(label)
        elif inside and line.startswith("- "):
            found.append(line[2:].strip())
        elif inside and found and line.strip():
            found[-1] += " " + line.strip()
    return found


def read_map(text):
    """(entries, {path: [entry indexes]})"""
    fm = _feature_map()
    entries, index = [], collections.defaultdict(list)
    for number, name, numbered in fm.entries(text):
        lines = [line for _, line in numbered]
        for line in lines:
            if line.startswith(CHECKED):
                continue
            for span in fm.CODE_SPAN.findall(line):
                if fm.is_path(span) and span != THE_MAP and len(entries) not in index[span]:
                    index[span].append(len(entries))
        discovery = []
        for line in lines:
            if discovery and not line.strip():
                break
            if discovery or line.startswith(DISCOVERY):
                discovery.append(line.strip())
        discovery = " ".join(discovery)[len(DISCOVERY):].strip()
        entries.append(Entry(name, number, bullets(lines, MUST_PRESERVE), bullets(lines, RULINGS), discovery))
    return entries, index


def rank(index, paths):
    """[(entry index, [its changed paths, the most telling first])], best first."""
    score, why = collections.Counter(), collections.defaultdict(list)
    for path in dict.fromkeys(paths):
        named = index.get(path, ())
        for entry in named:
            score[entry] += 1 / len(named)
            why[entry].append(path)
    best = sorted(score, key=lambda entry: (-score[entry], entry))
    return [(entry, sorted(why[entry], key=lambda path: len(index[path])))
            for entry in best if score[entry] >= MIN_SHARE * score[best[0]]][:MAX_ENTRIES]


def discovery(entry, guides_dir):
    """How people find the entry's feature: its Discovery line, and for each
    guide it links that reads, which app has it, where people meet it, what it
    needs, its setup and its first success."""
    if not entry.discovery:
        return ""
    out = [entry.discovery.rstrip(".") + "."]
    for guide_id in GUIDE.findall(entry.discovery):
        try:
            with open(os.path.join(guides_dir, guide_id + ".json"), encoding="utf-8") as fh:
                guide = json.load(fh)
            steps = "".join(f" {title}: {'; '.join(guide[field])}." for title, field in
                            (("Needs", "needs"), ("Setup", "setup")) if guide.get(field))
            out.append(f"{guide_id}: iPhone {guide['apps']['ios']['status']}, desktop "
                       f"{guide['apps']['desktop']['status']}. Met: {guide['discover']}{steps} "
                       f"First success: {guide['success']}")
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return " ".join(out)


def shorten(text, limit):
    """The text's start, cut after a sentence when one ends in time."""
    if len(text) <= limit:
        return text
    head = text[:limit]
    end = max(head.rfind(". "), head.rfind("; "))
    if end >= limit // 3:
        return head[:end + 1] + " …"
    return head.rsplit(" ", 1)[0] + " …"


def printable(path):
    """A path from the PR, safe in Markdown and in a workflow's log."""
    return re.sub(r"[^A-Za-z0-9_./+@ -]", "?", path)[:200]


def for_people(entries, index, ranked, paths, guides_dir=""):
    """The Markdown a contributor reads."""
    out = ["### Likely affected features", ""]
    if ranked:
        out += ["Picked from the changed paths alone, as a hint: some may not apply, and one can be missing. "
                "Read the ones that do in hermes-conduit's `docs/FEATURE_MAP.md`.", ""]
    else:
        out += ["No entry of hermes-conduit's `docs/FEATURE_MAP.md` names the changed files. "
                "Search it for the feature's name before you answer \"No mapped feature\".", ""]
    for entry, why in ranked:
        reasons = []
        for path in why[:2]:
            shared = len(index[path])
            reasons.append(f"`{path}`" + (f" (named by {shared} entries)" if shared > 5 else ""))
        out.append(f"- **{entries[entry].name}** (line {entries[entry].line}), from {', '.join(reasons)}")
        out += [f"  - Must preserve: {line}" for line in entries[entry].preserve]
        found = discovery(entries[entry], guides_dir)
        out += [f"  - Discovery: {found}"] if found else []
    unlisted = [path for path in dict.fromkeys(paths)
                if path not in index and SOURCE.search(path) and not TEST.search(path)]
    if unlisted:
        shown = ", ".join(f"`{printable(path)}`" for path in unlisted[:10])
        more = f" and {len(unlisted) - 10} more" if len(unlisted) > 10 else ""
        out += ["", f"No entry names {shown}{more}. If one belongs to a mapped feature, add it to that entry's Code."]
    return "\n".join(out) + "\n"


def for_reviewers(entries, ranked, guides_dir=""):
    """The excerpt that joins the reviewers' prompt, or nothing."""
    if not ranked:
        return ""
    head = ("## Likely affected features\n\n"
            "Excerpts of hermes-conduit's docs/FEATURE_MAP.md for the entries this PR's changed paths point at. "
            "They were picked by path alone, so skip an entry the change doesn't touch, and don't take a missing "
            "one as cleared. Each Must preserve line is behavior a change broke or nearly broke before: check the "
            "diff against it, and judge a break by the severities above. A Discovery line is how people find the "
            "feature now. Rulings are cut short. An entry being listed here is not a finding.\n")
    # Every entry's name, then what must hold, then how it's found, then rulings while they fit.
    parts = [[f"### {entries[entry].name} (line {entries[entry].line} of the map)"] for entry, _ in ranked]
    size = len(head.encode()) + sum(len(part[0].encode()) + 3 for part in parts)

    def add(part, line):
        nonlocal size
        cost = len(line.encode()) + 1
        if size + cost <= REVIEW_CAP:
            part.append(line)
            size += cost

    for part, (entry, _) in zip(parts, ranked):
        for line in entries[entry].preserve:
            add(part, f"- Must preserve: {line}")
    for part, (entry, _) in zip(parts, ranked):
        found = discovery(entries[entry], guides_dir)
        if found:
            add(part, f"- Discovery: {found}")
    for turn in range(REVIEW_RULINGS):
        for part, (entry, _) in zip(parts, ranked):
            if turn < len(entries[entry].rulings):
                add(part, f"- Ruling: {shorten(entries[entry].rulings[turn], RULING_CHARS)}")
    return head + "\n" + "\n\n".join("\n".join(part) for part in parts) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--map", default=os.path.join(HERE, os.pardir, "docs", "FEATURE_MAP.md"))
    parser.add_argument("--prefix", default="", help="desktop/ or notifier/, for a sibling repo's paths")
    parser.add_argument("--review", action="store_true", help="write the AI reviewers' excerpt")
    args = parser.parse_args(argv)
    with open(args.map, encoding="utf-8") as fh:
        entries, index = read_map(fh.read())
    paths = [args.prefix + line for line in sys.stdin.read().split("\n") if line]
    ranked = rank(index, paths)
    guides_dir = os.path.join(os.path.dirname(args.map), "guides")
    if args.review:
        sys.stdout.write(for_reviewers(entries, ranked, guides_dir))
        return 0
    text = for_people(entries, index, ranked, paths, guides_dir)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as fh:
            fh.write(text)
        names = "; ".join(entries[entry].name for entry, _ in ranked) or "none found from the changed paths"
        names = names.replace("%", "%25")
        print(f"::notice title=Likely affected features (a hint)::{names}. This run's summary says why.")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main())
