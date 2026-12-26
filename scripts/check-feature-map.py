#!/usr/bin/env python3
"""Fail when docs/FEATURE_MAP.md names a file that isn't there, or an entry
is missing a part.

The feature map lists, for each feature with siblings, where each sibling's
code lives, so a thread changing one finds the rest. A path that no longer
exists sends that thread to the wrong place, so every path in backticks is
checked: Conduit's in this checkout, those starting notifier/ on
hermes-conduit-notifier main, and those starting desktop/ on
hermes-conduit-desktop main. Every entry (a `## ` section) has its parts in
one order, so each reads the same: Siblings (listed on that line), Desktop
app, Code (naming at least one path), Rulings, Open gaps, and a Checked line
with the date and the PR or commit it was checked at.

The Desktop app line says whether Conduit for desktop (hermes-conduit-desktop,
not Hermes Desktop) has the feature: "has it" or "partly", naming where (a
desktop/ path or a desktop PR, desktop#47), "not applicable" or "gap", saying
why or what's missing, or "unchecked" (nobody has looked yet), saying what to
look at. So a change to the phone's side finds the desktop's,
and the desktop's missing features are listed in one place.

On a pull request, CI also passes the PR's number and the base's copy of the
map: an entry the PR adds or edits names that PR on its Checked line, so the
line says who checked it last, not the commit the branch started from. A PR
into another branch (`pulse`, `linked-rooms`, `all-live`) that merges main also gets
main's copies where the PR meets main and where its base did: an entry main
changed between the two that matches main's copy came in with the merge and
keeps main's Checked line.

The Desktop app line is left out of that comparison: it carries its own
reference, and a desktop PR that catches a feature up changes only that line.

A notifier or desktop file missing on main fails. If GitHub can't be reached
for that lookup, the check warns and skips it, so an outage doesn't block
every PR.
"""

import argparse
import concurrent.futures
import http.client
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

MAP = os.path.join("docs", "FEATURE_MAP.md")
NOTIFIER_PREFIX = "notifier/"
DESKTOP_PREFIX = "desktop/"
# The sibling repos whose files the map names, by the prefix it names them with.
SIBLING_REPOS = {
    NOTIFIER_PREFIX: "hermes-conduit-notifier",
    DESKTOP_PREFIX: "hermes-conduit-desktop",
}
RAW = "https://raw.githubusercontent.com/kaishi00/{repo}/main/"
UNREACHABLE = (OSError, http.client.HTTPException)
# The map names over a thousand sibling files. One lookup at a time took from
# one minute to over seven, most of the CI job's ten.
LOOKUPS_AT_ONCE = 16

CODE_SPAN = re.compile(r"`([^`\n]+)`")
# A file named without a directory: README.md, project.yml.
FILE_NAME = re.compile(r"^[\w.+-]+\.(swift|py|md|mjs|js|json|ya?ml|xcstrings|sh|plist|txt|entitlements)$")
# What every entry has, as the line each part starts with, in this order.
PARTS = ["**Siblings:**", "**Desktop app:**", "**Code**", "**Rulings**", "**Open gaps**",
         "**Checked:**"]
SIBLINGS, DESKTOP, CODE, RULINGS, GAPS, CHECKED = range(len(PARTS))
# What the Desktop app line starts with, and whether it names where (a
# desktop/ path or a desktop PR) or says why.
DESKTOP_STATUS = re.compile(r"(has it|partly|not applicable|gap|unchecked)\b[\s.,:;()-]*", re.IGNORECASE)
NAMES_DESKTOP = re.compile(r"`desktop/[^`\s]+`|\bdesktop#\d+|hermes-conduit-desktop(?:#|/pull/|/issues/)\d+")
DATE = re.compile(r"\b\d{4}-\d{2}-\d{2}\b")
# A PR (#1167) or a commit (64d53c3): hex with a digit in it, so not a word.
CHECKED_AT = re.compile(r"#\d+|\b(?=[a-f]*\d)[0-9a-f]{7,40}\b")


class Unreachable(Exception):
    """GitHub couldn't be asked."""


def is_path(span):
    """Whether a code span names a file or directory rather than a symbol, a
    method or a route: `Conduit/Voice/VoiceTypes.swift`, `docs/`,
    `.github/workflows/ci.yml`, `.coderabbit.yaml` and `notifier/events.py`
    are paths; `session.steer`, `answer_approval`, `.interrupted` and
    `/voice-tools` are not."""
    if any(char.isspace() for char in span) or "://" in span or span.startswith(("/", "-")):
        return False
    return "/" in span or FILE_NAME.match(span) is not None


def paths(text):
    """[(line number, path)] for every path in a code span, outside fenced blocks."""
    found = []
    fenced = False
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        elif not fenced:
            found += [(number, span) for span in CODE_SPAN.findall(line) if is_path(span)]
    return found


def entries(text):
    """[(line number, name, [(line number, line)])] for each `## ` section."""
    found = []
    fenced = False
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        elif fenced:
            continue
        elif line.startswith("## "):
            found.append((number, line[3:].strip(), []))
        elif found:
            found[-1][2].append((number, line))
    return found


def desktop_problem(desktop):
    """What's wrong with an entry's Desktop app line (the text after its
    label), or None."""
    status = DESKTOP_STATUS.match(desktop)
    if not status:
        return ("the Desktop app line starts with has it, partly, not applicable, gap or "
                "unchecked "
                "(Conduit for desktop, hermes-conduit-desktop).")
    said = status.group(1).lower()
    rest = desktop[status.end():].strip()
    if said in ("has it", "partly") and not NAMES_DESKTOP.search(desktop):
        return (f"the Desktop app line says {said}, so it names where: a desktop/ path in "
                "backticks or the desktop PR (desktop#47).")
    if said in ("not applicable", "gap", "unchecked") and not rest:
        return (f"the Desktop app line says {said}, so it says why (not applicable), what "
                "desktop lacks (gap) or what to look at (unchecked).")
    return None


def shape_problems(text):
    """[(line number, problem)] for entries that miss a part, repeat or
    reorder one, or repeat another entry's name."""
    problems = []
    found = entries(text)
    if not found:
        return [(1, "No entries: each feature is a `## ` section.")]
    seen = {}
    for number, name, lines in found:
        if name.lower() in seen:
            problems.append((number, f"Two entries are called {name!r} (the other is on line "
                                     f"{seen[name.lower()]}): give each its own name, or merge them."))
        seen.setdefault(name.lower(), number)
        starts = {part: [n for n, line in lines if line.startswith(part)] for part in PARTS}
        missing = [part.strip("*:") for part in PARTS if not starts[part]]
        if missing:
            problems.append((number, f"{name!r} has no {', '.join(missing)}: every entry has "
                                     "Siblings, Desktop app, Code, Rulings, Open gaps and "
                                     "Checked, in that "
                                     "order (write \"- None known.\" when there's nothing)."))
            continue
        repeated = [part.strip("*:") for part in PARTS if len(starts[part]) > 1]
        if repeated:
            problems.append((number, f"{name!r} has {', '.join(repeated)} more than once."))
            continue
        order = [starts[part][0] for part in PARTS]
        if order != sorted(order):
            problems.append((number, f"{name!r} has its parts out of order: Siblings, Desktop "
                                     "app, Code, Rulings, Open gaps, Checked."))
            continue
        siblings = next(line for n, line in lines if n == order[SIBLINGS])
        if not siblings[len(PARTS[SIBLINGS]):].strip():
            problems.append((order[SIBLINGS], f"{name!r} names no siblings: list them on the "
                                              "Siblings line, after **Siblings:**."))
        # The optional Discovery line after it (scripts/check-guides.py) isn't its reason.
        discovery = min([n for n, line in lines if line.startswith("**Discovery:**")] + [order[CODE]])
        desktop = " ".join(line.strip() for n, line in lines
                           if order[DESKTOP] <= n < min(discovery, order[CODE]))[len(PARTS[DESKTOP]):].strip()
        problem = desktop_problem(desktop)
        if problem:
            problems.append((order[DESKTOP], f"{name!r}: {problem}"))
        code = "\n".join(line for n, line in lines if order[CODE] <= n < order[RULINGS])
        if not any(is_path(span) for span in CODE_SPAN.findall(code)):
            problems.append((order[CODE], f"{name!r} names no path under Code: list where each "
                                          "sibling's code lives, in backticks."))
        checked = next(line for n, line in lines if n == order[CHECKED])
        if not (DATE.search(checked) and CHECKED_AT.search(checked)):
            problems.append((order[CHECKED], f"{name!r}: the Checked line needs the date it was "
                                       "checked against the code (YYYY-MM-DD) and the PR or "
                                       "commit (#1167, 64d53c3)."))
    return problems


def unchecked_edits(base_text, text, pr, main_text=None, main_base_text=None):
    """[(line number, problem)] for entries the PR adds or edits whose Checked
    line doesn't name it. Given main's map where the PR meets main and where
    its base did (a PR into another branch that merges main), an entry main
    changed between the two that matches main's copy came in with main, not
    from the PR."""
    def body(lines):
        # Blank lines at the end come and go as entries are added after it.
        # The Desktop app line (up to Code) carries its own reference, and
        # the Discovery line after it the guides it links.
        kept, desktop = [], False
        for _, line in lines:
            if line.startswith(PARTS[DESKTOP]):
                desktop = True
            elif line.startswith(PARTS[CODE]):
                desktop = False
            if not desktop:
                kept.append(line.rstrip())
        return "\n".join(kept).strip()

    def bodies(map_text):
        return {name.lower(): body(lines) for _, name, lines in entries(map_text)}

    before = bodies(base_text)
    from_main = {}
    if main_text is not None and main_base_text is not None:
        main_before = bodies(main_base_text)
        from_main = {name: copy for name, copy in bodies(main_text).items()
                     if main_before.get(name) != copy}
    named = re.compile(rf"#{pr}\b")
    problems = []
    for _, name, lines in entries(text):
        if body(lines) in (before.get(name.lower()), from_main.get(name.lower())):
            continue
        checked = [(n, line) for n, line in lines if line.startswith(PARTS[CHECKED])]
        if checked and not named.search(checked[0][1]):
            problems.append((checked[0][0], f"{name!r} changes in this PR, so its Checked line "
                                            f"names it: \"**Checked:** <today>, #{pr}.\""))
    return problems


def read_main(repo, path):
    """This file on the sibling repo's main (scripts/check-guides.py), or None."""
    return on_main(repo, path, method="GET") or None


def on_main(repo, path, attempts=3, method="HEAD"):
    """Whether this sibling repo's main has this file; with GET, its bytes."""
    request = urllib.request.Request(RAW.format(repo=repo) + urllib.parse.quote(path),
                                     method=method)
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                return True if method == "HEAD" else response.read()
        except urllib.error.HTTPError as error:
            if error.code == 404:
                return False
            if attempt == attempts - 1:
                raise Unreachable(error) from error
            print(f"fetch failed ({error}), retrying", file=sys.stderr)
        except UNREACHABLE as error:
            if attempt == attempts - 1:
                raise Unreachable(error) from error
            print(f"fetch failed ({error}), retrying", file=sys.stderr)
        time.sleep(2 ** attempt)


def missing_on_main(repo, paths):
    """The paths this sibling repo's main doesn't have. Raises Unreachable, and
    starts no more lookups, once one can't be answered."""
    pool = concurrent.futures.ThreadPoolExecutor(LOOKUPS_AT_ONCE)
    try:
        there = pool.map(lambda path: on_main(repo, path), paths)
        return {path for path, found in zip(paths, there) if not found}
    finally:
        pool.shutdown(cancel_futures=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", default=".")
    parser.add_argument("--notifier-root",
                        help="check notifier/ paths in this checkout instead of on GitHub")
    parser.add_argument("--desktop-root",
                        help="check desktop/ paths in this checkout instead of on GitHub")
    parser.add_argument("--pr", type=int,
                        help="the pull request's number: entries it adds or edits name it")
    parser.add_argument("--base-map", help="the map on the PR's base, to tell which entries it edits")
    parser.add_argument("--main-map",
                        help="for a PR into another branch that merges main, the map on main where "
                             "the PR meets it")
    parser.add_argument("--main-base-map",
                        help="with --main-map, the map on main where the PR's base meets it: an entry "
                             "main changed since then that matches --main-map came in with main")
    args = parser.parse_args(argv)
    if bool(args.pr) != bool(args.base_map):
        parser.error("--pr and --base-map go together")
    if bool(args.main_map) != bool(args.main_base_map):
        parser.error("--main-map and --main-base-map go together")
    if args.main_map and not args.pr:
        parser.error("--main-map and --main-base-map go with --pr and --base-map")

    try:
        with open(os.path.join(args.repo_root, MAP), encoding="utf-8") as fh:
            text = fh.read()
    except OSError as error:
        print(f"::error::Couldn't read {MAP} in {os.path.abspath(args.repo_root)} "
              f"({error.strerror}).")
        return 1
    problems = shape_problems(text)
    if args.pr:
        try:
            with open(args.base_map, encoding="utf-8") as fh:
                base_text = fh.read()
        except OSError as error:
            print(f"::error::Couldn't read the base's map {args.base_map} ({error.strerror}).")
            return 1
        main_text = main_base_text = None
        if args.main_map:
            try:
                with open(args.main_map, encoding="utf-8") as fh:
                    main_text = fh.read()
                with open(args.main_base_map, encoding="utf-8") as fh:
                    main_base_text = fh.read()
            except OSError as error:
                print(f"::error::Couldn't read main's map {error.filename} ({error.strerror}).")
                return 1
        problems += unchecked_edits(base_text, text, args.pr, main_text, main_base_text)
    sibling = {prefix: {} for prefix in SIBLING_REPOS}
    found = paths(text)
    for number, path in found:
        prefix = next((p for p in SIBLING_REPOS if path.startswith(p)), None)
        if prefix:
            sibling[prefix].setdefault(path[len(prefix):], number)
            continue
        local = os.path.join(args.repo_root, path)
        if not (os.path.isdir(local) if path.endswith("/") else os.path.isfile(local)):
            problems.append((number, f"{path} isn't in this repo. Point the entry at where "
                                     "that code lives now."))

    roots = {NOTIFIER_PREFIX: args.notifier_root, DESKTOP_PREFIX: args.desktop_root}
    for prefix, repo in SIBLING_REPOS.items():
        files = {}
        for path, number in sibling[prefix].items():
            if not path or path.endswith("/"):
                problems.append((number, f"{prefix}{path}: name a file in {repo}, "
                                         "not a directory."))
            else:
                files[path] = number
        if roots[prefix]:
            missing = {path for path in files
                       if not os.path.isfile(os.path.join(roots[prefix], path))}
        else:
            try:
                missing = missing_on_main(repo, list(files))
            except Unreachable as error:
                print(f"::warning::Couldn't check {repo} on GitHub ({error}); "
                      "its paths in the feature map weren't checked.")
                continue
        for path in missing:
            problems.append((files[path], f"{prefix}{path} isn't on {repo} main. "
                                          "Point the entry at where that code lives now, or merge "
                                          f"the {prefix.rstrip('/')} change first."))

    for number, problem in sorted(problems):
        print(f"::error file={MAP},line={number}::{problem}")
    if problems:
        return 1
    print(f"{MAP}: {len(entries(text))} entries, {len(found)} paths, all there.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
