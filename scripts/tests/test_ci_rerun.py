"""Coverage for ci-rerun.yml's decision to rerun a red CI run.

The workflow reruns a run only when its sole losses are jobs GitHub never gave
a runner (macOS capacity) and the run still matters. This runs the step's
`run:` body against a stub `gh` and fixtures, so a change that started retrying
jobs that ran and failed, or runs a newer one replaced, fails this suite.
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest

from _util import SCRIPTS_DIR, workflow_step_script

WORKFLOWS = os.path.join(os.path.dirname(SCRIPTS_DIR), ".github", "workflows")
RERUN = os.path.join(WORKFLOWS, "ci-rerun.yml")
CI = os.path.join(WORKFLOWS, "ci.yml")
RERUN_STEP = "Rerun the jobs that never got a runner"
RUN_ID = 51104166143
REPO = "kaishi00/hermes-conduit"

# Answers from $STUB_DIR, through the caller's --jq; the POST is recorded.
STUB_GH = """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$STUB_DIR/log"
case "$*" in
  *rerun-failed-jobs*) exit 0 ;;
  *"/attempts/$ATTEMPT/jobs"*) file=jobs ;;
  *"/actions/workflows/"*) file=runs ;;
  *"/pulls "*) file=pulls ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
while [ $# -gt 0 ]; do [ "$1" = --jq ] && filter=$2; shift; done
jq "$filter" "$STUB_DIR/$file"
"""


def ran(name, conclusion):
    return {"name": name, "conclusion": conclusion, "runner_id": 1000195821,
            "steps": [{"name": "Set up job"}]}


def unacquired(name):
    return {"name": name, "conclusion": "cancelled", "runner_id": 0, "steps": []}


def run(run_id, repo=REPO):
    return {"id": run_id, "head_repository": {"full_name": repo}}


LOST_SMOKE = [ran("Plan", "success"), ran("Validate & self-test", "success"),
              unacquired("Smoke"), ran("CI Gate", "failure")]


class CIRerunTests(unittest.TestCase):
    def setUp(self):
        if shutil.which("jq") is None:
            if os.environ.get("CI"):
                self.fail("jq is missing on CI, so the rerun decision went untested")
            self.skipTest("jq not installed")

    def _reruns(self, jobs, runs=(), pulls=1, event="push", head_repo=REPO, branch="main"):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        gh = os.path.join(tmp, "gh")
        with open(gh, "w") as fh:
            fh.write(STUB_GH)
        os.chmod(gh, 0o755)
        for name, value in (("jobs", {"jobs": jobs}),
                            ("runs", {"workflow_runs": [run(RUN_ID, head_repo), *runs]}),
                            ("pulls", [{}] * pulls)):
            with open(os.path.join(tmp, name), "w") as fh:
                json.dump(value, fh)
        env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], STUB_DIR=tmp,
                   REPO=REPO, RUN_ID=str(RUN_ID), ATTEMPT="1", WORKFLOW_ID="7",
                   EVENT=event, BRANCH=branch, HEAD_REPO=head_repo, GH_TOKEN="stub")
        result = subprocess.run(["bash", "-c", workflow_step_script(RERUN, RERUN_STEP)],
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with open(os.path.join(tmp, "log")) as fh:
            self.log = fh.read()
        return "/actions/runs/{0}/rerun-failed-jobs".format(RUN_ID) in self.log

    def test_reruns_a_lost_smoke_that_failed_the_gate(self):
        # App main 2026-12-22, run 51104166143.
        self.assertTrue(self._reruns(LOST_SMOKE))

    def test_reruns_a_lost_desktop_package(self):
        # Desktop main 2026-12-22, run 51104542698: no gate job there.
        self.assertTrue(self._reruns([
            ran("Typecheck, tests, build", "success"), ran("Package (windows-latest)", "success"),
            unacquired("Package (macos-latest)")]))

    def test_leaves_a_run_with_a_job_that_ran_and_lost(self):
        for conclusion in ("failure", "timed_out", "cancelled"):
            with self.subTest(conclusion=conclusion):
                self.assertFalse(self._reruns([ran("Validate & self-test", conclusion), *LOST_SMOKE[2:]]))

    def test_leaves_a_run_with_no_lost_job(self):
        self.assertFalse(self._reruns([ran("Smoke", "failure"), ran("CI Gate", "failure")]))

    def test_leaves_a_run_a_newer_one_replaced(self):
        self.assertFalse(self._reruns(LOST_SMOKE, runs=[run(RUN_ID + 1)]))
        self.assertTrue(self._reruns(LOST_SMOKE, runs=[run(RUN_ID - 1)]))

    def test_another_repos_branch_of_the_same_name_is_not_a_newer_run(self):
        self.assertTrue(self._reruns(LOST_SMOKE, runs=[run(RUN_ID + 1, "someone/hermes-conduit")]))

    def test_leaves_a_closed_prs_run(self):
        self.assertFalse(self._reruns(LOST_SMOKE, pulls=0, event="pull_request", branch="fix/x"))

    def test_finds_a_forks_open_pr_by_its_owner_and_branch(self):
        self.assertTrue(self._reruns(LOST_SMOKE, event="pull_request",
                                     head_repo="someone/hermes-conduit", branch="fix/x"))
        self.assertIn("head=someone:fix/x", self.log)

    def test_a_branch_name_is_never_part_of_the_script(self):
        script = workflow_step_script(RERUN, RERUN_STEP)
        self.assertNotIn("${{", script)

    def test_only_a_failed_ci_run_before_its_twelfth_attempt(self):
        with open(RERUN, encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn("workflows: [CI]", text)
        self.assertIn("if: github.event.workflow_run.conclusion == 'failure' && "
                      "github.event.workflow_run.run_attempt < 12", text)

    def test_follows_the_ci_workflow_and_its_gate(self):
        with open(CI, encoding="utf-8") as fh:
            ci = fh.read()
        self.assertTrue(ci.startswith("name: CI\n"))
        self.assertIn("    name: CI Gate\n", ci)


if __name__ == "__main__":
    unittest.main()
