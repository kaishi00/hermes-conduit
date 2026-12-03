#!/usr/bin/env python3
"""Why an incremental build recompiled what it did, from an xcodebuild log.

The build passes `-driver-show-incremental` (ci-build-for-testing.sh), so
the Swift driver says, for each target, which inputs it queued and why:
`remark: Incremental compilation: <message> {compile: X.o <= X.swift}`.
The ones that matter for a slow build are the roots: the files whose
interface changed, and the names in them that other files depend on, which
the driver traces as `Traced: <root> -> <name> -> ... in Y.swift`. On
2026-12-02 a third of PR Smoke runs rebuilt 280-873 of the app's files from
one such change (a new View in #3751 rebuilt 868), and the build log never
said which.

Prints a short summary for the build step's notice: the roots by how many
files they sent to compile, then how many inputs each kind of remark covered.
Prints nothing when the log holds no remarks (a build without the flag).

  ci-build-rebuild-causes.py BUILD_LOG
"""

import re
import sys
from collections import Counter, defaultdict

REMARK = re.compile(r"remark: Incremental compilation: (.*)$")
SWIFT = re.compile(r"((?:/[^\s'{}]*/)?[A-Za-z0-9_+.-]+\.swift)\b")
COMPILE = re.compile(r"\{compile: [^}]*<= ([^}\s]+\.swift)\}")
QUOTED = re.compile(r"'([^']+)'")
TOP = 8


def short(path):
    return path.rsplit("/", 1)[-1]


def kind(message):
    """The remark's kind: its words before any brace, colon or file name."""
    head = re.split(r"[{:]|\S+\.swift", message, maxsplit=1)[0]
    return " ".join(head.split()) or "other"


def root_of(trace):
    """(file, name, dependent) for a `Traced:` chain: the file whose
    interface changed, the first name the chain went through, and the file it
    sent to compile. Files stay full paths, so same-named files in two
    targets stay apart; `short` is for display."""
    steps = [step.strip() for step in trace.split("->")]
    files = [SWIFT.findall(step) for step in steps]
    root_file = next((found[-1] for found in files if found), "?")
    name = next((QUOTED.findall(step)[0] for step in steps if QUOTED.findall(step)), "")
    dependent = files[-1][-1] if files and files[-1] else ""
    return root_file, name, dependent


def summarize(lines):
    kinds = Counter()
    queued = set()
    changed = {}
    dependents = defaultdict(set)
    for line in lines:
        m = REMARK.search(line)
        if not m:
            continue
        message = m.group(1).strip()
        compiled = COMPILE.search(message)
        # "May skip" is only a first look; the queue decision that follows is the reason.
        if compiled and not message.startswith("May skip"):
            source = compiled.group(1)
            if source not in queued:
                queued.add(source)
                kinds[kind(message)] += 1
        if message.startswith("Traced:"):
            root, name, dependent = root_of(message[len("Traced:"):])
            if dependent and dependent != root:
                dependents[(root, name)].add(dependent)
        elif "changed" in message.lower() and not compiled:
            for name in SWIFT.findall(message):
                changed.setdefault(name, None)
    return kinds, dependents, changed, len(queued)


def describe(kinds, dependents, changed, queued):
    if not (kinds or dependents or changed):
        return ""
    out = []
    if dependents:
        out.append("roots (changed file, name: files it sent to compile):")
        ranked = sorted(dependents.items(), key=lambda item: (-len(item[1]), item[0]))
        shown = ranked[:TOP]
        bases = Counter(short(root) for root in {root for (root, _), _ in shown})
        for (root, name), files in shown:
            label = short(root)
            if bases[label] > 1:  # same-named files in two targets: name the folder too
                label = "/".join(root.rsplit("/", 2)[-2:])
            out.append(f"  {label}{', ' + name if name else ''}: {len(files)}")
    elif changed:
        out.append("changed: " + ", ".join(short(name) for name in list(changed)[:TOP]))
    if kinds:
        out.append(f"{queued} inputs: " + "; ".join(f"{n} {k}" for k, n in kinds.most_common(5)))
    return "\n".join(out)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 1:
        print("usage: ci-build-rebuild-causes.py BUILD_LOG", file=sys.stderr)
        return 2
    try:
        with open(argv[0], encoding="utf-8", errors="replace") as log:
            text = describe(*summarize(log))
    except OSError as error:
        print(f"cannot read the build log: {error}", file=sys.stderr)
        return 1
    if text:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
