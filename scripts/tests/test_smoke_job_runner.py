"""Integration coverage for the hosted test jobs' bash run steps.

The test steps' load-bearing behaviour - the empty-selection guard, the
failure annotations, the UI smoke job's one targeted retry, and the nightly
unit shards' bounded sequential batching that runs every batch past a failed
one - exists only inside `.github/workflows/ci.yml` (the smoke job) and
`.github/workflows/nightly.yml` (the unit shards). This module extracts those
`run:` bodies from the workflows and executes them against a stub
`xcodebuild`, so a broken loop or a guard that stopped guarding fails the
CI-tooling suite instead of the first run that touches the workflow.

It is deliberately stdlib-only and YAML-library-free (the workflow is parsed by
indentation, like `test_ci_workflow_contract`), and it runs the script with
whatever `bash` is on PATH - bash 3.2 on macOS runners, where the local gate's
static phase runs this same suite.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

from _util import SCRIPTS_DIR, workflow_step_script

REPO_ROOT = os.path.dirname(SCRIPTS_DIR)
WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "ci.yml")
NIGHTLY = os.path.join(REPO_ROOT, ".github", "workflows", "nightly.yml")

# The nightly unit shards' batch runner (CI v4's PR unit shards).
UNIT_STEP = "Run this shard's unit classes"
# The smoke job's two test steps (ci.yml).
UNIT_SMOKE_STEP = "Run the curated unit smoke classes"
UI_STEP = "Run the curated UI smoke suite"
# The nightly timing families and UI shards.
TIMING_STEP = "Run the timing families"
UI_SHARD_STEP = "Run this shard's UI classes"

STEP_WORKFLOWS = {UNIT_STEP: NIGHTLY, UNIT_SMOKE_STEP: WORKFLOW, UI_STEP: WORKFLOW,
                  TIMING_STEP: NIGHTLY, UI_SHARD_STEP: NIGHTLY}

# What xcodebuild printed on the 2026-11-17 Nightly when the device's runtime
# was gone at install, before any test ran.
LOST_RUNTIME_OUTPUT = "\n".join([
    "Testing failed:",
    "\tThe iOS 27.2 simulator runtime is not available.",
    "\tConduit encountered an error (Failed to prepare device 'iPhone 18 Pro' for impending"
    " launch. (Underlying Error: The iOS 27.2 simulator runtime is not available. runtime path"
    " not found. Download the iOS 27.2 simulator runtime from the Xcode Settings.))",
    "** TEST EXECUTE FAILED **",
])

# Records every invocation, and can be told to fail from the Nth one on.
STUB = """#!/usr/bin/env bash
printf 'INVOKE|%s\\n' "$*" >> "$STUB_LOG"
count=$(grep -c '^INVOKE|' "$STUB_LOG" 2>/dev/null || printf '1')
fail=0
if [ -n "${STUB_FAIL_AT:-}" ] && [ "$count" -ge "$STUB_FAIL_AT" ]; then
  fail=1
fi
if [ -n "${STUB_FAIL_FIRST_N:-}" ] && [ "$count" -le "$STUB_FAIL_FIRST_N" ]; then
  fail=1
fi
if [ "$fail" = "1" ]; then
  if [ -n "${STUB_FAILURE_OUTPUT:-}" ]; then
    printf '%s\\n' "$STUB_FAILURE_OUTPUT"
  fi
  if [ "${STUB_SILENT_FAIL:-0}" != "1" ]; then
    printf "Test Suite '%s' failed\\n" "${STUB_FLAKE_CLASS:-StubFailingTests}"
  fi
  exit 1
fi
if [ -n "${STUB_SUCCESS_OUTPUT:-}" ]; then
  printf '%s\\n' "$STUB_SUCCESS_OUTPUT"
fi
exit 0
"""

# Answers the device probes the prepare step makes through ci-lib.sh, so the
# step resolves a destination instead of waiting out its settle budget. The run
# steps' stub is separate: they are invoked through xcodebuild.
STUB_XCRUN = """#!/usr/bin/env bash
if [ "${1:-}" = "xcresulttool" ]; then
  printf '%s\\n' "${STUB_RESULT_DOC:-unreadable-result}"
  exit 0
fi
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "list" ] && [ "${3:-}" = "devices" ]; then
  printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"name":"%s","udid":"STUB-DEVICE-0000-0000","isAvailable":true}]}}\\n' "${SIMULATOR_NAME:-iPhone 17 Pro}"
fi
if [ "${1:-}" = "simctl" ] && [ "${2:-}" = "list" ] && [ "${3:-}" = "runtimes" ]; then
  printf '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-2","buildversion":"24B8117","bundlePath":"/stub/missing/iOS 27.2.simruntime"}]}\\n'
fi
exit 0
"""


def _step_script(step_name):
    """Return the dedented `run:` block of the named workflow step."""
    return workflow_step_script(STEP_WORKFLOWS[step_name], step_name)


class SmokeJobRunnerTests(unittest.TestCase):
    def setUp(self):
        if not os.path.exists(WORKFLOW) or not os.path.exists(NIGHTLY):
            self.skipTest("ci.yml or nightly.yml not present")
        self.bash = shutil.which("bash")
        if not self.bash:
            self.skipTest("bash not available")
        self.tmp = tempfile.mkdtemp(prefix="smoke-job-")
        self.bin = os.path.join(self.tmp, "bin")
        os.makedirs(self.bin)
        self.log = os.path.join(self.tmp, "calls.log")
        for name, body in (("xcodebuild", STUB), ("xcrun", STUB_XCRUN),
                           ("defaults", "#!/usr/bin/env bash\nexit 0\n")):
            path = os.path.join(self.bin, name)
            with open(path, "w", encoding="utf-8", newline="\n") as fh:
                fh.write(body)
            os.chmod(path, 0o755)
        if not self._stub_runs():
            self.skipTest("cannot execute a stub executable in this environment")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _env(self, **extra):
        env = dict(os.environ)
        # Nothing from the developer's shell may leak into the step: the
        # "unset" case must actually be unset.
        for name in ("UNIT_BATCH_SIZE", "STUB_FAIL_AT", "STUB_FAIL_FIRST_N",
                     "STUB_FLAKE_CLASS", "STUB_SILENT_FAIL", "UNIT_CLASSES", "GUEST_REQUIRED",
                     "UI_CLASSES", "STUB_RESULT_DOC", "STUB_FAILURE_OUTPUT",
                     "STUB_SUCCESS_OUTPUT", "UNIT_SMOKE_LOG",
                     "UNIT_TEST_ALLOWANCE_S", "TIMING_CLASSES", "SIMULATOR_UDID"):
            env.pop(name, None)
        # The unit step keeps each batch's log under RUNNER_TEMP.
        env["RUNNER_TEMP"] = self.tmp
        # The unit smoke step's log (ci-lane/ in the workflow).
        env["UNIT_SMOKE_LOG"] = os.path.join(self.tmp, "lane", "unit-smoke.log")
        env["GITHUB_STEP_SUMMARY"] = os.path.join(self.tmp, "step-summary.md")
        env["PATH"] = self.bin + os.pathsep + env.get("PATH", "")
        env["STUB_LOG"] = self.log
        env["XCRUN_FILE"] = os.path.join(self.tmp, "fake.xctestrun")
        env["SIMULATOR_NAME"] = "iPhone 17 Pro"
        # The lost-runtime recovery's reboot skips its settle sleep.
        env["GATE_SLEEP_SCALE"] = "0"
        # Exported by the "Prepare the pinned simulator destination" step, which
        # needs macOS-only machinery (ci-lib.sh job control) - its wiring is
        # pinned by WorkflowContractTests instead.
        env["DESTINATION"] = "platform=iOS Simulator,id=STUB-UDID,arch=arm64"
        env.update({k: str(v) for k, v in extra.items()})
        return env

    def _stub_runs(self):
        probe = os.path.join(self.tmp, "probe.sh")
        with open(probe, "w", encoding="utf-8", newline="\n") as fh:
            fh.write("#!/usr/bin/env bash\nxcodebuild --probe || exit 1\n")
        proc = subprocess.run([self.bash, probe], env=self._env(),
                              capture_output=True, text=True)
        return proc.returncode == 0

    def _run_step(self, step_name, **env_extra):
        path = os.path.join(self.tmp, step_name.replace(" ", "_") + ".sh")
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(_step_script(step_name))
        with open(self.log, "w", encoding="utf-8"):
            pass
        # The steps call scripts/ by a path relative to the checkout.
        return subprocess.run([self.bash, path], env=self._env(**env_extra),
                              capture_output=True, text=True, cwd=REPO_ROOT)

    def _invocations(self):
        with open(self.log, encoding="utf-8") as fh:
            return [l for l in fh.read().splitlines() if l.startswith("INVOKE|")]

    @staticmethod
    def _classes(prefix, count):
        return ",".join("{0}{1}Tests".format(prefix, i) for i in range(count))

    # --- smoke job: the curated unit classes, one invocation -----------------

    SMOKE_UNIT_CLASSES = ("AppStateForegroundLifecycleTests,ProfileDiscoveryTests,"
                          "BotModeTests,HermesClientTests,ComposerDraftStoreTests,"
                          "MarkdownLargeDocumentTests,NotificationDashboardOwnershipTests")

    def test_unit_smoke_runs_the_curated_classes_in_one_invocation(self):
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES=self.SMOKE_UNIT_CLASSES)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        invocations = self._invocations()
        self.assertEqual(len(invocations), 1, invocations)
        self.assertEqual(invocations[0].count("-only-testing:ConduitTests/"), 7)
        for flag in ("test-without-building", "-parallel-testing-enabled NO",
                     "-collect-test-diagnostics never", "-test-timeouts-enabled YES",
                     "-default-test-execution-time-allowance 180",
                     "-destination platform=iOS Simulator,id=STUB-UDID,arch=arm64"):
            self.assertIn(flag, invocations[0])
        self.assertTrue(os.path.exists(os.path.join(self.tmp, "lane", "unit-smoke.log")),
                        "the invocation's output is kept for the diagnostics upload")

    def test_unit_smoke_failure_fails_once_without_retry_and_annotates(self):
        output = "\n".join([
            "Test Case '-[ConduitTests.BotModeTests testA]' started.",
            "/w/ConduitTests/BotModeTests.swift:12: error: -[ConduitTests.BotModeTests testA] :"
            " XCTAssertEqual failed: (\"100%\") is not equal to (\"0%\")",
            "Test Case '-[ConduitTests.BotModeTests testA]' failed (0.010 seconds).",
            "Failing tests:",
            "\tBotModeTests.testA()",
            "",
            "** TEST EXECUTE FAILED **",
        ])
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES=self.SMOKE_UNIT_CLASSES,
                              STUB_FAIL_FIRST_N=1, STUB_FAILURE_OUTPUT=output)
        self.assertNotEqual(proc.returncode, 0, "a unit smoke failure must fail the step")
        self.assertEqual(len(self._invocations()), 1,
                         "a unit failure is a test bug: no retry of any kind")
        notes = [line for line in proc.stdout.splitlines()
                 if line.startswith("::error title=unit smoke failures::")]
        self.assertEqual(len(notes), 1, proc.stdout)
        self.assertEqual(notes[0].split("::", 2)[2].split("%0A"), [
            "Failing tests:",
            "\tBotModeTests.testA()",
            "/w/ConduitTests/BotModeTests.swift:12: error: -[ConduitTests.BotModeTests testA] :"
            " XCTAssertEqual failed: (\"100%25\") is not equal to (\"0%25\")",
            "Test Case '-[ConduitTests.BotModeTests testA]' failed (0.010 seconds).",
        ])
        self.assertRegex(proc.stdout, r"(?m)^::notice title=unit smoke took [0-9]+s::"
                         r"its output has no test totals$")

    # --- a simulator runtime lost before any test ran -----------------------

    def test_a_lost_runtime_reruns_each_test_step_once_after_a_reboot(self):
        # Nothing was tested, so a second attempt retries no test; the step
        # passes when it does, and says what happened. A recovered loss
        # leaves the job green, so each step also puts the runtime paths on
        # the run page (the script lists them with jq, as the runners have).
        summary_path = os.path.join(self.tmp, "step-summary.md")
        for step, extra in ((UNIT_STEP, {"UNIT_CLASSES": self._classes("Unit", 3)}),
                            (UNIT_SMOKE_STEP, {"UNIT_CLASSES": self.SMOKE_UNIT_CLASSES}),
                            (TIMING_STEP, {"TIMING_CLASSES": "TranscriptPerformanceFixtureTests"}),
                            (UI_SHARD_STEP, {"UI_CLASSES": "ChatUITests"})):
            with self.subTest(step=step):
                if os.path.exists(summary_path):
                    os.remove(summary_path)
                proc = self._run_step(step, STUB_FAIL_FIRST_N=1, STUB_SILENT_FAIL=1,
                                      STUB_FAILURE_OUTPUT=LOST_RUNTIME_OUTPUT, **extra)
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertEqual(len(self._invocations()), 2, self._invocations())
                self.assertIn("::warning title=Simulator runtime lost::", proc.stdout)
                self.assertIn("simulator runtime diagnostics", proc.stdout)
                if shutil.which("jq"):
                    with open(summary_path, encoding="utf-8") as fh:
                        summary = fh.read()
                    self.assertIn("Simulator runtime lost before any test ran", summary)
                    self.assertIn("com.apple.CoreSimulator.SimRuntime.iOS-27-2 (24B8117): "
                                  "/stub/missing/iOS 27.2.simruntime [MISSING]", summary)
        # The second attempt appends, so the uploaded batch log keeps the
        # first attempt's lost-runtime lines.
        with open(os.path.join(self.tmp, "unit-batch-1.log"), encoding="utf-8") as fh:
            self.assertIn("runtime path not found", fh.read())

    def test_a_runtime_lost_twice_fails_the_step(self):
        for step, extra in ((UNIT_STEP, {"UNIT_CLASSES": self._classes("Unit", 3)}),
                            (UNIT_SMOKE_STEP, {"UNIT_CLASSES": self.SMOKE_UNIT_CLASSES}),
                            (TIMING_STEP, {"TIMING_CLASSES": "TranscriptPerformanceFixtureTests"}),
                            (UI_SHARD_STEP, {"UI_CLASSES": "ChatUITests"})):
            with self.subTest(step=step):
                proc = self._run_step(step, STUB_FAIL_AT=1, STUB_SILENT_FAIL=1,
                                      STUB_FAILURE_OUTPUT=LOST_RUNTIME_OUTPUT, **extra)
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertEqual(len(self._invocations()), 2,
                                 "one more attempt, never a loop")

    def test_a_test_failure_mentioning_the_runtime_is_not_rerun(self):
        # Once a test case has started, the failure is a test's, whatever the
        # log says: the unit shards and timing families never retry tests.
        output = "Test Case '-[ConduitTests.Unit0Tests testA]' started.\n" + LOST_RUNTIME_OUTPUT
        for step, extra in ((UNIT_STEP, {"UNIT_CLASSES": self._classes("Unit", 3)}),
                            (TIMING_STEP, {"TIMING_CLASSES": "TranscriptPerformanceFixtureTests"})):
            with self.subTest(step=step):
                proc = self._run_step(step, STUB_FAIL_FIRST_N=1, STUB_SILENT_FAIL=1,
                                      STUB_FAILURE_OUTPUT=output, **extra)
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertEqual(len(self._invocations()), 1, self._invocations())
                self.assertNotIn("Simulator runtime lost", proc.stdout)

    def test_unit_smoke_failure_without_test_output_still_fails(self):
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES=self.SMOKE_UNIT_CLASSES,
                              STUB_FAIL_FIRST_N=1, STUB_SILENT_FAIL=1)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("::error::unit smoke failed:", proc.stdout)

    def test_guest_pr_requires_a_real_guest_case_to_pass(self):
        for output in ("Executed 0 tests, with 0 failures",
                       "Test Case '-[ConduitTests.OtherTests testOther]' passed (0.1 seconds)."):
            proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES="GuestAccessTests,OtherTests", GUEST_REQUIRED="true",
                                  STUB_SUCCESS_OUTPUT=output)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("No passing GuestAccessTests", proc.stdout)
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES="GuestAccessTests", GUEST_REQUIRED="true",
                              STUB_SUCCESS_OUTPUT="Test Case '-[ConduitTests.GuestAccessTests testJoin]' passed (0.1 seconds).")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("-only-testing:ConduitTests/GuestAccessTests", self._invocations()[0])

    def test_unit_smoke_posts_its_timing(self):
        output = "\n".join([
            "Test Suite 'Selected tests' passed at 2026-10-15 23:31:00.000.",
            "\t Executed 391 tests, with 0 failures (0 unexpected) in 96.728 (97.012) seconds",
            "** TEST EXECUTE SUCCEEDED **",
        ])
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES=self.SMOKE_UNIT_CLASSES,
                              STUB_SUCCESS_OUTPUT=output)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertRegex(proc.stdout, r"(?m)^::notice title=unit smoke took [0-9]+s::"
                         r"391 tests ran for 97s of it$")

    def test_unit_smoke_refuses_an_empty_selection_or_destination(self):
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES="")
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(self._invocations(), [],
                         "nothing may be invoked without a class filter")
        self.assertIn("refusing to run unfiltered", proc.stdout + proc.stderr)
        proc = self._run_step(UNIT_SMOKE_STEP, UNIT_CLASSES=self.SMOKE_UNIT_CLASSES,
                              DESTINATION="")
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(self._invocations(), [])
        self.assertIn("DESTINATION is empty", proc.stdout)

    # --- nightly unit shards: bounded sequential batches --------------------

    def test_unit_smoke_splits_into_batches_of_the_configured_size(self):
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 32),
                              UNIT_BATCH_SIZE=8)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        invocations = self._invocations()
        self.assertEqual(len(invocations), 4, invocations)
        for invocation in invocations:
            self.assertEqual(invocation.count("-only-testing:ConduitTests/"), 8,
                             invocation)
        self.assertEqual(proc.stdout.count("::group::"), 4)
        self.assertEqual(proc.stdout.count("::group::"), proc.stdout.count("::endgroup::"))

    def test_unit_smoke_defaults_the_batch_size_when_unset(self):
        # The workflow always sets UNIT_BATCH_SIZE; the default exists so a
        # future edit that forgets it degrades to the shipped batch size,
        # not to `set -u` and not to an unbounded invocation.
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 92))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 3, "92 classes / at most 45 per batch")
        self.assertIn("in 3 batch(es) of at most 31 (cap 45)", proc.stdout)

    def test_unit_smoke_splits_the_remainder_evenly(self):
        # Every invocation pays the same fixed cost, so the fewest batches the
        # cap allows, of even size, instead of full batches and a small rest.
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 20),
                              UNIT_BATCH_SIZE=8)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        sized = [i.count("-only-testing:ConduitTests/") for i in self._invocations()]
        self.assertEqual(sized, [7, 7, 6], sized)

    def test_unit_smoke_runs_a_single_class_in_one_batch(self):
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES="OnlyOneTests",
                              UNIT_BATCH_SIZE=8)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 1)

    def test_unit_shard_runs_every_batch_and_fails_when_one_fails(self):
        # A failing batch must fail the job, but must not hide the batches
        # after it: the shard is the whole suite's coverage for its classes.
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 20),
                              UNIT_BATCH_SIZE=8, STUB_FAIL_FIRST_N=2)
        self.assertNotEqual(proc.returncode, 0,
                            "a failing batch must fail the job")
        invocations = self._invocations()
        self.assertEqual(len(invocations), 3, invocations)
        self.assertIn("2 of 3 batch invocation(s) failed (batches 1 2)", proc.stdout)
        self.assertEqual(proc.stdout.count("::group::"), proc.stdout.count("::endgroup::"),
                         "every opened log group must be closed, including on failure")

    def test_a_failed_unit_batch_annotates_its_failing_cases(self):
        # The job log API returns only a job's last 5,000 lines, which an early
        # batch's failures do not reach; its annotations always can be read.
        output = "\n".join([
            "Test Case '-[ConduitTests.Unit0Tests testA]' started.",
            "/w/ConduitTests/Unit0Tests.swift:12: error: -[ConduitTests.Unit0Tests testA] :"
            " XCTAssertEqual failed: (\"100%\") is not equal to (\"0%\")",
            "Test Case '-[ConduitTests.Unit0Tests testA]' failed (0.010 seconds).",
            "Test Case '-[ConduitTests.Unit0Tests testB]' passed (0.001 seconds).",
            "Failing tests:",
            "\tUnit0Tests.testA()",
            "",
            "** TEST EXECUTE FAILED **",
        ])
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 4),
                              UNIT_BATCH_SIZE=2, STUB_FAIL_FIRST_N=1,
                              STUB_FAILURE_OUTPUT=output)
        self.assertNotEqual(proc.returncode, 0)
        notes = [line for line in proc.stdout.splitlines()
                 if line.startswith("::error title=unit batch 1 failures::")]
        self.assertEqual(len(notes), 1, proc.stdout)
        # xcodebuild's complete list first, then the messages.
        self.assertEqual(notes[0].split("::", 2)[2].split("%0A"), [
            "Failing tests:",
            "\tUnit0Tests.testA()",
            "/w/ConduitTests/Unit0Tests.swift:12: error: -[ConduitTests.Unit0Tests testA] :"
            " XCTAssertEqual failed: (\"100%25\") is not equal to (\"0%25\")",
            "Test Case '-[ConduitTests.Unit0Tests testA]' failed (0.010 seconds).",
        ])
        self.assertNotIn("unit batch 2 failures", proc.stdout)
        self.assertIn("Test Case '-[ConduitTests.Unit0Tests testB]' passed", proc.stdout,
                      "the batch's output still reaches the job log")

    def test_each_unit_batch_posts_its_timing(self):
        # The job log API cuts off an early batch's lines; its notice stays.
        output = "\n".join([
            "Test Suite 'Unit0Tests' passed at 2026-10-15 23:30:00.000.",
            "\t Executed 2 tests, with 0 failures (0 unexpected) in 0.010 (0.020) seconds",
            "Test Suite 'Selected tests' passed at 2026-10-15 23:31:00.000.",
            "\t Executed 1140 tests, with 0 failures (0 unexpected) in 196.728 (197.012) seconds",
            "** TEST EXECUTE SUCCEEDED **",
        ])
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 4),
                              UNIT_BATCH_SIZE=2, STUB_SUCCESS_OUTPUT=output)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        notes = [line for line in proc.stdout.splitlines()
                 if line.startswith("::notice title=unit batch ")]
        self.assertEqual(len(notes), 2, proc.stdout)
        for number, note in enumerate(notes, start=1):
            self.assertRegex(note, r"^::notice title=unit batch {0} took [0-9]+s::"
                             r"1140 tests ran for 197s of it$".format(number))

    def test_a_failed_unit_batch_posts_its_timing_too(self):
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 2),
                              UNIT_BATCH_SIZE=2, STUB_FAIL_FIRST_N=1)
        self.assertNotEqual(proc.returncode, 0)
        self.assertRegex(proc.stdout, r"(?m)^::notice title=unit batch 1 took [0-9]+s::"
                         r"its output has no test totals$")

    def _failing_list_annotation(self, count):
        output = "\n".join(["Failing tests:"]
                           + ["\tUnit0Tests.test{0}()".format(n) for n in range(count)]
                           + ["", "** TEST EXECUTE FAILED **"])
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 2),
                              UNIT_BATCH_SIZE=2, STUB_FAIL_FIRST_N=1,
                              STUB_FAILURE_OUTPUT=output)
        notes = [line for line in proc.stdout.splitlines()
                 if line.startswith("::error title=unit batch 1 failures::")]
        self.assertEqual(len(notes), 1, proc.stdout)
        return notes[0].split("::", 2)[2].split("%0A")

    def test_a_long_failing_list_is_cut_with_a_marker(self):
        lines = self._failing_list_annotation(45)
        self.assertEqual(lines[:2], ["Failing tests:", "\tUnit0Tests.test0()"])
        self.assertEqual(len(lines), 41)
        self.assertEqual(lines[-1], "\t(more failing tests in the job log)")

    def test_a_failing_list_within_the_cap_is_whole(self):
        lines = self._failing_list_annotation(39)
        self.assertEqual(lines[-1], "\tUnit0Tests.test38()")
        self.assertEqual(len(lines), 40)

    def test_unit_smoke_refuses_an_empty_selection(self):
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES="", UNIT_BATCH_SIZE=8)
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(self._invocations(), [],
                         "nothing may be invoked without a class filter")
        self.assertIn("refusing to run unfiltered", proc.stdout + proc.stderr)

    def test_unit_smoke_rejects_a_malformed_batch_size(self):
        for bad in ("", "0", "many", "00", " "):
            proc = self._run_step(UNIT_STEP, UNIT_CLASSES="SomeTests",
                                  UNIT_BATCH_SIZE=bad)
            self.assertNotEqual(proc.returncode, 0, "batch size {0!r}".format(bad))
            self.assertEqual(self._invocations(), [], "batch size {0!r}".format(bad))

    def test_unit_smoke_reads_a_leading_zero_batch_size_as_decimal(self):
        # `10#` is load-bearing: without it bash would read "08" as an invalid
        # octal and the step would die instead of batching.
        proc = self._run_step(UNIT_STEP, UNIT_CLASSES=self._classes("Unit", 8),
                              UNIT_BATCH_SIZE="08")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 1)
        self.assertIn("batch(es) of at most 8 (cap 8)", proc.stdout)

    # --- UI smoke: one invocation, same guards ------------------------------

    def test_ui_smoke_runs_the_curated_classes_in_one_invocation(self):
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        invocations = self._invocations()
        self.assertEqual(len(invocations), 1, invocations)
        self.assertEqual(invocations[0].count("-only-testing:ConduitUITests/"), 2)

    def test_ui_smoke_absorbs_one_runner_flake_and_reports_it(self):
        # The lane runner's rule for a failing UI batch: one targeted retry,
        # with the class that failed reported as a runner-level flake.
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1,
                              STUB_FLAKE_CLASS="ConnectionSetupUITests")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 2, "exactly one retry")
        self.assertIn("runner-level flake absorbed", proc.stdout)
        self.assertIn("ConnectionSetupUITests", proc.stdout)

    @staticmethod
    def _result_doc(failed):
        return json.dumps({"testNodes": [{"children": [{"nodeType": "Test Bundle",
            "name": "ConduitUITests", "children": [
                {"nodeType": "Test Suite", "name": cls, "children": [
                    {"nodeType": "Test Case", "name": "testFixture()",
                     "result": "Failed" if cls in failed else "Passed"}]}
                for cls in ("ConnectionSetupUITests", "ProfilePickerUITests")]}]}]})

    def test_ui_retry_excludes_the_class_that_already_passed(self):
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1,
                              STUB_RESULT_DOC=self._result_doc(["ProfilePickerUITests"]))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        invocations = self._invocations()
        self.assertEqual(len(invocations), 2)
        self.assertIn("-only-testing:ConduitUITests/ConnectionSetupUITests", invocations[0])
        self.assertIn("-only-testing:ConduitUITests/ProfilePickerUITests", invocations[1])
        self.assertNotIn("-only-testing:ConduitUITests/ConnectionSetupUITests", invocations[1])

    def test_ui_retry_includes_multiple_failed_classes_once(self):
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1,
                              STUB_RESULT_DOC=self._result_doc(["ConnectionSetupUITests", "ProfilePickerUITests"]))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 2)
        self.assertEqual(self._invocations()[1].count("-only-testing:ConduitUITests/"), 2)

    def test_ui_assertion_metadata_retries_only_the_failed_class(self):
        doc = json.loads(self._result_doc(["ProfilePickerUITests"]))
        failed_case = doc["testNodes"][0]["children"][0]["children"][1]["children"][0]
        failed_case["children"] = [{"nodeType": "Failure Message", "name": "XCTAssertTrue failed",
                                    "sourceLocation": {"filePath": "ProfilePickerUITests.swift", "lineNumber": 115}}]
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1, STUB_RESULT_DOC=json.dumps(doc))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 2)
        self.assertIn("-only-testing:ConduitUITests/ProfilePickerUITests", self._invocations()[1])
        self.assertNotIn("-only-testing:ConduitUITests/ConnectionSetupUITests", self._invocations()[1])
        self.assertNotIn("retaining entire selection", proc.stderr)

    def _retry_with_case_children(self, children, failed_class_children=True):
        """Fail ProfilePickerUITests and hang `children` under its case (or
        under ConnectionSetupUITests' passing case); return the step."""
        doc = json.loads(self._result_doc(["ProfilePickerUITests"]))
        suites = doc["testNodes"][0]["children"][0]["children"]
        target = suites[1] if failed_class_children else suites[0]
        target["children"][0]["children"] = children
        return self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1, STUB_RESULT_DOC=json.dumps(doc))

    def test_ui_failure_diagnostics_still_retry_only_the_failed_class(self):
        # What a real failed UI case carries: the failure message (with its
        # own result and source reference) and the screenshot attachment.
        proc = self._retry_with_case_children([
            {"nodeType": "Failure Message", "name": "ProfilePickerUITests.swift:119: XCTAssertTrue failed",
             "result": "Failed",
             "children": [{"nodeType": "Source Code Reference", "name": "ProfilePickerUITests.swift:119"}]},
            {"nodeType": "Attachment", "name": "Screenshot at failure"},
            {"nodeType": "Runtime Warning", "name": "Publishing changes from background threads"},
        ])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        retry = self._invocations()[1]
        self.assertIn("-only-testing:ConduitUITests/ProfilePickerUITests", retry)
        self.assertNotIn("-only-testing:ConduitUITests/ConnectionSetupUITests", retry)
        self.assertNotIn("retaining entire selection", proc.stderr)

    def test_a_passing_case_may_carry_a_runtime_warning(self):
        proc = self._retry_with_case_children(
            [{"nodeType": "Runtime Warning", "name": "Main thread checker"}],
            failed_class_children=False)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("-only-testing:ConduitUITests/ConnectionSetupUITests", self._invocations()[1])
        self.assertNotIn("retaining entire selection", proc.stderr)

    def test_unknown_or_inconsistent_case_children_retain_the_entire_selection(self):
        for children, on_failed_class in (
            ([{"nodeType": "Repetition", "name": "Repetition 1", "result": "Failed"}], True),
            ([{"nodeType": "Test Case", "name": "hidden()", "result": "Failed"}], True),
            ([{"nodeType": "Attachment", "name": "x",
               "children": [{"nodeType": "Test Case Run", "name": "run", "result": "Failed"}]}], True),
            ([{"nodeType": "Failure Message", "name": "XCTFail", "result": "Failed"}], False),
            ([{"nodeType": "Failure Message", "name": ""}], True),
            ([{"nodeType": "Attachment", "name": "x", "result": "Expected Failure"}], True),
        ):
            proc = self._retry_with_case_children(children, on_failed_class)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual(self._invocations()[1].count("-only-testing:ConduitUITests/"), 2,
                             "children {!r} must keep the whole selection".format(children))
            self.assertIn("retaining entire selection", proc.stderr)

    def test_lossy_extraction_retains_the_entire_retry_selection(self):
        for extra in (
            {"nodeType": "Test Case", "name": "System Failures", "result": "Failed"},
            {"nodeType": "Runner Failure", "name": "Unattributed", "result": "Failed"},
            {"nodeType": "Test Suite", "name": "System Failures", "result": "Failed", "children": []},
        ):
            doc = json.loads(self._result_doc(["ProfilePickerUITests"]))
            doc["testNodes"][0]["children"][0]["children"].append(extra)
            proc = self._run_step(UI_STEP,
                                  UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                                  STUB_FAIL_FIRST_N=1, STUB_RESULT_DOC=json.dumps(doc))
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual(self._invocations()[1].count("-only-testing:ConduitUITests/"), 2,
                             "unknown/orphan failures may not disappear into a narrowed retry")
            self.assertIn("retaining entire selection", proc.stderr)

    def test_ui_smoke_still_retries_when_no_class_level_line_was_logged(self):
        # The failure can happen before any suite finishes (the app dies at
        # launch). The step must still reach the retry and its diagnostic
        # instead of aborting on grep's non-zero status under `pipefail`.
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=1, STUB_SILENT_FAIL=1)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(self._invocations()), 2, "the retry must still run")
        self.assertEqual(self._invocations()[1].count("-only-testing:ConduitUITests/"), 2)

    def test_ui_smoke_fails_when_the_targeted_retry_also_fails(self):
        proc = self._run_step(UI_STEP,
                              UI_CLASSES="ConnectionSetupUITests,ProfilePickerUITests",
                              STUB_FAIL_FIRST_N=99,
                              STUB_FLAKE_CLASS="ConnectionSetupUITests")
        self.assertNotEqual(proc.returncode, 0,
                            "a failure that survives the retry must fail the job")
        self.assertEqual(len(self._invocations()), 2,
                         "one retry only - never rerun-until-green")
        self.assertIn("failed again on the targeted retry",
                      proc.stdout + proc.stderr)

    def test_ui_smoke_refuses_an_empty_selection(self):
        proc = self._run_step(UI_STEP, UI_CLASSES="")
        self.assertNotEqual(proc.returncode, 0)
        self.assertEqual(self._invocations(), [])
        self.assertIn("refusing to run unfiltered", proc.stdout + proc.stderr)

    # --- the extracted scripts must be the ones the workflow ships ----------

    def test_prepare_step_survives_without_a_ci_lib_environment(self):
        """The prepare step must set ci-lib.sh's LOG_DIR itself.

        `bounded_run` writes through `$LOG_DIR`; with it unset, every probe dies
        on an unbound variable, `wait_for_destination_device` then spins its full
        180s budget and both smoke jobs fail before running a single test - which
        is exactly what the first hosted run of this shape did.
        """
        path = os.path.join(self.tmp, "prepare.sh")
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write("bash scripts/ci-prepare-smoke.sh\n")
        gh_env = os.path.join(self.tmp, "github_env")
        env = self._env(SIMULATOR_NAME="iPhone 17 Pro",
                        DESTINATION_SETTLE_TIMEOUT_S="5")
        env.pop("DESTINATION", None)
        env.pop("LOG_DIR", None)
        env["GITHUB_ENV"] = gh_env
        # The step resolves ci-lib.sh relative to the repo root, and writes its
        # probe logs under ci-lane/ (gitignored); leave the tree as we found it.
        lane_dir = os.path.join(REPO_ROOT, "ci-lane")
        pre_existing = os.path.isdir(lane_dir)
        try:
            proc = subprocess.run([self.bash, path], cwd=REPO_ROOT, env=env,
                                  capture_output=True, text=True)
        finally:
            if not pre_existing:
                shutil.rmtree(lane_dir, ignore_errors=True)
        output = proc.stdout + proc.stderr
        self.assertEqual(proc.returncode, 0, output)
        self.assertNotIn("unbound variable", output)
        with open(gh_env, encoding="utf-8") as fh:
            self.assertIn("DESTINATION=", fh.read(),
                          "the step must export the destination the run steps use")

    def test_extracted_unit_step_reads_its_classes_from_the_plan_output(self):
        for step in (UNIT_STEP, UNIT_SMOKE_STEP):
            script = _step_script(step)
            self.assertIn('"$UNIT_CLASSES"', script, step)
            self.assertIn('-destination "$DESTINATION"', script,
                          "the destination must be the one the prepare step pinned")
            self.assertNotIn("-test-iterations", script, step)
            self.assertNotIn("-retry-tests-on-failure", script,
                             "a genuine assertion must fail the job, not be retried")
        self.assertIn("UNIT_BATCH_SIZE", _step_script(UNIT_STEP))
        self.assertNotIn("smoke-retry-classes.py", _step_script(UNIT_SMOKE_STEP))

    def test_shipped_smoke_selection_matches_the_documented_split(self):
        """The curated file and the plan output must agree, so the workflow's
        unit-csv/ui-csv outputs are the ones this suite exercises."""
        proc = subprocess.run(
            [sys.executable, os.path.join(SCRIPTS_DIR, "plan-tests.py"),
             "smoke", "--repo-root", REPO_ROOT, "--suite",
             os.path.join(SCRIPTS_DIR, "smoke-suite.json"), "--out",
             os.path.join(self.tmp, "smoke.json")],
            capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        with open(os.path.join(self.tmp, "smoke.json"), encoding="utf-8") as fh:
            selection = json.load(fh)
        self.assertEqual(selection["unit_csv"].split(","), selection["unit"])
        self.assertEqual(selection["ui_csv"].split(","), selection["ui"])
        self.assertEqual(selection["unit_csv"].count(",") + 1, len(selection["unit"]))
        # Size is policy, not taste (docs/CI.md): pinned single tests under
        # a cap, so a test added to one of their classes never joins every
        # PR's run. The source contracts and the change's own classes (within
        # changed_budget_s) ride in the same single invocation.
        self.assertLessEqual(len(selection["curated_unit"]), selection["max_unit_tests"])
        self.assertLessEqual(len(selection["ui"]), selection["max_ui_tests"])
        self.assertLessEqual(selection["max_unit_tests"], 70)
        self.assertLessEqual(selection["max_ui_tests"], 4)
        for test in selection["curated_unit"] + selection["ui"]:
            self.assertRegex(test, r"^[A-Za-z_][A-Za-z0-9_]*/test[A-Za-z0-9_]*$")


# A build stub for scripts/ci-build-for-testing.sh: each build invocation is
# numbered; STUB_HANG_RUNS lists the ones that hang past the budget, and
# STUB_HANG_ERROR makes a hanging one print a source error first.
# STUB_FAIL_RUNS lists the ones that fail with an error in each of
# STUB_FAIL_FILES (comma-separated, relative to the checkout).
BUILD_STUB = """#!/usr/bin/env bash
if [ "${1:-}" = "-help" ]; then echo "usage: xcodebuild -skipPackageUpdates"; exit 0; fi
printf 'BUILD|%s\\n' "$*" >> "$STUB_LOG"
count=$(grep -c '^BUILD|' "$STUB_LOG")
case ",${STUB_FAIL_RUNS:-}," in
  *",$count,"*)
    IFS=',' read -r -a failing <<< "$STUB_FAIL_FILES"
    for f in "${failing[@]}"; do echo "$PWD/$f:5:9: error: cannot find 'helper' in scope"; done
    echo "** TEST BUILD FAILED **"
    exit 65 ;;
esac
case ",$STUB_HANG_RUNS," in
  *",$count,"*)
    if [ -n "${STUB_HANG_ERROR:-}" ]; then echo "$PWD/Conduit/App.swift:3:7: error: broken"; fi
    echo "SwiftCompile normal arm64 Compiling App.swift"
    sleep 60
    exit 0 ;;
esac
mkdir -p "$DERIVED_DATA_PATH/Build/Products"
touch "$DERIVED_DATA_PATH/Build/Products/Conduit.xctestrun"
if [ -n "${STUB_BUILD_OUTPUT:-}" ]; then printf '%s\\n' "$STUB_BUILD_OUTPUT"; fi
echo "** TEST BUILD SUCCEEDED **"
"""


class _BuildScriptRun:
    """Runs scripts/ci-build-for-testing.sh against BUILD_STUB."""

    def _run(self, hang_runs, hang_error=False, project_yml=None, checkouts=None,
             fail_runs="", fail_files="", full_tests_spec=None, output=""):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = os.path.join(tmp, "bin")
            os.makedirs(bin_dir)
            stub = os.path.join(bin_dir, "xcodebuild")
            with open(stub, "w") as fh:
                fh.write(BUILD_STUB)
            os.chmod(stub, 0o755)
            xcodegen = os.path.join(bin_dir, "xcodegen")
            with open(xcodegen, "w") as fh:
                fh.write('#!/usr/bin/env bash\nprintf \'XCODEGEN|%s\\n\' "$*" >> "$STUB_LOG"\n')
            os.chmod(xcodegen, 0o755)
            work = os.path.join(tmp, "work")
            os.makedirs(work)
            env = dict(os.environ)
            env.update({
                "PATH": bin_dir + os.pathsep + env.get("PATH", ""),
                "STUB_LOG": os.path.join(tmp, "stub.log"),
                "STUB_HANG_RUNS": hang_runs,
                "STUB_HANG_ERROR": "1" if hang_error else "",
                "STUB_FAIL_RUNS": fail_runs,
                "STUB_FAIL_FILES": fail_files,
                "SMOKE_FULL_TESTS_SPEC": full_tests_spec or "",
                "STUB_BUILD_OUTPUT": output,
                "DERIVED_DATA_PATH": os.path.join(work, "dd"),
                "BUILD_DESTINATION": "generic/platform=iOS Simulator",
                "BUILD_TIMEOUT_SECS": "2",
                "BUILD_RESUME_TIMEOUT_SECS": "3",
                # Never the hosted-only steps (mtime stamping, Xcode defaults,
                # killing build services) on the machine running this suite.
                "GITHUB_ACTIONS": "",
            })
            env.pop("BUILD_AFTER", None)
            if project_yml is not None:
                with open(os.path.join(work, "project.yml"), "w") as fh:
                    fh.write(project_yml)
            for name in checkouts or []:
                os.makedirs(os.path.join(env["DERIVED_DATA_PATH"], "SourcePackages", "checkouts", name))
            proc = subprocess.run(
                ["bash", os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh")],
                cwd=work, env=env, capture_output=True, text=True, timeout=120)
            with open(env["STUB_LOG"]) as fh:
                lines = fh.readlines()
            builds = [line for line in lines if line.startswith("BUILD|")]
            self.generated = [line.strip() for line in lines if line.startswith("XCODEGEN|")]
            stopped = os.path.exists(os.path.join(work, "ci-lane", "build", "build-stopped.log"))
            return proc, builds, stopped


class BuildResumeTests(_BuildScriptRun, unittest.TestCase):
    """A build its budget stopped with no source error goes on once from what
    it compiled (TestFlight 283, 2026-11-25: a slow runner spent the 1500 s
    budget on a healthy build)."""

    def test_a_stopped_build_goes_on_once_and_passes(self):
        proc, builds, stopped = self._run("1")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(builds), 2)
        self.assertTrue(stopped, "the stopped attempt's log is kept beside the new one")
        self.assertIn("Build ran out of its 2s budget", proc.stdout)
        self.assertIn("with 3s more", proc.stdout)
        self.assertIn("(clean, resumed)", proc.stdout)

    def test_a_build_stopped_twice_fails(self):
        proc, builds, _ = self._run("1,2")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(len(builds), 2, "only one more run")

    def test_a_stopped_build_with_a_source_error_is_not_resumed(self):
        proc, builds, stopped = self._run("1", hang_error=True)
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(len(builds), 1)
        self.assertFalse(stopped)
        self.assertIn("error file=Conduit/App.swift,line=3,col=7::broken", proc.stdout)


class SelectedTestsFallbackTests(_BuildScriptRun, unittest.TestCase):
    """A PR's Smoke builds only its selected tests' files
    (smoke-test-sources.py). A build that failed in test files alone is built
    again with every test, since the selection may have missed a helper."""

    def test_an_error_only_in_tests_builds_every_test(self):
        proc, builds, _ = self._run("", fail_runs="1", full_tests_spec="project.yml",
                                    fail_files="ConduitTests/ATests.swift,ConduitTests/Sub/BTests.swift")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(builds), 2)
        self.assertEqual(self.generated, ["XCODEGEN|generate --spec project.yml"])
        self.assertIn("title=Building every test", proc.stdout)
        self.assertIn("(clean, every test)", proc.stdout)

    def test_an_error_in_the_app_stands(self):
        proc, builds, _ = self._run("", fail_runs="1", full_tests_spec="project.yml",
                                    fail_files="ConduitTests/ATests.swift,Conduit/App.swift")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(len(builds), 1)
        self.assertEqual(self.generated, [])

    def test_without_a_full_spec_a_test_error_stands(self):
        # Pushes and the nightly build every test already.
        proc, builds, _ = self._run("", fail_runs="1", fail_files="ConduitTests/ATests.swift")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(len(builds), 1)
        self.assertEqual(self.generated, [])

    def test_a_test_error_with_every_test_fails_once_more_and_stops(self):
        proc, builds, _ = self._run("", fail_runs="1,2", full_tests_spec="project.yml",
                                    fail_files="ConduitTests/ATests.swift")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(len(builds), 2)
        self.assertIn("error file=ConduitTests/ATests.swift,line=5,col=9", proc.stdout)


def compiled_log(count):
    """A build log in which Conduit compiled COUNT files, all sent by one
    changed name (one with a % in it, which a notice must escape)."""
    src = "/w/Conduit"
    lines = [f"remark: Incremental compilation: Traced: interface of top-level name '100%' in {src}/Root.swift"
             f" -> implementation of source file from F{i}.swiftdeps in {src}/F{i}.swift" for i in range(count)]
    lines += [f"SwiftCompile normal arm64 {src}/F{i}.swift (in target 'Conduit' from project 'Conduit')"
              for i in range(count)]
    return "\n".join(lines)


class RebuildCausesNoticeTests(_BuildScriptRun, unittest.TestCase):
    """A build that compiled 50+ files in a target posts what made it
    recompile (ci-build-rebuild-causes.py); a smaller one only logs it."""

    def test_fifty_files_post_the_notice(self):
        proc, _, _ = self._run("", output=compiled_log(50))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("::group::what made this build recompile", proc.stdout)
        self.assertIn("what made it recompile (50 Conduit)::", proc.stdout)
        self.assertIn("Root.swift, 100%25: 50", proc.stdout)

    def test_fewer_files_only_log_it(self):
        proc, _, _ = self._run("", output=compiled_log(49))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("::group::what made this build recompile", proc.stdout)
        self.assertNotIn("what made it recompile (", proc.stdout)


PINNED_PACKAGES = """name: Conduit
packages:
  # A comment inside the list.
  WebRTC:
    url: https://github.com/stasel/WebRTC
    exactVersion: 153.0.0
  SwiftMath:
    url: https://github.com/mgriebling/SwiftMath.git
    exactVersion: 1.7.3
targets:
  Conduit:
    sources:
      - path: Conduit
        url: not-a-package
"""


class RestoredPackagesTests(_BuildScriptRun, unittest.TestCase):
    """-skipPackageUpdates only when the restored DerivedData holds a checkout
    of every package project.yml pins: with SwiftMath new on 2026-11-30
    (#3580), a cache holding only WebRTC must let the build fetch it."""

    def test_every_pinned_package_restored_skips_updates(self):
        proc, builds, _ = self._run("", project_yml=PINNED_PACKAGES,
                                    checkouts=["WebRTC", "swiftmath"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("-skipPackageUpdates", builds[0])

    def test_a_pinned_package_missing_from_the_cache_is_fetched(self):
        proc, builds, _ = self._run("", project_yml=PINNED_PACKAGES, checkouts=["WebRTC"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("-skipPackageUpdates", builds[0])

    def test_the_driver_says_why_it_queued_each_file(self):
        # ci-build-rebuild-causes.py reads these remarks.
        proc, builds, _ = self._run("")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("OTHER_SWIFT_FLAGS=$(inherited) -driver-show-incremental", builds[0])

    def test_no_restored_checkouts_never_skips(self):
        proc, builds, _ = self._run("", project_yml=PINNED_PACKAGES)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("-skipPackageUpdates", builds[0])


if __name__ == "__main__":
    unittest.main()
