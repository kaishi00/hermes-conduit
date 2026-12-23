#!/usr/bin/env python3
"""Does Conduit still handle Hermes' slash commands the way Hermes expects?

Hermes' `slash.exec` refuses about half its commands for a chat like
Conduit's (`unsupported_command`); its clients run those themselves or
leave them out. Hermes publishes which ones in its gateway command parity
table (apps/docs/content/en/developer-guide/gateway-command-parity.md, or
website/docs/developer-guide/gateway-command-parity.md on older checkouts,
generated from its registry). Conduit keeps two lists against it in
AppState+SlashCommands.swift: the commands it runs itself
(`executeSlashCommand`'s cases) and the ones it hides
(`slashCommandsWithoutConduitRoute`). This script compares them, plus
the category Hermes lists quick commands under (`userSlashCommandsCategory`),
plus the argument words Conduit sends for /fast, /reasoning and /approvals, with
a Hermes checkout. A name Hermes has retired (its `RETIRED_COMMANDS`) may
stay hidden: it runs nothing on any surface, and the released Hermes most
hosts still run may list it as a command it refuses.



    python3 scripts/check-hermes-slash-parity.py --hermes-root ../hermes-agent

Exit 0 when they agree; exit 1 with a Markdown list of what drifted (the
weekly workflow, .github/workflows/hermes-parity.yml, files it as an
issue); exit 2 when a file can't be read or parsed.
"""

from __future__ import annotations

import argparse
import ast
import re
import sys
from pathlib import Path

PARITY_DOC = "apps/docs/content/en/developer-guide/gateway-command-parity.md"
LEGACY_PARITY_DOC = "website/docs/developer-guide/gateway-command-parity.md"
PARITY_DOC_CANDIDATES = (PARITY_DOC, LEGACY_PARITY_DOC)
COMMANDS_PY = "hermes_cli/commands.py"
COMMAND_DISCOVERY_PY = "tui_gateway/command_discovery.py"
SLASH_COMMANDS_FILE = "Conduit/Services/AppState+SlashCommands.swift"
MODEL_PICKER = "Conduit/Views/ModelPickerView.swift"
SETTINGS_VIEWS = "Conduit/Views/AuxiliaryViews.swift"

# Hermes argument words Conduit leaves out on purpose. A new Hermes word
# that isn't here is reported, so Conduit decides about it once.
ACKNOWLEDGED_WORDS = {
    # auto/cold are Hermes' adaptive tiers, ultra an alias of ultrafast.
    "fast": {"auto", "cold", "ultra", "status", "on", "off", "--global"},
    # Display toggles for terminals, not effort levels.
    "reasoning": {"show", "hide", "on", "off", "full", "clamp", "--global"},
    # One chat's own mode, typed in that chat: Hermes answers it there and
    # writes nothing to the profile, whose modes are the ones Conduit lists.
    "approvals": {"preapproved"},
}

# Commands Conduit runs only in some forms, so they stay hidden while
# `executeSlashCommand` has a case for them: Hermes 0.23.6's `/reload mcp`
# and `/reload skills` run as `/reload-mcp` and `/reload-skills`, while bare
# `/reload` (the terminal's .env) is Hermes' and stays out of the suggestions.
PARTIAL_ROUTES = {"reload"}


class ParseError(Exception):
    pass


def resolve_parity_doc(hermes_root: Path) -> tuple[Path, str]:
    """Return `(path, relative_path)` for the Hermes command parity doc,
    preferring the current docs path and falling back to the legacy path."""
    for rel in PARITY_DOC_CANDIDATES:
        candidate = hermes_root / rel
        if candidate.is_file():
            return candidate, rel
    checked = ", ".join(PARITY_DOC_CANDIDATES)
    raise FileNotFoundError(f"gateway command parity doc not found under {hermes_root} (checked: {checked})")


def parse_parity_table(text: str, source: str = PARITY_DOC) -> dict[str, tuple[set[str], str]]:
    """Canonical command -> (its name and aliases, the slash.exec column)."""
    rows: dict[str, tuple[set[str], str]] = {}
    pattern = re.compile(r"^\| `/([^`]+)`(?: \(([^)]*)\))? \| ([^|]+) \|", re.MULTILINE)
    for match in pattern.finditer(text):
        name = match.group(1).strip().lower()
        aliases = {a.strip().lstrip("/").lower() for a in (match.group(2) or "").split(",") if a.strip()}
        rows[name] = ({name} | aliases, match.group(3).strip())
    if not rows:
        raise ParseError(f"no command rows in {source}")
    return rows


def parse_registry_subcommands(text: str) -> dict[str, list[str]]:
    """Command name -> its `subcommands=(...)` words in Hermes' registry."""
    subs: dict[str, list[str]] = {}
    for chunk in text.split("CommandDef(")[1:]:
        name = re.match(r'\s*"([^"]+)"', chunk)
        words = re.search(r"(?<![\w])subcommands=\(([^)]*)\)", chunk)
        if name and words:
            subs[name.group(1)] = re.findall(r'"([^"]*)"', words.group(1))
    if not subs:
        raise ParseError(f"no subcommands in {COMMANDS_PY}")
    return subs


def parse_retired_commands(text: str) -> set[str]:
    """Hermes' retired names (`RETIRED_COMMANDS`' keys); none on a Hermes
    from before the table, or when the table is empty. A table this can't
    read is a ParseError, never a silent empty set."""
    tree = ast.parse(text)
    for node in tree.body:
        if isinstance(node, ast.AnnAssign):
            target, value = node.target, node.value
        elif isinstance(node, ast.Assign) and len(node.targets) == 1:
            target, value = node.targets[0], node.value
        else:
            continue
        if not (isinstance(target, ast.Name) and target.id == "RETIRED_COMMANDS"):
            continue
        try:
            table = ast.literal_eval(value)
        except (ValueError, TypeError, SyntaxError) as error:
            raise ParseError(f"RETIRED_COMMANDS in {COMMANDS_PY} isn't a plain dict: {error}") from error
        if not isinstance(table, dict) or not all(isinstance(k, str) for k in table):
            raise ParseError(f"RETIRED_COMMANDS in {COMMANDS_PY} isn't a dict of names")
        return set(table)
    return set()


def parse_user_commands_category(text: str) -> str:
    """The category Hermes' `command_discovery` lists the user's
    `quick_commands` under (the name `_catalog_quick_commands` adds each one
    with). Conduit tells a quick command from a built-in by that name, so a
    rename there silently drops quick commands named like a hidden built-in.
    A function this can't read is a ParseError, never a silent pass."""
    start = text.find("def _catalog_quick_commands(")
    if start < 0:
        raise ParseError(f"_catalog_quick_commands not found in {COMMAND_DISCOVERY_PY}")
    end = text.find("\ndef ", start + 1)
    body = text[start:end if end >= 0 else len(text)]
    names = set(re.findall(r'cat\.add\(f"/\{qname\}", [^,]+, "([^"]+)"\)', body))
    if len(names) != 1:
        raise ParseError(f"quick commands' category not found in {COMMAND_DISCOVERY_PY}")
    return names.pop()


def parse_swift_string_constant(text: str, name: str) -> str:
    match = re.search(rf'static let {re.escape(name)} = "([^"]*)"', text)
    if not match:
        raise ParseError(f"{name} not found in {SLASH_COMMANDS_FILE}")
    return match.group(1)


def parse_swift_string_set(text: str, name: str) -> set[str]:
    match = re.search(rf"static let {re.escape(name)}: Set<String> = \[(.*?)\]", text, re.DOTALL)
    if not match:
        raise ParseError(f"{name} not found in {SLASH_COMMANDS_FILE}")
    return set(re.findall(r'"([^"]+)"', match.group(1)))


def parse_native_routes(text: str) -> set[str]:
    """The command names `executeSlashCommand` handles before slash.exec."""
    start = text.find("// Client-side special cases")
    end = text.find("\n        default:", start)
    if start < 0 or end < 0:
        raise ParseError(f"executeSlashCommand's local cases not found in {SLASH_COMMANDS_FILE}")
    names: set[str] = set()
    for case in re.findall(r"^\s+case ((?:\"[^\"]+\",?\s*)+):", text[start:end], re.MULTILINE):
        names.update(re.findall(r'"([^"]+)"', case))
    return names


def parse_swift_enum_raw_values(text: str, enum_name: str) -> set[str]:
    """The raw values of a `String` enum's leading `case` lines (blank and
    comment lines between them allowed)."""
    match = re.search(rf"enum {re.escape(enum_name)}: String[^{{]*\{{\n", text)
    if not match:
        raise ParseError(f"enum {enum_name} not found")
    values: set[str] = set()
    for line in text[match.end():].splitlines():
        line = line.strip()
        if not line or line.startswith("//"):
            continue
        if not line.startswith("case "):
            break
        for item in line[len("case "):].split(","):
            item = item.strip()
            raw = re.search(r'=\s*"([^"]*)"', item)
            values.add(raw.group(1) if raw else item)
    return values


def parse_approval_modes(text: str) -> set[str]:
    match = re.search(r'"approvals\.mode": \[(.*?)\]', text)
    if not match:
        raise ParseError(f"approvals.mode titles not found in {SETTINGS_VIEWS}")
    return set(re.findall(r'"([\w-]+)":', match.group(1)))


def find_drift(
    parity: dict[str, tuple[set[str], str]],
    registry_subs: dict[str, list[str]],
    hidden: set[str],
    native: set[str],
    conduit_words: dict[str, set[str]],
    retired: set[str] = frozenset(),
    categories: tuple[str, str] | None = None,
) -> list[str]:
    """`categories`: (Hermes' category for quick commands, Conduit's)."""
    problems: list[str] = []
    if categories is not None and categories[0] != categories[1]:
        problems.append(
            f"Hermes lists the user's quick commands under \"{categories[0]}\", and Conduit looks for "
            f"\"{categories[1]}\": set `userSlashCommandsCategory` to the new name, or quick commands named "
            "like a hidden built-in go back to being dropped."
        )
    verdict_of = {name: verdict for names, verdict in parity.values() for name in names}

    for canonical, (names, verdict) in sorted(parity.items()):
        if verdict != "refused":
            continue
        missing = sorted(names - hidden - native)
        if missing:
            problems.append(
                f"Hermes refuses `/{canonical}` for Conduit chats, and Conduit neither runs nor hides "
                f"{', '.join('`/' + n + '`' for n in missing)}: add them to "
                "`slashCommandsWithoutConduitRoute` or give the command a route."
            )
    for name in sorted(hidden):
        verdict = verdict_of.get(name)
        if verdict is None:
            if name in retired:
                continue
            problems.append(f"`/{name}` is no longer a Hermes command: drop it from `slashCommandsWithoutConduitRoute`.")
        elif verdict != "refused":
            problems.append(
                f"Hermes now runs `/{name}` through slash.exec ({verdict}): take it out of "
                "`slashCommandsWithoutConduitRoute`."
            )
    for name in sorted((hidden & native) - PARTIAL_ROUTES):
        problems.append(f"`/{name}` is both hidden and run by Conduit: keep one.")

    for command, words in sorted(conduit_words.items()):
        hermes = set(registry_subs.get(command, []))
        if not hermes:
            problems.append(f"Hermes' `/{command}` lists no subcommands any more; Conduit sends {sorted(words)}.")
            continue
        for word in sorted(words - hermes):
            problems.append(f"Conduit sends `/{command} {word}`, which Hermes no longer offers.")
        for word in sorted(hermes - words - ACKNOWLEDGED_WORDS.get(command, set())):
            problems.append(
                f"Hermes offers `/{command} {word}`, which Conduit doesn't: offer it, or list it in "
                "ACKNOWLEDGED_WORDS in scripts/check-hermes-slash-parity.py."
            )
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--hermes-root", required=True, type=Path)
    parser.add_argument("--repo-root", default=Path(__file__).resolve().parent.parent, type=Path)
    parser.add_argument("--report", type=Path, help="write the Markdown report here too")
    args = parser.parse_args(argv)

    try:
        parity_path, parity_rel = resolve_parity_doc(args.hermes_root)
        parity = parse_parity_table(parity_path.read_text(), source=parity_rel)
        commands_py = (args.hermes_root / COMMANDS_PY).read_text()
        registry_subs = parse_registry_subcommands(commands_py)
        retired = parse_retired_commands(commands_py)
        hermes_category = parse_user_commands_category((args.hermes_root / COMMAND_DISCOVERY_PY).read_text())
        app_state = (args.repo_root / SLASH_COMMANDS_FILE).read_text()
        picker = (args.repo_root / MODEL_PICKER).read_text()
        hidden = parse_swift_string_set(app_state, "slashCommandsWithoutConduitRoute")
        conduit_category = parse_swift_string_constant(app_state, "userSlashCommandsCategory")
        native = parse_native_routes(app_state)
        conduit_words = {
            "fast": parse_swift_enum_raw_values(picker, "ModelSpeed"),
            "reasoning": parse_swift_enum_raw_values(picker, "ReasoningEffortLevel"),
            "approvals": parse_approval_modes((args.repo_root / SETTINGS_VIEWS).read_text()),
        }
    except (OSError, ParseError, SyntaxError) as error:
        print(f"::error::{error}", file=sys.stderr)
        return 2

    problems = find_drift(parity, registry_subs, hidden, native, conduit_words, retired, (hermes_category, conduit_category))
    if not problems:
        print(f"OK: {len(parity)} Hermes commands, {len(native)} run by Conduit, {len(hidden)} hidden; words match.")
        return 0
    report = "\n".join(
        ["Conduit's slash-command handling has drifted from Hermes main:", ""]
        + [f"- {p}" for p in problems]
        + ["", f"Source: Hermes `{parity_rel}`, `{COMMANDS_PY}` and `{COMMAND_DISCOVERY_PY}`."]
    )
    print(report)
    if args.report:
        try:
            args.report.write_text(report + "\n")
        except OSError as error:
            print(f"::error::{error}", file=sys.stderr)
            return 2
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # an unexpected failure is not drift (exit 1)
        import traceback
        traceback.print_exc()
        sys.exit(2)
