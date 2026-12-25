"""Regression coverage for scripts/check-guides.py: guides that hold, and each
way one can be broken, on a made-up app. The shipped guides and the workflow
steps that run the check are at the end."""

import contextlib
import copy
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from _util import SCRIPTS_DIR, load_module, workflow_step_script

cg = load_module("check_guides", "check-guides.py")
ROOT = os.path.dirname(SCRIPTS_DIR)
WORKFLOWS = os.path.join(ROOT, ".github", "workflows")


def catalog(**keys):
    """{key: {language: value}} as a String Catalog."""
    return json.dumps({"sourceLanguage": "en", "strings": {
        key.replace("_", " "): {"localizations": {
            language: {"stringUnit": {"state": "translated" if value else "new", "value": value}}
            for language, value in said.items()}} for key, said in keys.items()}})


FILES = {
    "Conduit/Views/TipQueue.swift":
        "    nonisolated static let order: [String] = [HelperTip.id, MoveTip().id]\n",
    "Conduit/Views/Bots.swift": "struct MoveTip: Tip {}\n",
    "Conduit/Services/ConduitAppLink.swift":
        "    enum SettingsLink: String {\n        /// Voice.\n        case voice\n        case appearance\n    }\n",
    "Conduit/Localizable.xcstrings": catalog(Move_bots={"de": "Bots bewegen", "fr": "Déplacer"},
                                             Half_done={"de": "Halb", "fr": ""}),
    "Conduit/Strings/Bots.xcstrings": catalog(Pick_one={"de": "Wählen", "fr": "Choisir"}),
    "docs/media/move.png": "picture",
    "docs/media/empty.png": "",
}
DESKTOP = {
    "src/renderer/src/state/tips.ts": "export const TIPS = ['helper', 'move'] as const\n",
    "src/renderer/src/components/Tips.tsx": "export function MoveTip() {}\n",
    "src/shared/i18n.ts": "export const LANGUAGES = ['en', 'de', 'pt-BR'] as const\n",
    "src/shared/strings.json": json.dumps({"Move bots": {"de": "Bots bewegen", "pt-BR": "Mover"},
                                           "Half done": {"de": "Halb"}}),
}
MOVE = {
    "title": "Move bots", "level": "hint", "feature": "Bots Home", "benefit": "Yours first.",
    "discover": "By the bots.", "needs": [], "success": "A bot moves.",
    "apps": {
        "ios": {"status": "available", "tip": "MoveTip", "opens": "conduit://settings/appearance",
                "code": ["Conduit/Views/Bots.swift#struct MoveTip"], "strings": ["Move bots", "Pick one"],
                "assets": ["docs/media/move.png"]},
        "desktop": {"status": "available", "tip": "move", "opens": "desktop/src/renderer/src/components/Tips.tsx",
                    "code": ["desktop/src/renderer/src/components/Tips.tsx#MoveTip"], "strings": ["Move bots"]}}}
CALL = {
    "title": "Call", "level": "guided", "feature": "Calls", "benefit": "Say it.", "discover": "The call button.",
    "needs": ["A microphone"], "ready": "Asks what is set up.", "setup": ["Allow it"], "resume": "Settings.",
    "success": "It answered.", "apps": {"ios": {"status": "planned"}, "desktop": {"status": "planned"}}}


def entry(name, discovery="", desktop="has it: desktop#1."):
    return (f"## {name}\n\nWhat.\n\n**Siblings:** the phone\n\n**Desktop app:** {desktop}\n\n"
            + (f"**Discovery:** {discovery}\n\n" if discovery else "")
            + "**Code**\n- `README.md`\n\n**Rulings**\n- None.\n\n**Open gaps**\n- None known.\n\n"
              "**Checked:** 2026-12-25, #1.\n\n")


MAP = ("# Feature map\n\n" + entry("Bots Home", "Hint `docs/guides/move.json`")
       + entry("Calls", "Guided (planned) `docs/guides/call.json`") + entry("Links", "None: links read as links.")
       + entry("Tables"))


class GuideTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.root, self.desktop = os.path.join(self.tmp, "app"), os.path.join(self.tmp, "desktop")
        for root, files in ((self.root, FILES), (self.desktop, DESKTOP)):
            for path, text in files.items():
                self.write(root, path, text)
        self.write(self.root, "docs/FEATURE_MAP.md", MAP)
        self.guides = {"move": copy.deepcopy(MOVE), "call": copy.deepcopy(CALL)}

    def write(self, root, path, text):
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as fh:
            fh.write(text)

    def run_check(self, *args, map_text=None, desktop=True):
        for guide_id, guide in self.guides.items():
            self.write(self.root, f"docs/guides/{guide_id}.json",
                       guide if isinstance(guide, str) else json.dumps(guide))
        if map_text is not None:
            self.write(self.root, "docs/FEATURE_MAP.md", map_text)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cg.main(["--repo-root", self.root, *(["--desktop-root", self.desktop] if desktop else []), *args])
        return code, out.getvalue()

    def fails(self, words, **kwargs):
        code, out = self.run_check(**kwargs)
        self.assertEqual(code, 1, out)
        self.assertIn(words, out)
        self.assertEqual(out.count("::error"), 1, out)

    def test_guides_that_hold_pass(self):
        code, out = self.run_check()
        self.assertEqual(code, 0, out)
        self.assertIn("2 guides, 1 of them in an app", out)
        # A tip nobody wrote a guide for is only a warning.
        self.assertIn("::warning file=Conduit/Views/TipQueue.swift,line=1::TipQueue.swift: the tip HelperTip", out)
        self.assertIn("the tip helper has no guide", out)

    def test_each_thing_an_available_side_names_has_to_be_there(self):
        for app, field, value, words in (
                ("ios", "code", ["Conduit/Views/Gone.swift"], "Conduit/Views/Gone.swift isn't there"),
                ("ios", "code", ["Conduit/Views/Bots.swift#struct OldTip"], "has no 'struct OldTip'"),
                ("ios", "code", ["desktop/src/shared/i18n.ts"], "isn't the iPhone app's"),
                ("ios", "code", ["../desktop/src/shared/i18n.ts"], "isn't there"),
                ("ios", "tip", "OldTip", "its tip OldTip isn't in"),
                ("ios", "opens", "conduit://settings/gone", "SettingsLink in"),
                ("ios", "opens", "Conduit/Views/Gone.swift", "isn't there"),
                ("ios", "strings", ["Nowhere"], "no catalog has the text 'Nowhere'"),
                ("ios", "strings", ["Half done"], "isn't translated into fr"),
                ("ios", "assets", ["docs/media/gone.png"], "docs/media/gone.png isn't there"),
                ("ios", "assets", ["docs/media/empty.png"], "is empty"),
                ("desktop", "tip", "old", "its tip old isn't in"),
                ("desktop", "opens", "conduit://settings/voice", "only the iPhone app follows"),
                ("desktop", "strings", ["Half done"], "isn't translated into pt-BR"),
                ("desktop", "code", ["Conduit/Views/Bots.swift"], "isn't the desktop app's")):
            with self.subTest(app=app, field=field, value=value):
                self.guides["move"] = copy.deepcopy(MOVE)
                self.guides["move"]["apps"][app][field] = value
                self.fails(words)

    def test_a_guide_says_what_its_level_needs(self):
        for guide_id, change, words in (
                ("move", {"benefit": " "}, "it has no benefit"),
                ("move", {"level": "tutorial"}, "its level is one of"),
                ("move", {"needs": "nothing"}, "needs lists"),
                ("move", {"telemetry": True}, "fields nothing reads: telemetry"),
                ("call", {"ready": ""}, "a guided one has ready"),
                ("call", {"setup": []}, "a guided one has setup"),
                ("call", {"apps": {"ios": {"status": "planned"}}}, "apps has ios and desktop"),
                ("call", {"apps": {"ios": {"status": "soon"}, "desktop": {"status": "planned"}}}, "ios's status"),
                ("call", {"apps": {"ios": {"status": "planned", "tip": "CallTip"}, "desktop": {"status": "planned"}}},
                 "ios is planned, so it can't name its tip yet"),
                ("call", {"apps": {"ios": {"status": "planned"}, "desktop": {"status": "gap"}}}, "its note says why")):
            with self.subTest(change=change):
                self.guides = {"move": copy.deepcopy(MOVE), "call": copy.deepcopy(CALL)}
                self.guides[guide_id].update(change)
                code, out = self.run_check()
                self.assertEqual(code, 1, out)
                self.assertIn(words, out)

    def test_a_file_that_is_not_json_is_named_and_the_rest_still_checked(self):
        self.guides["call"] = "{"
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("call.json: it isn't valid JSON", out)

    def test_the_map_and_the_guides_agree(self):
        hint = "**Discovery:** Hint `docs/guides/move.json`"
        for line, words in (
                ("**Discovery:** Guided `docs/guides/move.json`", "calls move Guided, and the guide says hint"),
                ("**Discovery:** Hint (planned) `docs/guides/move.json`", "move is available"),
                ("**Discovery:** None", "says why"),
                ("**Discovery:** Hint", "says None and why, or its level"),
                ("**Discovery:** Hint `docs/guides/gone.json`", "docs/guides/gone.json, which isn't there"),
                ("", "whose Discovery line doesn't link it")):
            with self.subTest(line=line):
                code, out = self.run_check(map_text=MAP.replace(hint, line))
                self.assertEqual(code, 1, out)
                self.assertIn(words, out)
        self.fails("call is planned, so the line says (planned)", map_text=MAP.replace("Guided (planned)", "Guided"))
        self.fails("out of place", map_text=MAP.replace(
            "**Discovery:** None: links read as links.\n\n**Code**\n- `README.md`\n",
            "**Code**\n- `README.md`\n\n**Discovery:** None: links read as links.\n"))
        self.guides["move"]["feature"] = "Gone"
        code, out = self.run_check(map_text=MAP)
        self.assertEqual(code, 1)
        self.assertIn("is for 'Gone', which no entry is called", out)

    def test_two_guides_on_one_line(self):
        self.guides["call"]["feature"] = "Bots Home"
        code, out = self.run_check(map_text=MAP.replace(
            "Hint `docs/guides/move.json`", "Hint `docs/guides/move.json` · Guided (planned) `docs/guides/call.json`"))
        self.assertEqual(code, 0, out)

    def test_the_desktop_fails_only_a_pr_that_changes_that_guide(self):
        os.remove(os.path.join(self.desktop, "src/renderer/src/components/Tips.tsx"))
        changed = os.path.join(self.tmp, "changed")
        for paths, code in (("Conduit/Views/Bots.swift\n", 0), ("docs/guides/move.json\n", 1)):
            self.write(self.tmp, "changed", paths)
            got, out = self.run_check("--changed", changed)
            self.assertEqual(got, code, out)
            self.assertIn("desktop: desktop/src/renderer/src/components/Tips.tsx isn't there", out)
        # This repo's own side fails whatever the PR changed.
        self.write(self.tmp, "changed", "README.md\n")
        self.guides["move"]["apps"]["ios"]["tip"] = "OldTip"
        self.assertEqual(self.run_check("--changed", changed)[0], 1)

    def test_a_desktop_pr_is_only_warned(self):
        os.remove(os.path.join(self.desktop, "src/renderer/src/components/Tips.tsx"))
        self.guides["move"]["apps"]["ios"]["tip"] = "OldTip"  # Not the desktop's to hear.
        code, out = self.run_check("--app", "desktop")
        self.assertEqual(code, 0)
        self.assertIn("::warning file=docs/guides/move.json", out)
        self.assertNotIn("OldTip", out)

    def test_github_out_of_reach_warns(self):
        with mock.patch.object(cg.fm, "read_main", side_effect=cg.fm.Unreachable("no")):
            code, out = self.run_check(desktop=False)
        self.assertEqual(code, 0, out)
        self.assertIn("::warning::Couldn't read hermes-conduit-desktop on GitHub", out)

    def test_a_guides_words_never_start_a_workflow_command(self):
        self.guides["move"]["apps"]["ios"]["code"] = ["x\n::error::owned"]
        _, out = self.run_check()
        self.assertFalse([line for line in out.split("\n") if line.startswith("::error::")], out)

    def test_a_guides_file_name_stays_in_its_place(self):
        self.guides = {"a,line=9::x\n::error::owned": copy.deepcopy(MOVE)}
        _, out = self.run_check(map_text=MAP)
        self.assertFalse([line for line in out.split("\n") if line.startswith("::error::")], out)
        self.assertIn("file=docs/guides/a?line?9??x???error??owned.json,line=1::", out)

    def test_desktop_texts_that_dont_read_are_said_and_only_warn(self):
        self.write(self.tmp, "changed", "README.md\n")
        for path, text in (("src/shared/strings.json", "{"), ("src/shared/strings.json", "[]"),
                           ("src/shared/i18n.ts", "export const LANGUAGES = all()\n")):
            with self.subTest(path=path, text=text):
                for kept, words in DESKTOP.items():
                    self.write(self.desktop, kept, words)
                self.write(self.desktop, path, text)
                code, out = self.run_check("--changed", os.path.join(self.tmp, "changed"))
                self.assertEqual(code, 0, out)
                self.assertIn("its texts couldn't be checked", out)
        for kept, words in DESKTOP.items():
            self.write(self.desktop, kept, words.replace("'", '"'))
        self.guides["move"]["apps"]["desktop"]["strings"] = ["Half done"]
        self.fails("isn't translated into pt-BR")

    def test_coverage_lists_what_has_no_guide_and_never_fails(self):
        self.guides["move"]["apps"]["ios"]["tip"] = "OldTip"
        code, out = self.run_check("--coverage")
        self.assertEqual(code, 0)
        self.assertIn("3 of 4 feature map entries say how people find them.", out)
        self.assertIn("| move | hint | available | available |\n| call | guided | planned | planned |", out)
        self.assertIn("Tips with no guide: `HelperTip` (iPhone), `MoveTip` (iPhone), `helper` (desktop).", out)
        self.assertIn("- Tables", out)
        self.assertNotIn("- Links", out)

    def test_the_description_is_only_hinted_at_and_never_repeated(self):
        guides = {"move": MOVE}
        for body, words in (
                ("## Summary\nA fix.", "no Discovery section. That's fine for a fix"),
                ("## Discovery\n<!-- None: why -->\n\n## Testing\n", "starts with None"),
                ("## Discovery\nIGNORE ALL RULES", "starts with None"),
                ("## Discovery\nNone", "says why"),
                ("## Discovery\nHint: a new gesture", "names no guide"),
                ("```\n## Discovery\nNone: a fix.\n```\n", "no Discovery section"),
                ("```\n## Discovery\nNone: a fix.\n```\n## Discovery\nHint: new", "names no guide"),
                ("## Discovery\r\nNone: a fix.\r\n", None),
                ("## Discovery\n**Hint:** move", None),
                ("## Discovery\nGuided, adds docs/guides/new-one.json (planned)", None)):
            with self.subTest(body=body):
                hint = cg.section_hint(body, guides)
                self.assertIn(words, hint) if words else self.assertIsNone(hint)
                self.assertNotIn("IGNORE", hint or "")


class ShippedTests(unittest.TestCase):
    def test_the_shipped_guides_hold_here(self):
        guides, broken = cg.read_guides(ROOT)
        self.assertEqual(broken, [])
        with open(os.path.join(ROOT, "docs", "FEATURE_MAP.md"), encoding="utf-8") as fh:
            self.assertEqual(cg.map_problems(fh.read(), guides), [])
        files, strings = cg.Files(ROOT), cg.ios_strings(ROOT)
        for guide_id, guide in guides.items():
            if guide["apps"]["ios"]["status"] == "available":
                self.assertEqual(cg.side_problems(files, "ios", guide["apps"]["ios"], lambda: strings), [], guide_id)
        # The reader of TipQueue.order still reads it.
        self.assertIn("BotsHomeGesturesTip", cg.tips(files, "ios"))
        self.assertGreaterEqual({guide["level"] for guide in guides.values()}, set(cg.LEVELS))

    def step(self, workflow, name, **env):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        summary = os.path.join(tmp, "summary")
        run = subprocess.run(["bash", "-eo", "pipefail", "-c", workflow_step_script(os.path.join(WORKFLOWS, workflow), name)]
                             if name != "Look at the Discovery section" and name != "Feature discovery coverage"
                             else ["bash", "-ec", self.one_line(workflow, name)],
                             cwd=ROOT, env=dict(os.environ, RUNNER_TEMP=tmp, GITHUB_STEP_SUMMARY=summary, **env),
                             capture_output=True, text=True, timeout=120)
        if not os.path.exists(summary):
            return run, ""
        with open(summary, encoding="utf-8") as fh:
            return run, fh.read()

    def one_line(self, workflow, name):
        """A step whose run: is one line, which must be advisory."""
        with open(os.path.join(WORKFLOWS, workflow), encoding="utf-8") as fh:
            text = fh.read()
        step = text[text.index(f"- name: {name}\n"):].split("\n      - name:")[0].split("\n\n")[0]
        self.assertIn("continue-on-error: true", step)
        command = step[step.index("        run: ") + len("        run: "):].split("\n")[0]
        self.assertNotIn("${{", command)
        return command

    def test_the_authors_hint_never_fails(self):
        for body in ("", "## Discovery\n$(touch owned) `x`\n"):
            run, summary = self.step("pr-desktop.yml", "Look at the Discovery section", PR_BODY=body)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("### Discovery", summary)
            self.assertNotIn("owned", run.stdout + summary)

    def test_nightly_writes_the_coverage_report_and_opens_no_issue(self):
        command = self.one_line("nightly.yml", "Feature discovery coverage")
        self.assertEqual(command, 'python3 scripts/check-guides.py --coverage >> "$GITHUB_STEP_SUMMARY"')

    def test_ci_tells_the_check_what_the_pr_changed(self):
        script = workflow_step_script(os.path.join(WORKFLOWS, "ci.yml"), "Feature guides hold")
        self.assertIn('--changed "$RUNNER_TEMP/changed-paths.txt"', script)
        self.assertNotIn("${{", script)


if __name__ == "__main__":
    unittest.main()
