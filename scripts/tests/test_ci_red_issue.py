"""ci-red-issue.py: which of main's test runs open or close a red issue."""

import unittest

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


if __name__ == "__main__":
    unittest.main()
