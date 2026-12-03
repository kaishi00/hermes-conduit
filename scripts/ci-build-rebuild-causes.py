#!/usr/bin/env python3
"""Why an incremental build recompiled what it did, from an xcodebuild log.

The build passes `-driver-show-incremental` (ci-build-for-testing.sh), so
the Swift driver says, for each target, which inputs it queued and why.
Xcode 27.2 prints these as `note: Incremental compilation: <message>
{compile: X.o <= X.swift} (in target 'T' from project 'P')` (older drivers
said `remark:`; REMARK takes both). #3814's own run showed what they hold:
the SDK modules the driver rebuilt ("Following explicit module dependencies
will be re-built"), the ones it called "older than input file", a target
where it turned incremental off, the changed inputs, and any traced roots
(`Traced: <root> -> <name> -> ... in Y.swift`). On 2026-12-02 a third of PR
Smoke runs rebuilt 280-873 of the app's files, and the build log never said
why.

Prints a short summary for the build step's notice. Prints nothing when the
log holds no such notes (a build without the flag).

  ci-build-rebuild-causes.py BUILD_LOG
"""

import re
import sys
from collections import Counter, defaultdict

# Xcode 27.2 prints the driver's remarks as `note:` lines ending in the target.
REMARK = re.compile(r"(?:remark|note): Incremental compilation: (.*?)"
                    r"(?: \(in target '([^']+)' from project '[^']*'\))?\s*$")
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
    """What the driver said, per target: the inputs it queued by kind, the
    traced roots, the changed files, the SDK modules it rebuilt (and those it
    called older than their inputs), and where it turned incremental off."""
    kinds = Counter()
    queued = set()
    changed = {}
    dependents = defaultdict(set)
    rebuilt = {}
    stale = defaultdict(set)
    disabled = {}
    for line in lines:
        m = REMARK.search(line)
        if not m:
            continue
        message, target = m.group(1).strip(), m.group(2) or ""
        compiled = COMPILE.search(message)
        # "May skip" is only a first look and "Skipping" queues nothing; the
        # queue decision is the reason a file compiled.
        if compiled and not message.startswith(("May skip", "Skipping")):
            source = (target, compiled.group(1))
            if source not in queued:
                queued.add(source)
                kinds[kind(message)] += 1
        if message.startswith("Scheduling changed input") and compiled:
            changed.setdefault(compiled.group(1), None)
        elif message.startswith("Traced:"):
            root, name, dependent = root_of(message[len("Traced:"):])
            if dependent and dependent != root:
                dependents[(root, name)].add(dependent)
        elif message.startswith("Following explicit module dependencies will be re-built:"):
            rebuilt[target] = message.count("(")
        elif message.startswith("Dependency module ") and " is older than input file " in message:
            stale[target].add(message[len("Dependency module "):].split(" is older", 1)[0].strip("'"))
        elif message.startswith("Incremental compilation has been disabled"):
            disabled[target] = message.split(", because ", 1)[-1].split(":", 1)[0]
        elif "changed" in message.lower() and not compiled:
            for name in SWIFT.findall(message):
                changed.setdefault(name, None)
    return {"kinds": kinds, "queued": len(queued), "changed": changed, "dependents": dependents,
            "rebuilt": rebuilt, "stale": stale, "disabled": disabled}


def describe(found):
    kinds, dependents, changed = found["kinds"], found["dependents"], found["changed"]
    rebuilt, stale, disabled = found["rebuilt"], found["stale"], found["disabled"]
    if not (kinds or dependents or changed or rebuilt or stale or disabled):
        return ""
    out = []
    names = sorted(set().union(*stale.values())) if stale else []
    stale_part = (f"{len(names)} called older than their SDK inputs"
                  f" ({', '.join(names[:5])}{', ...' if len(names) > 5 else ''})") if names else ""
    if rebuilt:
        line = f"SDK module builds: {sum(rebuilt.values())} in {len(rebuilt)} targets"
        out.append(line + (f"; {stale_part}" if stale_part else ""))
    elif stale_part:
        out.append(f"SDK modules: {stale_part}")
    for target, reason in sorted(disabled.items()):
        out.append(f"incremental off in {target or 'a target'}: {reason}")
    if dependents:
        out.append("roots (changed file, name: files it sent to compile):")
        shown = sorted(dependents.items(), key=lambda item: (-len(item[1]), item[0]))[:TOP]
        bases = Counter(short(root) for root in {root for (root, _), _ in shown})
        for (root, name), files in shown:
            label = short(root)
            if bases[label] > 1:  # same-named files in two targets: name the folder too
                label = "/".join(root.rsplit("/", 2)[-2:])
            out.append(f"  {label}{', ' + name if name else ''}: {len(files)}")
    if changed:
        names = [short(name) for name in changed]
        out.append(f"changed: {', '.join(names[:TOP])}{', ...' if len(names) > TOP else ''}")
    if kinds:
        out.append(f"{found['queued']} inputs queued: " + "; ".join(f"{n} {k}" for k, n in kinds.most_common(5)))
    return "\n".join(out)


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 1:
        print("usage: ci-build-rebuild-causes.py BUILD_LOG", file=sys.stderr)
        return 2
    try:
        with open(argv[0], encoding="utf-8", errors="replace") as log:
            text = describe(summarize(log))
    except OSError as error:
        print(f"cannot read the build log: {error}", file=sys.stderr)
        return 1
    if text:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
