"""Regression coverage for scripts/check-feature-map.py."""

import contextlib
import io
import os
import tempfile
import time
import unittest
from unittest import mock

from _util import SCRIPTS_DIR, load_module

check = load_module("check_feature_map", "check-feature-map.py")
ROOT = os.path.dirname(SCRIPTS_DIR)

ENTRY = """## Hermes is waiting on you

An approval Hermes can't go on without.

**Siblings:** chat card · Classic voice

**Desktop app:** has it, `desktop/src/renderer/src/components/NeedsYou.tsx`.

**Code**
- Chat card: `Conduit/Views/ChatView.swift` (ApprovalCard)
- Notifier: `notifier/clarify_loop.py`

**Rulings**
- A spoken answer counts only when one item waits (2026-10-20, #991).

**Open gaps**
- None known.

**Checked:** 2026-10-23, #1
"""


class CheckFeatureMapTests(unittest.TestCase):
    def run_check(self, text, files=("Conduit/Views/ChatView.swift",), notifier_files=("clarify_loop.py",),
                  desktop_files=("src/renderer/src/components/NeedsYou.tsx",), extra=()):
        """main()'s exit code and output for a map in a repo holding `files`."""
        with tempfile.TemporaryDirectory() as repo, tempfile.TemporaryDirectory() as notifier, \
                tempfile.TemporaryDirectory() as desktop:
            for root, names in ((repo, files), (notifier, notifier_files), (desktop, desktop_files)):
                for name in names:
                    path = os.path.join(root, name)
                    os.makedirs(os.path.dirname(path), exist_ok=True)
                    open(path, "w").close()
            os.makedirs(os.path.join(repo, "docs"), exist_ok=True)
            with open(os.path.join(repo, check.MAP), "w", encoding="utf-8") as fh:
                fh.write(text)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = check.main(["--repo-root", repo, "--notifier-root", notifier,
                                   "--desktop-root", desktop, *extra])
            return code, out.getvalue()

    def test_the_shipped_map_passes(self):
        with open(os.path.join(ROOT, check.MAP), encoding="utf-8") as fh:
            text = fh.read()
        notifier = [path[len(check.NOTIFIER_PREFIX):] for _, path in check.paths(text)
                    if path.startswith(check.NOTIFIER_PREFIX)]
        desktop = [path[len(check.DESKTOP_PREFIX):] for _, path in check.paths(text)
                   if path.startswith(check.DESKTOP_PREFIX)]
        local = [path for _, path in check.paths(text)
                 if not path.startswith(tuple(check.SIBLING_REPOS)) and not path.endswith("/")]
        self.assertEqual(check.shape_problems(text), [])
        self.assertEqual(self.run_check(text, files=local, notifier_files=notifier,
                                        desktop_files=desktop)[0], 0)
        for path in local:
            self.assertTrue(os.path.isfile(os.path.join(ROOT, path)), path)

    def test_a_complete_entry_passes(self):
        code, out = self.run_check(ENTRY)
        self.assertEqual(code, 0, out)
        self.assertIn("1 entries, 3 paths, all there", out)

    def test_a_missing_file_fails_on_its_line(self):
        code, out = self.run_check(ENTRY, files=())
        self.assertEqual(code, 1)
        self.assertIn("line=10::Conduit/Views/ChatView.swift isn't in this repo", out)

    def test_a_missing_notifier_file_fails(self):
        code, out = self.run_check(ENTRY, notifier_files=())
        self.assertEqual(code, 1)
        self.assertIn("notifier/clarify_loop.py isn't on hermes-conduit-notifier main", out)

    def test_a_notifier_directory_fails(self):
        code, out = self.run_check(ENTRY.replace("`notifier/clarify_loop.py`", "`notifier/skills/`"))
        self.assertEqual(code, 1)
        self.assertIn("name a file in hermes-conduit-notifier", out)

    def test_a_missing_part_fails(self):
        code, out = self.run_check(ENTRY.replace("**Open gaps**\n- None known.\n", ""))
        self.assertEqual(code, 1)
        self.assertIn("has no Open gaps", out)

    def test_parts_out_of_order_fail(self):
        moved = ENTRY.replace("**Rulings**", "**Held**").replace("**Open gaps**", "**Rulings**").replace("**Held**", "**Open gaps**")
        code, out = self.run_check(moved)
        self.assertEqual(code, 1)
        self.assertIn("out of order", out)

    def test_siblings_are_listed_on_their_line(self):
        code, out = self.run_check(ENTRY.replace("**Siblings:** chat card · Classic voice", "**Siblings:**"))
        self.assertEqual(code, 1)
        self.assertIn("line=5::'Hermes is waiting on you' names no siblings", out)

    def test_a_checked_line_needs_a_date(self):
        code, out = self.run_check(ENTRY.replace("2026-10-23, #1", "#1"))
        self.assertEqual(code, 1)
        self.assertIn("the Checked line needs the date", out)

    def test_a_checked_line_needs_a_pr_or_commit(self):
        code, out = self.run_check(ENTRY.replace("2026-10-23, #1", "2026-10-23"))
        self.assertEqual(code, 1)
        self.assertIn("and the PR or commit", out)
        code, out = self.run_check(ENTRY.replace("2026-10-23, #1", "2026-10-23, all defaced"))
        self.assertEqual(code, 1)
        code, out = self.run_check(ENTRY.replace("2026-10-23, #1", "2026-10-23, seeded from main at 64d53c3."))
        self.assertEqual(code, 0, out)

    def test_an_entry_a_pr_edits_names_it_on_its_checked_line(self):
        edited = ENTRY.replace("only when one item waits", "only when one approval waits")
        self.assertEqual(check.unchecked_edits(ENTRY, ENTRY, 1201), [])
        problems = check.unchecked_edits(ENTRY, edited, 1201)
        self.assertEqual(len(problems), 1)
        self.assertEqual(problems[0][0], ENTRY.splitlines().index("**Checked:** 2026-10-23, #1") + 1)
        self.assertIn("#1201", problems[0][1])
        self.assertEqual(check.unchecked_edits(ENTRY, edited.replace("#1\n", "#1201\n"), 1201), [])
        # #12011 isn't #1201.
        self.assertEqual(len(check.unchecked_edits(ENTRY, edited.replace("#1\n", "#12011\n"), 1201)), 1)

    def test_a_new_entry_names_the_pr_that_adds_it(self):
        added = ENTRY + "\n" + ENTRY.replace("Hermes is waiting on you", "Plan card")
        problems = check.unchecked_edits(ENTRY, added, 1201)
        self.assertEqual([p[1].split("'")[1] for p in problems], ["Plan card"])

    def test_an_entry_main_changed_comes_in_with_a_merge_of_main(self):
        """A PR into pulse that merges main brings main's edits with their own
        Checked lines: given main's maps where the PR and its base meet main,
        an entry main changed between the two that matches main's copy isn't
        the PR's edit."""
        on_main = ENTRY.replace("only when one item waits", "only when one approval waits").replace("#1\n", "#1188\n")
        self.assertEqual(len(check.unchecked_edits(ENTRY, on_main, 1201)), 1)
        self.assertEqual(check.unchecked_edits(ENTRY, on_main, 1201, on_main, ENTRY), [])
        added = ENTRY + "\n" + ENTRY.replace("Hermes is waiting on you", "Plan card")
        self.assertEqual(check.unchecked_edits(ENTRY, added, 1201, added, ENTRY), [])
        # The base's own copy still counts as unchanged.
        self.assertEqual(check.unchecked_edits(ENTRY, ENTRY, 1201, on_main, ENTRY), [])
        # Changed again on the way in, it's this PR's edit.
        edited = on_main.replace("approval waits", "approval is waiting")
        self.assertEqual(len(check.unchecked_edits(ENTRY, edited, 1201, on_main, ENTRY)), 1)
        # Put back to main's copy where main didn't change it, it's this PR's
        # edit too, and so is main's older copy of one main did change.
        on_pulse = ENTRY.replace("one item waits", "one item waits on pulse").replace("#1\n", "#1240\n")
        self.assertEqual(len(check.unchecked_edits(on_pulse, ENTRY, 1201, ENTRY, ENTRY)), 1)
        self.assertEqual(len(check.unchecked_edits(on_pulse, ENTRY, 1201, on_main, ENTRY)), 1)

    def test_main_checks_the_pr_only_when_given_its_base(self):
        edited = ENTRY.replace("only when one item waits", "only when one approval waits")
        with tempfile.TemporaryDirectory() as scratch:
            base = os.path.join(scratch, "base.md")
            with open(base, "w", encoding="utf-8") as fh:
                fh.write(ENTRY)
            code, out = self.run_check(edited, extra=["--pr", "1201", "--base-map", base])
            self.assertEqual(code, 1)
            self.assertIn("changes in this PR", out)
            code, out = self.run_check(edited.replace("#1\n", "#1201\n"), extra=["--pr", "1201", "--base-map", base])
            self.assertEqual(code, 0, out)
        self.assertEqual(self.run_check(edited)[0], 0)
        code, out = self.run_check(edited, extra=["--pr", "1201", "--base-map", "/nonexistent/base.md"])
        self.assertEqual(code, 1)
        self.assertIn("Couldn't read the base's map", out)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            check.main(["--repo-root", ROOT, "--pr", "1201"])

    def test_main_reads_mains_maps_for_a_pr_that_merges_main(self):
        on_main = ENTRY.replace("only when one item waits", "only when one approval waits").replace("#1\n", "#1188\n")
        with tempfile.TemporaryDirectory() as scratch:
            base, main_map = os.path.join(scratch, "base.md"), os.path.join(scratch, "main.md")
            for path, text in ((base, ENTRY), (main_map, on_main)):
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(text)
            pr = ["--pr", "1201", "--base-map", base]
            self.assertEqual(self.run_check(on_main, extra=pr)[0], 1)
            code, out = self.run_check(on_main, extra=pr + ["--main-map", main_map, "--main-base-map", base])
            self.assertEqual(code, 0, out)
            code, out = self.run_check(on_main, extra=pr + ["--main-map", main_map, "--main-base-map", "/nonexistent/main.md"])
            self.assertEqual(code, 1)
            self.assertIn("Couldn't read main's map /nonexistent/main.md", out)
        for extra in (["--main-map", "main.md", "--main-base-map", "base.md"],
                      ["--pr", "1201", "--base-map", "base.md", "--main-map", "main.md"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                check.main(["--repo-root", ROOT, *extra])

    def test_code_names_at_least_one_path(self):
        code, out = self.run_check(ENTRY.replace("- Chat card: `Conduit/Views/ChatView.swift` (ApprovalCard)\n- Notifier: `notifier/clarify_loop.py`\n", "- Chat card: ApprovalCard\n"))
        self.assertEqual(code, 1)
        self.assertIn("names no path under Code", out)

    def test_two_entries_with_one_name_fail(self):
        code, out = self.run_check(ENTRY + "\n" + ENTRY)
        self.assertEqual(code, 1)
        self.assertIn("Two entries are called 'Hermes is waiting on you'", out)

    def test_no_entries_fail(self):
        code, out = self.run_check("# Feature map\n")
        self.assertEqual(code, 1)
        self.assertIn("No entries", out)

    def test_a_missing_map_fails_with_an_annotation(self):
        with tempfile.TemporaryDirectory() as repo:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = check.main(["--repo-root", repo, "--notifier-root", repo])
        self.assertEqual(code, 1)
        self.assertIn("::error::Couldn't read docs/FEATURE_MAP.md in", out.getvalue())

    def test_what_counts_as_a_path(self):
        for span in ("Conduit/Voice/VoiceTypes.swift", "docs/", "notifier/events.py", "README.md", "project.yml",
                     ".github/workflows/ci.yml", ".coderabbit.yaml", "notifier/.github/pull_request_template.md"):
            self.assertTrue(check.is_path(span), span)
        for span in ("session.steer", "answer_approval", "/voice-tools", ".interrupted", ".json",
                     "conduit://session/1", "POST /voice/sessions", "Approve:"):
            self.assertFalse(check.is_path(span), span)

    def test_fenced_blocks_are_skipped(self):
        self.assertEqual(check.paths("```\n`Missing/File.swift`\n```\n`docs/`\n"), [(4, "docs/")])
        example = "```\n## Not an entry\n**Code**\n**Checked:** someday\n```\n"
        self.assertEqual(check.shape_problems(ENTRY.replace("**Rulings**", example + "**Rulings**")), [])

    def test_github_out_of_reach_warns_and_passes(self):
        with tempfile.TemporaryDirectory() as repo:
            path = os.path.join(repo, "Conduit", "Views", "ChatView.swift")
            os.makedirs(os.path.dirname(path))
            open(path, "w").close()
            os.makedirs(os.path.join(repo, "docs"))
            with open(os.path.join(repo, check.MAP), "w", encoding="utf-8") as fh:
                fh.write(ENTRY)
            out = io.StringIO()
            with mock.patch.object(check, "on_main", side_effect=check.Unreachable("offline")), \
                    contextlib.redirect_stdout(out):
                code = check.main(["--repo-root", repo])
        self.assertEqual(code, 0)
        self.assertIn("::warning::Couldn't check hermes-conduit-notifier", out.getvalue())
        self.assertIn("::warning::Couldn't check hermes-conduit-desktop", out.getvalue())

    def test_lookups_on_github_name_only_the_missing_files(self):
        paths = [f"src/File{n}.tsx" for n in range(100)]
        gone = {"src/File0.tsx", "src/File57.tsx", "src/File99.tsx"}
        with mock.patch.object(check, "on_main", side_effect=lambda repo, path: path not in gone):
            self.assertEqual(check.missing_on_main("hermes-conduit-desktop", paths), gone)

    def test_a_lookup_github_cant_answer_stops_the_rest(self):
        asked = []

        def on_main(repo, path):
            asked.append(path)
            if path == "0":
                raise check.Unreachable("offline")
            time.sleep(0.01)
            return True

        with mock.patch.object(check, "on_main", side_effect=on_main):
            with self.assertRaises(check.Unreachable):
                check.missing_on_main("hermes-conduit-desktop", [str(n) for n in range(2000)])
        self.assertLess(len(asked), 1000)

    def test_a_missing_desktop_file_fails(self):
        code, out = self.run_check(ENTRY, desktop_files=())
        self.assertEqual(code, 1)
        self.assertIn("desktop/src/renderer/src/components/NeedsYou.tsx isn't on "
                      "hermes-conduit-desktop main", out)

    def test_the_desktop_app_line_says_where_or_why(self):
        line = "**Desktop app:** has it, `desktop/src/renderer/src/components/NeedsYou.tsx`."
        def problems(desktop):
            return check.shape_problems(ENTRY.replace(line, desktop))
        self.assertEqual(problems("**Desktop app:** has it (desktop#47)."), [])
        self.assertEqual(problems("**Desktop app:** Partly, desktop#47; no Watch card."), [])
        self.assertEqual(problems("**Desktop app:** not applicable: the Watch is phone-only."), [])
        self.assertEqual(problems("**Desktop app:** gap: no approvals by voice yet."), [])
        self.assertEqual(problems("**Desktop app:** unchecked: the chat's card."), [])
        # Continued on the next line.
        self.assertEqual(problems("**Desktop app:** gap: no approvals\nby voice yet."), [])
        for bad in ("**Desktop app:** yes", "**Desktop app:** has it.", "**Desktop app:** partly.",
                    "**Desktop app:** not applicable.", "**Desktop app:** gap", "**Desktop app:** unchecked.", "**Desktop app:**"):
            found = problems(bad)
            self.assertEqual(len(found), 1, bad)
            self.assertIn("Desktop app line", found[0][1], bad)
        self.assertIn("has no Desktop app", problems("")[0][1])

    def test_the_desktop_app_line_is_left_out_of_the_checked_rule(self):
        caught_up = ENTRY.replace("has it, `desktop/src/renderer/src/components/NeedsYou.tsx`.",
                                  "has it (desktop#60).")
        self.assertEqual(check.unchecked_edits(ENTRY, caught_up, 1201), [])
        added = ENTRY.replace("**Desktop app:** has it, `desktop/src/renderer/src/components/NeedsYou.tsx`.\n\n", "")
        self.assertEqual(check.unchecked_edits(added, ENTRY, 1201), [])

    def test_the_discovery_line_after_it_is_left_out_too(self):
        """scripts/check-guides.py checks it. Linking a guide doesn't touch
        the Checked line, and it's no reason for the Desktop app line."""
        found = ENTRY.replace("**Code**", "**Discovery:** Hint `docs/guides/arrange-bots.json`\n\n**Code**")
        self.assertEqual(check.shape_problems(found), [])
        self.assertEqual(check.unchecked_edits(ENTRY, found, 1201), [])
        self.assertEqual(check.unchecked_edits(found, ENTRY, 1201), [])
        self.assertIn(("docs/guides/arrange-bots.json"), [path for _, path in check.paths(found)])
        gap = found.replace("has it, `desktop/src/renderer/src/components/NeedsYou.tsx`.", "gap")
        self.assertEqual(len(check.shape_problems(gap)), 1)


if __name__ == "__main__":
    unittest.main()
