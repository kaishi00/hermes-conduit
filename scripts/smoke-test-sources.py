#!/usr/bin/env python3
"""The ConduitTests files a Smoke run needs to build its selected tests.

A PR's Smoke run used to compile all ~400 test files, and on about three in
four runs (any change to the app's interface) it recompiled every one of them,
2-4 minutes of a 3-core hosted runner (27 runs, 2026-12-02). The tests it runs
come from a handful of classes, so a PR builds only those classes' files and
what they use: every file that declares or extends a selected class, the
bundle's principal class, and then, until nothing new comes in, every file
declaring a top-level name an included file mentions and every file extending
a type an included file declares. Every file that isn't Swift (fixtures) is
kept. Over-including is harmless; a helper this misses fails the build with
errors only in ConduitTests, and ci-build-for-testing.sh then builds the whole
test target from project.yml (SMOKE_FULL_TESTS_SPEC).

Pushes and the nightly build every test, so a test a PR stops compiling
without selecting it fails main's push run after the merge.

  smoke-test-sources.py --repo-root . --classes A,B/testX --overlay ci-smoke-project.yml

The overlay includes project.yml by a path relative to itself, so it goes in
the repository's root.
"""
import argparse
import json
import os
import re
import sys

TESTS_DIR = "ConduitTests"
# The bundle's NSPrincipalClass (project.yml): always built.
ALWAYS = ("TestBundleObserver.swift",)

ATTRS = r"(?:@\w+(?:\([^)]*\))?\s+)*"
MODS = r"(?:(?:public|internal|fileprivate|private|final|open|nonisolated|indirect|static|class|override|mutating|convenience|required|lazy|dynamic|weak|unowned)\s+)*"
KIND = r"(?:class|struct|enum|protocol|actor|typealias|func|let|var)"
# Column 0 only: the file's top-level names. A private or fileprivate one is
# out of every other file's reach, so it never pulls a file in.
DECL = re.compile(r"^" + ATTRS + r"(" + MODS + r")" + KIND + r"\s+([A-Za-z_][A-Za-z0-9_]*)", re.M)
# A top-level extension, its type, and whether it adds conformances.
EXT = re.compile(
    r"^" + ATTRS + r"((?:public|internal|fileprivate|private)\s+)?"
    r"extension\s+([A-Za-z_][A-Za-z0-9_.]*)([^{]*)\{",
    re.M,
)
# A member an extension adds directly, or an init (its first label or `)`).
MEMBER = re.compile(r"^[ \t]*" + ATTRS + r"(" + MODS + r")" + r"(?:(?:func|let|var|case|class|struct|enum|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)|init\??\s*\(\s*([A-Za-z_][A-Za-z0-9_]*|\)))", re.M)
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Strings and comments in one pass: whichever starts first wins, so a URL's
# // stays in its string and a quote inside a comment stays in the comment.
NOISE = re.compile(
    r'(?P<raw>(?P<hashes>#+)(?:"""[\s\S]*?"""|"[^\n]*?")(?P=hashes))'  # #"..."# and #"""..."""#
    r'|(?P<str>"""(?:\\[\s\S]|[^\\])*?"""|"(?:\\.|[^"\\\n])*")'
    r'|//[^\n]*|/\*[\s\S]*?\*/'
)


def private(mods):
    return bool({"private", "fileprivate"} & set(mods.split()))


def direct_members(code, open_brace):
    """The lines directly inside the block that opens at open_brace (its own
    members, not a method's locals), joined, one per line."""
    depth = 0
    lines = []
    line = []
    for ch in code[open_brace:]:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                break
        if ch == "\n":
            lines.append("".join(line))
            line = []
        elif depth == 1 and ch != "{":
            line.append(ch)
        elif depth > 1 and line and not line[-1].isspace():
            # The rest of a line that opened a deeper block isn't a member.
            line.append(" ")
    lines.append("".join(line))
    return "\n".join(lines)


def strip(text):
    """Code without comments or string contents, so neither adds a name or a brace."""
    # Each keeps its newlines, so the ^ anchors still see the lines after it.
    def blank(m):
        lines = "\n" * m.group(0).count("\n")
        return ('""' if m.group("raw") or m.group("str") else " ") + lines
    return NOISE.sub(blank, text)


def scan(repo_root):
    """(Swift files with their names, every other file under ConduitTests)."""
    files = {}
    others = []
    root = os.path.join(repo_root, TESTS_DIR)
    for dirpath, _, names in os.walk(root):
        for name in names:
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, repo_root)
            if not name.endswith(".swift"):
                if name != ".DS_Store":
                    others.append(rel)
                continue
            with open(path, encoding="utf-8") as fh:
                code = strip(fh.read())
            extends = set()
            provides = set()
            conforms = set()
            for m in EXT.finditer(code):
                access, base = m.group(1) or "", m.group(2).split(".")[0]
                extends.add(base)
                if ":" in m.group(3):
                    conforms.add(base)
                for mods, member, label in MEMBER.findall(direct_members(code, m.end() - 1)):
                    # A member's own access level wins; without one it takes the extension's.
                    own = {"public", "open", "internal", "private", "fileprivate"} & set(mods.split())
                    if private(mods if own else access):
                        continue
                    # An init is called by the type's name, whatever its labels.
                    provides.add((base, base if label else member))
            files[rel] = {
                "declares": {n for mods, n in DECL.findall(code) if not private(mods)},
                "extends": extends,
                # (type, name) for each member the file's extensions add.
                "provides": provides,
                # Types the file's extensions make conform to a protocol.
                "conforms": conforms,
                "mentions": set(IDENT.findall(code)),
            }
    return files, sorted(others)


def select(files, classes):
    declared_in = {}
    extended_in = {}
    provided_in = {}
    conformed_in = {}
    for rel, info in files.items():
        for name in info["declares"]:
            declared_in.setdefault(name, set()).add(rel)
        for name in info["extends"]:
            extended_in.setdefault(name, set()).add(rel)
        for base, name in info["provides"]:
            provided_in.setdefault(name, set()).add((base, rel))
        for name in info["conforms"]:
            conformed_in.setdefault(name, set()).add(rel)
    chosen = set()
    why = {}
    missing = []
    for cls in classes:
        # Every file of a selected class: its tests may be in any of them.
        hits = declared_in.get(cls, set()) | extended_in.get(cls, set())
        if not hits:
            missing.append(cls)
        chosen |= hits
        for rel in hits:
            why.setdefault(rel, f"selected {cls}")
    for rel in files:
        if os.path.basename(rel) in ALWAYS:
            chosen.add(rel)
            why[rel] = "principal class"
    while True:
        # Types an extension member can be reached through: the app's and
        # the SDK's (no test file declares them) and those of chosen files.
        in_play = {name for rel in chosen for name in files[rel]["declares"]}
        wanted = {}
        for rel in sorted(chosen):
            user = os.path.basename(rel)
            for name in sorted(files[rel]["mentions"]):
                # What declares a name the file uses, a conformance a type it
                # uses may need, and an extension member it may call.
                for other in declared_in.get(name, ()):
                    wanted.setdefault(other, f"declares {name}, used by {user}")
                for other in conformed_in.get(name, ()):
                    wanted.setdefault(other, f"conforms {name}, used by {user}")
                for base, other in provided_in.get(name, ()):
                    if base in in_play or base not in declared_in:
                        wanted.setdefault(other, f"adds {base}.{'init' if name == base else name}, used by {user}")
        new = set(wanted) - chosen
        if not new:
            return sorted(chosen), missing, why
        for rel in new:
            why[rel] = wanted[rel]
        chosen |= new


def overlay(sources):
    lines = [
        "# Generated by scripts/smoke-test-sources.py for one PR Smoke run: the",
        "# ConduitTests target builds only the files its selected tests need.",
        "include:",
        "  - path: project.yml",
        "targets:",
        "  ConduitTests:",
        "    sources:REPLACE:",
    ]
    lines += [f"      - path: {json.dumps(rel)}" for rel in sources]
    return "\n".join(lines) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo-root", default=".")
    ap.add_argument("--classes", required=True, help="unit_csv: Class or Class/testMethod, comma-separated")
    ap.add_argument("--overlay", help="write an xcodegen overlay here")
    ap.add_argument("--why", action="store_true", help="print why each file is built")
    args = ap.parse_args(argv)
    classes = sorted({c.split("/")[0].strip() for c in args.classes.split(",") if c.strip()})
    if not classes:
        print("smoke-test-sources: no classes", file=sys.stderr)
        return 2
    files, others = scan(args.repo_root)
    sources, missing, why = select(files, classes)
    if missing:
        # A class the inventory knows but this scan can't place: build every
        # test rather than guess.
        print(f"smoke-test-sources: no file declares {', '.join(missing)}; building every test", file=sys.stderr)
        return 3
    if args.overlay:
        with open(args.overlay, "w", encoding="utf-8") as fh:
            fh.write(overlay(sources + others))
    if args.why:
        for rel in sources:
            print(f"  {rel}: {why[rel]}")
    print(f"smoke-test-sources: {len(sources)} of {len(files)} test files for {len(classes)} classes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
