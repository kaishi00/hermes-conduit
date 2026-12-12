"""Regression coverage for scripts/check-hermes-slash-parity.py."""

import os
import tempfile
import unittest
from pathlib import Path

from _util import SCRIPTS_DIR, load_module

check = load_module("check_hermes_slash_parity", "check-hermes-slash-parity.py")
ROOT = os.path.dirname(SCRIPTS_DIR)

PARITY = """\
| Command | Gateway (`slash.exec`) | Classic CLI | Ink | Desktop | ACP | Notes |
|---|---|---|---|---|---|---|
| `/agents` (/tasks) | refused | x | x | action: agents | x |  |
| `/fast` | control | x | x | unavailable: advanced | x |  |
| `/steer` (/s) | refused | x | x | action: steer | x |  |
| `/status` | read | x | x | x | x |  |
"""

COMMANDS = """\
COMMAND_REGISTRY = [
    CommandDef("fast", "Fast mode", "Configuration",
               subcommands=("normal", "fast", "auto"), desktop="advanced"),
    CommandDef("skills", "Skills", "Tools",
               subcommands=("search", "pending"),
               desktop_subcommands=("pending",)),
]

RETIRED_COMMANDS: dict[str, str] = {
    "snapshot": "backup snapshot",
    "set-home": "sethome",
}
"""


class CheckHermesSlashParityTests(unittest.TestCase):
    def drift(self, hidden=frozenset({"agents", "tasks"}), native=frozenset({"steer", "s"}), fast=frozenset({"normal", "fast"})):
        return check.find_drift(
            check.parse_parity_table(PARITY),
            check.parse_registry_subcommands(COMMANDS),
            set(hidden),
            set(native),
            {"fast": set(fast)},
            check.parse_retired_commands(COMMANDS),
        )

    def test_matching_lists_report_nothing(self):
        self.assertEqual(self.drift(), [])

    def test_a_refused_alias_left_visible_is_reported(self):
        problems = self.drift(hidden={"agents"})
        self.assertEqual(len(problems), 1)
        self.assertIn("`/tasks`", problems[0])

    def test_a_hidden_command_hermes_now_runs_is_reported(self):
        problems = self.drift(hidden={"agents", "tasks", "status"})
        self.assertEqual(len(problems), 1)
        self.assertIn("Hermes now runs `/status`", problems[0])

    def test_a_new_hermes_word_and_a_dropped_one_are_reported(self):
        problems = self.drift(fast={"normal", "fast", "turbo"})
        self.assertEqual(problems, ["Conduit sends `/fast turbo`, which Hermes no longer offers."])
        check.ACKNOWLEDGED_WORDS["fast"].discard("auto")
        try:
            self.assertIn("Hermes offers `/fast auto`", self.drift()[0])
        finally:
            check.ACKNOWLEDGED_WORDS["fast"].add("auto")

    def test_a_hidden_retired_name_is_not_reported(self):
        self.assertEqual(check.parse_retired_commands(COMMANDS), {"snapshot", "set-home"})
        self.assertEqual(self.drift(hidden={"agents", "tasks", "snapshot", "set-home"}), [])
        problems = self.drift(hidden={"agents", "tasks", "battery"})
        self.assertEqual(problems, ["`/battery` is no longer a Hermes command: drop it from `slashCommandsWithoutConduitRoute`."])

    def test_a_hermes_without_retired_names_has_none(self):
        self.assertEqual(check.parse_retired_commands(COMMANDS.split("RETIRED_COMMANDS")[0]), set())

    def test_retired_names_parse_on_one_line_and_fail_loudly_when_unreadable(self):
        self.assertEqual(check.parse_retired_commands('RETIRED_COMMANDS = {"snap": "backup snapshot", "hb": "loop"}'), {"snap", "hb"})
        with self.assertRaises(check.ParseError):
            check.parse_retired_commands("RETIRED_COMMANDS = dict(snap='backup snapshot')")

    def test_retired_names_read_past_a_brace_in_a_value_and_an_empty_table_is_none(self):
        text = 'RETIRED_COMMANDS: dict[str, str] = {"snap": "use } instead", "snapshot": "backup snapshot"}'
        self.assertEqual(check.parse_retired_commands(text), {"snap", "snapshot"})
        self.assertEqual(check.parse_retired_commands("RETIRED_COMMANDS: dict[str, str] = {}"), set())

    def test_registry_reads_subcommands_not_the_desktop_narrowing(self):
        self.assertEqual(check.parse_registry_subcommands(COMMANDS)["skills"], ["search", "pending"])

    def test_a_renamed_quick_commands_category_is_reported(self):
        discovery = (
            "def _catalog_quick_commands(cat, load_cfg):\n"
            "    cat.cat_map.setdefault(\"User commands\", [])\n"
            "    cat.add(f\"/{qname}\", desc, \"User commands\")\n\n"
            "def other():\n    cat.add(f\"/{qname}\", desc, \"Elsewhere\")\n"
        )
        hermes = check.parse_user_commands_category(discovery)
        self.assertEqual(hermes, "User commands")
        args = (
            check.parse_parity_table(PARITY), check.parse_registry_subcommands(COMMANDS),
            {"agents", "tasks"}, {"steer", "s"}, {"fast": {"normal", "fast"}},
            check.parse_retired_commands(COMMANDS),
        )
        self.assertEqual(check.find_drift(*args, (hermes, "User commands")), [])
        problems = check.find_drift(*args, (hermes, "Your commands"))
        self.assertEqual(len(problems), 1)
        self.assertIn('"User commands"', problems[0])
        self.assertIn('"Your commands"', problems[0])
        renamed = discovery.replace('desc, "User commands")', 'desc, "Quick commands")')
        self.assertEqual(check.parse_user_commands_category(renamed), "Quick commands")
        with self.assertRaises(check.ParseError):
            check.parse_user_commands_category("def other():\n    pass\n")
        with self.assertRaises(check.ParseError):
            check.parse_user_commands_category("def _catalog_quick_commands(cat):\n    pass\n")

    def test_conduit_sources_parse(self):
        with open(os.path.join(ROOT, check.SLASH_COMMANDS_FILE), encoding="utf-8") as fh:
            app_state = fh.read()
        with open(os.path.join(ROOT, check.MODEL_PICKER), encoding="utf-8") as fh:
            picker = fh.read()
        native = check.parse_native_routes(app_state)
        self.assertTrue({"steer", "queue", "stop", "new", "compress", "undo", "retry", "restart"} <= native)
        self.assertEqual(check.parse_swift_string_constant(app_state, "userSlashCommandsCategory"), "User commands")
        self.assertIn("save", check.parse_swift_string_set(app_state, "slashCommandsWithoutConduitRoute"))
        # Hidden and run by Conduit only where it runs some forms (`/reload mcp`, not bare `/reload`).
        hidden = check.parse_swift_string_set(app_state, "slashCommandsWithoutConduitRoute")
        self.assertEqual(hidden & native, check.PARTIAL_ROUTES)
        self.assertEqual(check.find_drift({}, {}, hidden & native, native, {}, retired=hidden & native), [])
        self.assertEqual(check.parse_swift_enum_raw_values(picker, "ModelSpeed"), {"normal", "fast", "ultrafast"})
        self.assertIn("none", check.parse_swift_enum_raw_values(picker, "ReasoningEffortLevel"))

    def test_resolve_parity_doc_prefers_apps_docs_and_falls_back_to_legacy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with self.assertRaises(FileNotFoundError):
                check.resolve_parity_doc(root)

            legacy = root / check.LEGACY_PARITY_DOC
            legacy.parent.mkdir(parents=True, exist_ok=True)
            legacy.write_text(PARITY, encoding="utf-8")
            path, rel = check.resolve_parity_doc(root)
            self.assertEqual(path, legacy)
            self.assertEqual(rel, check.LEGACY_PARITY_DOC)

            current = root / check.PARITY_DOC
            current.parent.mkdir(parents=True, exist_ok=True)
            current.write_text(PARITY, encoding="utf-8")
            path, rel = check.resolve_parity_doc(root)
            self.assertEqual(path, current)
            self.assertEqual(rel, check.PARITY_DOC)

    def test_parity_workflow_checks_out_current_and_legacy_parity_doc(self):
        workflow = (Path(ROOT) / ".github/workflows/hermes-parity.yml").read_text(encoding="utf-8")
        self.assertIn(check.PARITY_DOC, workflow)
        self.assertIn(check.LEGACY_PARITY_DOC, workflow)


if __name__ == "__main__":
    unittest.main()
