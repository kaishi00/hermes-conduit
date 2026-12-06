"""ci-red-issue.py: which of main's test runs open or close a red issue."""

import re
import unittest
from pathlib import Path
from unittest import mock

from _util import load_module

mod = load_module("ci_red_issue", "ci-red-issue.py")


def ci_run(**kw):
    run = {"name": "CI", "head_branch": "main", "event": "schedule",
           "conclusion": "failure", "head_sha": "a" * 40, "html_url": "https://x/run/1",
           "run_attempt": 1, "display_title": "CI"}
    run.update(kw)
    return run


def nightly_run(**kw):
    run = ci_run(name="Nightly", display_title="Nightly (overnight)", event="workflow_dispatch")
    run.update(kw)
    return run


SMOKE_FAILED = [{"name": "Smoke", "conclusion": "failure", "runner_id": 7, "steps": [{}]}]
SMOKE_PASSED = [{"name": "Smoke", "conclusion": "success", "runner_id": 7, "steps": [{}]}]
UNACQUIRED = {"name": "Unit (2)", "conclusion": "cancelled", "runner_id": 0, "steps": []}
RAN_AND_FAILED = {"name": "Unit (1)", "conclusion": "failure", "runner_id": 3, "steps": [{}]}


class OutcomeTests(unittest.TestCase):
    def test_a_scheduled_or_dispatched_ci_run_on_main_counts_when_smoke_ran(self):
        self.assertEqual("failure", mod.outcome(ci_run(), SMOKE_FAILED))
        self.assertEqual("success", mod.outcome(ci_run(conclusion="success"), SMOKE_PASSED))
        self.assertEqual("failure", mod.outcome(ci_run(event="workflow_dispatch"), SMOKE_FAILED))

    def test_a_pr_push_skipped_or_other_branch_ci_run_says_nothing(self):
        self.assertIsNone(mod.outcome(ci_run(event="pull_request"), SMOKE_FAILED))
        self.assertIsNone(mod.outcome(ci_run(event="push"), SMOKE_FAILED))
        self.assertIsNone(mod.outcome(ci_run(head_branch="feature"), SMOKE_FAILED))
        self.assertIsNone(mod.outcome(ci_run(conclusion="success"),
                                      [{"name": "Smoke", "conclusion": "skipped"}]))
        self.assertIsNone(mod.outcome(ci_run(), [{"name": "Smoke", "conclusion": "cancelled"}]))
        self.assertIsNone(mod.outcome(ci_run(), []))

    def test_smokes_own_result_decides_not_the_runs(self):
        self.assertEqual("success", mod.outcome(ci_run(conclusion="cancelled"), SMOKE_PASSED))
        self.assertEqual("failure", mod.outcome(ci_run(), [{"name": "Smoke", "conclusion": "timed_out"}]))

    def test_a_nightly_backup_that_skipped_every_test_job_says_nothing(self):
        skipped = [{"name": "Plan", "conclusion": "success"},
                   {"name": "Unit (1)", "conclusion": "skipped"}, {"name": "UI (1)", "conclusion": "skipped"}]
        self.assertIsNone(mod.outcome(nightly_run(event="schedule", display_title="Nightly",
                                                  conclusion="success"), skipped))
        self.assertFalse(mod.tests_passed("Nightly", skipped))
        ran = [{"name": "Plan", "conclusion": "success"}, {"name": "Unit (1)", "conclusion": "success"}]
        self.assertEqual("success", mod.outcome(nightly_run(conclusion="success"), ran))
        self.assertTrue(mod.tests_passed("Nightly", ran))
        self.assertFalse(mod.tests_passed("CI", [{"name": "Smoke", "conclusion": "skipped"}]))

    def test_only_the_nightly_run_counts_not_a_release_candidate(self):
        self.assertEqual("failure", mod.outcome(nightly_run(), [RAN_AND_FAILED]))
        self.assertEqual("failure", mod.outcome(nightly_run(event="schedule", display_title="Nightly"),
                                                [RAN_AND_FAILED]))
        self.assertIsNone(mod.outcome(nightly_run(display_title="Nightly"), [RAN_AND_FAILED]))
        self.assertEqual("success", mod.outcome(nightly_run(conclusion="success"),
                                                [{"name": "Unit (1)", "conclusion": "success"}]))
        self.assertIsNone(mod.outcome(nightly_run(conclusion="cancelled"), [UNACQUIRED]))

    def test_a_nightly_lost_only_to_unacquired_jobs_waits_for_its_last_rerun(self):
        self.assertIsNone(mod.outcome(nightly_run(), [UNACQUIRED]))
        self.assertIsNone(mod.outcome(nightly_run(run_attempt=2), [UNACQUIRED]))
        self.assertEqual("failure", mod.outcome(nightly_run(run_attempt=3), [UNACQUIRED]))
        self.assertEqual("failure", mod.outcome(nightly_run(), [UNACQUIRED, RAN_AND_FAILED]))


class ActionTests(unittest.TestCase):
    def test_one_issue_per_red_stretch(self):
        self.assertEqual("open", mod.plan_action("failure", None))
        self.assertEqual("comment", mod.plan_action("failure", 12))
        self.assertEqual("close", mod.plan_action("success", 12))
        self.assertIsNone(mod.plan_action("success", None))
        self.assertIsNone(mod.plan_action(None, 12))

    def test_the_failure_body_names_the_run_jobs_and_merges(self):
        body = mod.failure_body("CI", ci_run(), SMOKE_FAILED + [{"name": "Plan", "conclusion": "success"}],
                                ["abc123 Fix a thing (#1)"] * 32)
        self.assertIn("https://x/run/1", body)
        self.assertIn("`aaaaaaaaaaaa`", body)
        self.assertIn("Smoke (failure)", body)
        self.assertNotIn("Plan (", body)
        self.assertIn("- abc123 Fix a thing (#1)", body)
        self.assertIn("... and 2 more", body)
        self.assertIn("closes itself", body)
        self.assertNotIn("Merges since", mod.failure_body("Nightly", nightly_run(), [], []))



class TimeoutTests(unittest.TestCase):
    def notes(self, message):
        return lambda args: [{"message": message}]

    def test_a_smoke_stopped_at_its_timeout_is_a_failure(self):
        jobs = [{"name": "Smoke", "id": 5, "conclusion": "cancelled", "runner_id": 7, "steps": [{}]}]
        mod.mark_timeouts("o/r", jobs, self.notes(
            "The job running on runner X has exceeded the maximum execution time of 75 minutes."))
        self.assertEqual("timed_out", jobs[0]["conclusion"])
        self.assertEqual("failure", mod.outcome(ci_run(conclusion="cancelled"), jobs))

    def test_a_smoke_cancelled_by_hand_or_never_started_says_nothing(self):
        by_hand = [{"name": "Smoke", "id": 5, "conclusion": "cancelled", "runner_id": 7, "steps": [{}]}]
        mod.mark_timeouts("o/r", by_hand, self.notes("The operation was canceled."))
        self.assertIsNone(mod.outcome(ci_run(conclusion="cancelled"), by_hand))
        unacquired = [{"name": "Smoke", "id": 5, "conclusion": "cancelled", "runner_id": 0, "steps": []}]
        mod.mark_timeouts("o/r", unacquired, lambda args: self.fail("asked for annotations"))
        self.assertIsNone(mod.outcome(ci_run(conclusion="cancelled"), unacquired))


    def test_unreadable_annotations_leave_the_job_cancelled(self):
        def fetch(args):
            raise mod.subprocess.CalledProcessError(1, ["gh"])
        jobs = [{"name": "Smoke", "id": 5, "conclusion": "cancelled", "runner_id": 7, "steps": [{}]}]
        with mock.patch("builtins.print") as printed:
            mod.mark_timeouts("o/r", jobs, fetch)
        self.assertEqual("cancelled", jobs[0]["conclusion"])
        self.assertIsNone(mod.outcome(ci_run(conclusion="cancelled"), jobs))
        self.assertIn("Couldn't read", printed.call_args[0][0])


class RetryTests(unittest.TestCase):
    def test_a_github_read_is_tried_three_times(self):
        calls = []

        def fake_run(cmd, input=None, **kw):
            calls.append(cmd)
            if len(calls) < 3:
                raise mod.subprocess.CalledProcessError(1, cmd, stderr="502")
            return mod.subprocess.CompletedProcess(cmd, 0, stdout='[{"number": 4}]')
        with mock.patch.object(mod.subprocess, "run", fake_run), \
                mock.patch.object(mod.time, "sleep") as sleep:
            self.assertEqual([{"number": 4}], mod.gh(["-X", "GET", "repos/o/r/issues"]))
        self.assertEqual(3, len(calls))
        self.assertEqual([mock.call(10), mock.call(20)], sleep.call_args_list)

    def test_a_write_is_sent_once(self):
        """A POST GitHub applied whose answer was lost would be made twice."""
        for args in (["repos/o/r/issues"], ["-X", "POST", "repos/o/r/issues/1/comments"]):
            calls = []

            def fake_run(cmd, input=None, **kw):
                calls.append(input)
                raise mod.subprocess.CalledProcessError(1, cmd, stderr="502")
            with mock.patch.object(mod.subprocess, "run", fake_run), \
                    mock.patch.object(mod.time, "sleep"), mock.patch.object(mod.sys, "stderr"):
                with self.assertRaises(mod.subprocess.CalledProcessError):
                    mod.gh(args, {"title": "t"})
            self.assertEqual(1, len(calls))

    def test_the_last_failure_is_raised(self):
        def fake_run(cmd, input=None, **kw):
            raise mod.subprocess.CalledProcessError(1, cmd, stderr="502")
        with mock.patch.object(mod.subprocess, "run", fake_run), \
                mock.patch.object(mod.time, "sleep"), mock.patch.object(mod.sys, "stderr"):
            with self.assertRaises(mod.subprocess.CalledProcessError):
                mod.gh(["repos/o/r/issues"], tries=2)


class MainTests(unittest.TestCase):
    """What the report posts, with a fake GitHub."""

    def report(self, run, jobs, open_issues, fail_create=False, fail_close=(), fail_comment=()):
        import json
        import os
        import tempfile
        posted = []

        def fake_gh(args, payload=None, tries=None):
            path = next(a for a in args if a.startswith("repos/"))
            method = args[args.index("-X") + 1] if "-X" in args else "GET"
            if method == "GET":
                return [{"number": n} for n in open_issues]
            posted.append((method, path, payload))
            if fail_create and path.endswith("/issues") and method == "POST":
                open_issues.append(9)  # landed, but its answer was lost
                raise mod.subprocess.CalledProcessError(1, ["gh"])
            if method == "POST" and path.endswith("/comments") and int(path.split("/")[-2]) in fail_comment:
                raise mod.subprocess.CalledProcessError(1, ["gh"])
            if method == "PATCH" and int(path.rsplit("/", 1)[1]) in fail_close:
                raise mod.subprocess.CalledProcessError(1, ["gh"])
            return {"number": 9}
        with tempfile.TemporaryDirectory() as tmp:
            rj, jj = os.path.join(tmp, "run.json"), os.path.join(tmp, "jobs.json")
            with open(rj, "w") as f:
                json.dump(run, f)
            with open(jj, "w") as f:
                json.dump(jobs, f)
            with mock.patch.object(mod, "gh", fake_gh), mock.patch.object(mod, "last_passing_sha", lambda *a: ""), \
                    mock.patch.object(mod.time, "sleep"), mock.patch("builtins.print"), \
                    mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "o/r"}):
                if fail_close or fail_comment:
                    with self.assertRaises(RuntimeError):
                        mod.main(["--run-json", rj, "--jobs-json", jj])
                else:
                    self.assertEqual(0, mod.main(["--run-json", rj, "--jobs-json", jj]))
        return posted

    def test_a_pass_closes_every_open_red_issue(self):
        posted = self.report(ci_run(conclusion="success"), SMOKE_PASSED, [3, 5])
        closed = [path for method, path, _ in posted if method == "PATCH"]
        self.assertEqual(["repos/o/r/issues/3", "repos/o/r/issues/5"], closed)

    def test_one_issue_that_wont_close_leaves_the_rest_closed_and_fails(self):
        posted = self.report(ci_run(conclusion="success"), SMOKE_PASSED, [3, 5], fail_close=(3,))
        closed = [path for method, path, _ in posted if method == "PATCH"]
        self.assertEqual(["repos/o/r/issues/3", "repos/o/r/issues/5"], closed)

    def test_a_comment_that_fails_still_closes_the_issue_and_fails_the_step(self):
        """The PATCH still goes; the step fails after, so the lost comment is seen."""
        posted = self.report(ci_run(conclusion="success"), SMOKE_PASSED, [3], fail_comment=(3,))
        closed = [path for method, path, _ in posted if method == "PATCH"]
        self.assertEqual(["repos/o/r/issues/3"], closed)

    def test_a_create_whose_answer_was_lost_is_not_posted_again(self):
        posted = self.report(ci_run(), SMOKE_FAILED, [], fail_create=True)
        creates = [p for p in posted if p[1] == "repos/o/r/issues" and p[0] == "POST"]
        self.assertEqual(1, len(creates))


class LastPassingTests(unittest.TestCase):
    """The baseline the issue's merge list starts from."""

    def lookup(self, run, runs, jobs_by_id):
        def fake_gh(args, payload=None, tries=3):
            path = next(a for a in args if a.startswith("repos/"))
            if path.endswith("/runs"):
                ev = next(a for a in args if a.startswith("event=")).split("=", 1)[1]
                return {"workflow_runs": [r for r in runs if r["event"] == ev]}
            run_id = int(re.search(r"/runs/(\d+)/jobs", path).group(1))
            return {"jobs": jobs_by_id[run_id]}
        with mock.patch.object(mod, "gh", fake_gh):
            return mod.last_passing_sha("o/r", run)

    def test_takes_the_newest_earlier_run_whose_tests_passed(self):
        run = ci_run(id=10, workflow_id=1, created_at="2026-12-05T12:00:00Z")
        runs = [
            {"id": 10, "event": "schedule", "created_at": "2026-12-05T12:00:00Z", "head_sha": "now"},
            {"id": 11, "event": "workflow_dispatch", "created_at": "2026-12-05T13:00:00Z", "head_sha": "later"},
            {"id": 9, "event": "schedule", "created_at": "2026-12-05T09:00:00Z", "head_sha": "skipped"},
            {"id": 8, "event": "workflow_dispatch", "created_at": "2026-12-05T08:00:00Z", "head_sha": "cancelled-run"},
            {"id": 7, "event": "schedule", "created_at": "2026-12-05T06:00:00Z", "head_sha": "older"},
        ]
        jobs = {11: SMOKE_PASSED, 9: [{"name": "Smoke", "conclusion": "skipped"}],
                8: SMOKE_PASSED, 7: SMOKE_PASSED}
        self.assertEqual("cancelled-run", self.lookup(run, runs, jobs))

    def test_a_nightly_baseline_is_never_a_release_candidate(self):
        run = nightly_run(id=10, workflow_id=2, created_at="2026-12-05T12:00:00Z")
        runs = [
            {"id": 9, "event": "workflow_dispatch", "display_title": "Nightly",
             "created_at": "2026-12-05T10:00:00Z", "head_sha": "rc"},
            {"id": 8, "event": "workflow_dispatch", "display_title": "Nightly (overnight)",
             "created_at": "2026-12-05T08:00:00Z", "head_sha": "overnight"},
        ]
        passed = [{"name": "Unit (1)", "conclusion": "success"}]
        self.assertEqual("overnight", self.lookup(run, runs, {9: passed, 8: passed}))


class RerunCapTests(unittest.TestCase):
    def test_the_last_attempt_matches_nightly_rerun(self):
        text = (Path(__file__).resolve().parents[2] / ".github/workflows/nightly-rerun.yml").read_text()
        cap = re.search(r"workflow_run\.run_attempt < (\d+)", text)
        self.assertIsNotNone(cap)
        self.assertEqual(mod.LAST_NIGHTLY_ATTEMPT, int(cap.group(1)))


if __name__ == "__main__":
    unittest.main()
