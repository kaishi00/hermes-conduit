"""A fork's PR gets a Mac runner only from a trusted contributor or with the
run-review label (Eric, 2026-12-23).

Runs the plan job's step (ci.yml) that holds the build, and the job that starts
it once the label is added (opencode-review.yml's mac-build, the same in
hermes-conduit-desktop), against a stub `gh`. The gate's side of it is in
test_ci_gate.py.
"""

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest

from _util import SCRIPTS_DIR, workflow_step_script

WORKFLOWS = os.path.join(os.path.dirname(SCRIPTS_DIR), ".github", "workflows")
CI = os.path.join(WORKFLOWS, "ci.yml")
REVIEW = os.path.join(WORKFLOWS, "opencode-review.yml")
HOLD_STEP = "Does the change need the macOS build"
START_STEP = "Run CI again with its Mac build"
RUN = "/actions/runs/123"


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


class ForkMacBuildTests(unittest.TestCase):
    def setUp(self):
        if shutil.which("jq") is None:
            if os.environ.get("CI"):
                self.fail("jq is missing on CI, so the fork rule went untested")
            self.skipTest("jq not installed")
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)

    def _run(self, script, stubs, **env):
        """Run a step's script with `stubs` (name: shell body) first on PATH."""
        for name, body in stubs.items():
            path = os.path.join(self.tmp, name)
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("#!/usr/bin/env bash\n" + body)
            os.chmod(path, 0o755)
        return subprocess.run(
            ["bash", "-c", script], capture_output=True, text=True,
            env=dict(os.environ, PATH=self.tmp + os.pathsep + os.environ["PATH"], STUB=self.tmp,
                     GH_TOKEN="stub", **env))

    def _smoke(self, changed="Conduit/App.swift", trusted="false", labels=(), guest="false", event="pull_request"):
        out, summary = os.path.join(self.tmp, "out"), os.path.join(self.tmp, "summary")
        for path in (out, summary):
            open(path, "w").close()
        with open(os.path.join(self.tmp, "labels"), "w", encoding="utf-8") as fh:
            json.dump({"labels": [{"name": name} for name in labels]}, fh)
        result = self._run(workflow_step_script(CI, HOLD_STEP), {
            "git": 'case "$*" in\n'
                   '  "rev-parse -q --verify HEAD^2") echo "$PR_HEAD" ;;\n'
                   '  *"diff --no-renames --name-only HEAD^1 HEAD") echo "$CHANGED" ;;\n'
                   '  *) exit 1 ;;\nesac\n',
            # No earlier commit of the PR to match; only the labels answer.
            "gh": 'printf "%s\\n" "$*" >> "$STUB/log"\n'
                  '[ "$2" = repos/k/conduit/pulls/42 ] || exit 1\n'
                  'jq -r "$4" "$STUB/labels"\n',
        }, EVENT=event, PR_HEAD="current", PR_NUMBER="42", BASE_REF="main", FRESH="true", PUSH_BEFORE="",
            GUEST=guest, TRUSTED=trusted, CHANGED=changed, GITHUB_REPOSITORY="k/conduit",
            GITHUB_OUTPUT=out, GITHUB_STEP_SUMMARY=summary)
        self.assertEqual(result.returncode, 0, result.stderr)
        return read(out).strip(), read(summary)

    def test_a_forks_pr_is_held_until_it_has_the_label(self):
        for guest in ("false", "true"):
            with self.subTest(guest=guest):
                smoke, why = self._smoke(guest=guest, labels=["bug", "run-review-later"])
                self.assertEqual(smoke, "smoke=held")
                self.assertIn("run-review", why)
                self.assertEqual(self._smoke(guest=guest, labels=["bug", "run-review"])[0], "smoke=true")

    def test_a_trusted_pr_builds_without_the_label(self):
        self.assertEqual(self._smoke(trusted="true")[0], "smoke=true")

    def test_a_forks_docs_pr_needs_no_build_and_is_not_held(self):
        self.assertEqual(self._smoke(changed="docs/CI.md")[0], "smoke=false")

    def test_the_smoke_job_and_its_summary_skip_a_held_pr(self):
        ci = read(CI)
        self.assertIn("    if: needs.plan.outputs.smoke != 'false' && needs.plan.outputs.smoke != 'held'\n"
                      "    runs-on: xcode-27\n", ci)
        self.assertIn("if: steps.needs-build.outputs.smoke != 'false' && "
                      "steps.needs-build.outputs.smoke != 'held'\n", ci)

    def test_trusted_means_no_pr_our_own_branch_or_the_reviewers_list(self):
        listed = r"contains\(fromJSON\('(\[[^]]*\])'\), github\.event\.pull_request\.user\.login\)"
        ci = re.findall(r"TRUSTED: \$\{\{ github\.event_name != 'pull_request' \|\| "
                        r"github\.event\.pull_request\.head\.repo\.full_name == github\.repository \|\| "
                        + listed + r" \}\}\n", read(CI))
        self.assertEqual(len(ci), 1)
        reviewers = re.findall(listed, read(REVIEW))
        self.assertGreaterEqual(len(reviewers), 3)
        self.assertEqual(set(ci + reviewers), {ci[0]}, "every copy of the trusted list must match")

    def _start(self, jobs=(), run=("completed", "failure"), now="open abc", refused=False):
        """What mac-build asked GitHub to do: any of `cancel` and `rerun`."""
        runs = [{"id": 123, "status": run[0], "conclusion": run[1]}] if run else []
        for name, value in (("runs", {"workflow_runs": runs}), ("jobs", {"jobs": list(jobs)}), ("log", None)):
            with open(os.path.join(self.tmp, name), "w", encoding="utf-8") as fh:
                if value is not None:
                    json.dump(value, fh)
        result = self._run(workflow_step_script(REVIEW, START_STEP), {
            "sleep": "exit 0\n",
            # The run finishes on the second look after it's cancelled.
            "gh": 'printf "%s\\n" "$*" >> "$STUB/log"\n'
                  'args="$*"\n'
                  'while [ $# -gt 0 ]; do [ "$1" = --jq ] && filter=$2; shift; done\n'
                  'case "$args" in\n'
                  '  *"-X POST "*) exit "$REFUSED" ;;\n'
                  '  *"/workflows/ci.yml/runs "*"head_sha=abc"*) jq -r "$filter" "$STUB/runs" ;;\n'
                  '  *"/runs/123/jobs"*) jq -r "$filter" "$STUB/jobs" ;;\n'
                  '  *"/runs/123 --jq .status") [ "$(grep -c -- "/runs/123 --jq .status" "$STUB/log")" -lt 2 ]'
                  ' && echo in_progress || echo completed ;;\n'
                  '  *"/pulls/42 "*) echo "$NOW" ;;\n'
                  '  *) echo "unexpected: $args" >&2; exit 1 ;;\nesac\n',
        }, REPO="k/conduit", PR="42", HEAD_SHA="abc", NOW=now, REFUSED=str(int(refused)))
        self.assertEqual(result.returncode, int(refused), result.stdout + result.stderr)
        self.assertEqual("::warning::The Mac build did not start." in result.stdout, refused)
        return re.findall(r"-X POST repos/k/conduit" + RUN + r"/(\w+)", read(os.path.join(self.tmp, "log")))

    @staticmethod
    def _job(name, label, conclusion):
        return {"name": name, "labels": [label] if label else [], "conclusion": conclusion}

    def test_the_label_runs_ci_again_when_no_mac_built_it(self):
        linux = self._job("Plan", "ubuntu-latest", "success")
        for why, jobs in (("held here", [linux, self._job("Smoke", "xcode-27", "skipped")]),
                          ("left out on the desktop", [linux]),
                          ("cancelled", [linux, self._job("Package (macos-latest)", "macos-latest", "cancelled")])):
            with self.subTest(why):
                self.assertEqual(self._start(jobs), ["rerun"])

    def test_the_label_leaves_a_run_that_has_its_mac_build(self):
        for name, label in (("Smoke", "xcode-27"), ("Package (macos-latest)", "macos-latest")):
            for run, conclusion in ((("completed", "success"), "success"), (("completed", "failure"), "failure"),
                                    (("queued", None), None)):
                with self.subTest(name=name, conclusion=conclusion):
                    self.assertEqual(self._start([self._job(name, label, conclusion)], run), [])

    def test_a_run_still_going_is_stopped_before_it_starts_again(self):
        self.assertEqual(self._start([self._job("Plan", "ubuntu-latest", None)], ("in_progress", None)),
                         ["cancel", "rerun"])

    def test_a_pr_that_moved_on_keeps_its_newer_run(self):
        for now in ("open def", "closed abc"):
            with self.subTest(now):
                self.assertEqual(self._start([self._job("Plan", "ubuntu-latest", "success")], now=now), [])

    def test_a_refused_rerun_says_what_to_do(self):
        # GitHub refuses one more than 30 days after the run began.
        self.assertEqual(self._start([self._job("Plan", "ubuntu-latest", "success")], refused=True), ["rerun"])

    def test_nothing_to_start_without_a_run_or_before_its_approval(self):
        self.assertEqual(self._start(run=None), [])
        self.assertEqual(self._start(run=("completed", "action_required")), [])

    def test_the_label_job_is_for_open_forks_only_and_checks_nothing_out(self):
        job = read(REVIEW).split("\n  mac-build:\n", 1)[1].split("\n  review:\n", 1)[0]
        for condition in ("github.event.action == 'labeled'", "github.event.label.name == 'run-review'",
                          "github.event.pull_request.state == 'open'",
                          "github.event.pull_request.head.repo.full_name != github.repository"):
            self.assertIn(condition, job)
        self.assertNotIn("actions/checkout", job)
        self.assertIn("    permissions:\n      actions: write\n      pull-requests: read\n    steps:\n", job)
        self.assertNotIn("${{", workflow_step_script(REVIEW, START_STEP))


if __name__ == "__main__":
    unittest.main()
