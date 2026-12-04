"""Hosted-only preparation, retry selection, and discovery regressions."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

from _util import SCRIPTS_DIR, load_module


class RetrySelectionTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(os.path.isfile(os.path.join(SCRIPTS_DIR, "smoke-retry-classes.py")))
        self.retry = load_module("smoke_retry", "smoke-retry-classes.py")
        self.selected = ["ConnectionSetupUITests", "ProfilePickerUITests"]
        self.detail = {"attempts": [
            {"class": "ConnectionSetupUITests", "final": "Passed"},
            {"class": "ProfilePickerUITests", "final": "Failed"}],
            "failures": [{"class": "ProfilePickerUITests", "test": "testPhoto()"}]}

    def test_retry_only_failed_selected_class(self):
        self.assertEqual(self.retry.retry_classes(self.detail, self.selected),
                         ["ProfilePickerUITests"])

    def test_retry_multiple_failed_classes_in_selection_order(self):
        self.detail["attempts"][0]["final"] = "Failed"
        self.detail["failures"].append({"class": "ConnectionSetupUITests"})
        self.assertEqual(self.retry.retry_classes(self.detail, self.selected), self.selected)

    def test_pinned_tests_retry_only_the_failed_test(self):
        selected = ["ProfilePickerUITests/testReorderArrowMovesTheProfileLater",
                    "ProfilePickerUITests/testTappingTheCardBodyInvokesSelection",
                    "ConnectionSetupUITests/testWizardAdvancesThroughQuestionsToTailscaleBranchAndBack"]
        detail = {"attempts": [
            {"class": "ProfilePickerUITests", "test": "testReorderArrowMovesTheProfileLater()",
             "final": "Passed"},
            {"class": "ProfilePickerUITests", "test": "testTappingTheCardBodyInvokesSelection()",
             "final": "Failed"},
            {"class": "ConnectionSetupUITests",
             "test": "testWizardAdvancesThroughQuestionsToTailscaleBranchAndBack()",
             "final": "Passed"}],
            "failures": [{"class": "ProfilePickerUITests",
                          "test": "testTappingTheCardBodyInvokesSelection()"}]}
        self.assertEqual(self.retry.retry_classes(detail, selected), [selected[1]])
        # A pinned test that produced no result cannot narrow the retry.
        detail["attempts"].pop(0)
        with self.assertRaises(ValueError):
            self.retry.retry_classes(detail, selected)

    def _raw_result(self, children, result="Failed"):
        # Real xcresulttool assertion failures carry diagnostic children on
        # the Test Case, rather than another test attempt or an orphan failure.
        return {"testNodes": [{"nodeType": "Test Plan", "children": [
            {"nodeType": "Test Bundle", "name": "ConduitUITests", "children": [
                {"nodeType": "Test Suite", "name": cls, "children": [
                    {"nodeType": "Test Case", "name": "testFixture()",
                     "result": result if cls == "ProfilePickerUITests" else "Passed",
                     "children": children if cls == "ProfilePickerUITests" else []}]}
                for cls in self.selected]}]}]}

    def test_assertion_failure_metadata_preserves_failed_class_attribution(self):
        doc = self._raw_result([
            {"nodeType": "Failure Message", "name": "XCTAssertTrue failed",
             "sourceLocation": {"filePath": "ProfilePickerUITests.swift", "lineNumber": 115}},
            {"nodeType": "Failure Message", "name": "The photo picker must appear."}])
        detail = self.retry.extract_for_retry(doc, "initial.xcresult")
        self.assertEqual(detail["counts"]["cases"], 2)
        self.assertEqual(self.retry.retry_classes(detail, self.selected), ["ProfilePickerUITests"])

    def test_unknown_or_nested_case_children_cannot_narrow_retry(self):
        for children, result in (
            ([{"nodeType": "Test Case", "name": "testHidden()", "result": "Failed"}], "Failed"),
            ([{"nodeType": "Future Diagnostic", "name": "unknown"}], "Failed"),
            ([{"nodeType": "Failure Message", "name": "assertion", "children": [
                {"nodeType": "Test Case", "name": "testHidden()", "result": "Failed"}]}], "Failed"),
            ([{"nodeType": "Failure Message", "name": "assertion"}], "Passed"),
        ):
            with self.subTest(children=children, result=result), self.assertRaises(ValueError):
                self.retry.extract_for_retry(self._raw_result(children, result), "initial.xcresult")

    def test_incomplete_unknown_or_synthetic_results_cannot_narrow_retry(self):
        for mutate in (
            lambda d: d["attempts"].pop(0),
            lambda d: d["attempts"][0].update(final="Unknown"),
            lambda d: d["failures"].append({"class": "System Failures"}),
            lambda d: d.update(failures=[]),
        ):
            detail = json.loads(json.dumps(self.detail))
            mutate(detail)
            with self.assertRaises(ValueError):
                self.retry.retry_classes(detail, self.selected)

    def test_unreadable_bundle_falls_back_to_entire_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = os.path.join(tmp, "retry.json")
            proc = subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "smoke-retry-classes.py"),
                                   "--classes", ",".join(self.selected), "--xcresult",
                                   os.path.join(tmp, "missing.xcresult"), "--out", evidence],
                                  capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(proc.stdout.strip(), ",".join(self.selected))
            with open(evidence) as fh:
                doc = json.load(fh)
            self.assertTrue(doc["fallback"])
            self.assertEqual(doc["retry_classes"], self.selected)


class SelfTestRunnerTests(unittest.TestCase):
    def _run(self, tests_dir):
        return subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "ci-self-test.py"),
                               "--tests-dir", tests_dir], capture_output=True, text=True)

    def test_a_failure_has_nonzero_exit_and_does_not_hide_other_tests(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "test_fixture.py"), "w") as fh:
                fh.write("import unittest\nclass Fixture(unittest.TestCase):\n"
                         " def test_red(self): self.fail('fixture assertion')\n"
                         " def test_green(self): pass\n")
            proc = self._run(tmp)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("Ran 2 tests", proc.stderr)
            self.assertIn("fixture assertion", proc.stderr)

    def test_an_import_error_fails_instead_of_dropping_the_module(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "test_broken.py"), "w") as fh:
                fh.write("import no_such_module_for_self_test\n")
            self.assertNotEqual(self._run(tmp).returncode, 0)

    def test_an_empty_discovery_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertNotEqual(self._run(tmp).returncode, 0)


@unittest.skipUnless(os.name == "posix", "requires POSIX shell execution")
class HostedPreparationTests(unittest.TestCase):
    def test_preparation_pins_identity_and_records_each_phase(self):
        self._assert_preparation()

    def test_clipboard_failure_warns_and_still_prepares_the_simulator(self):
        self._assert_preparation(clipboard_exit=1)

    def test_runtime_reporting_never_queries_after_boot(self):
        self._assert_preparation(forbid_post_boot=True)

    def test_failed_inventory_cache_does_not_change_the_destination(self):
        self._assert_preparation(cache_failure=True)

    def test_summary_failure_does_not_fail_prepared_destination(self):
        self._assert_preparation(summary_failure=True)

    def test_delayed_inventory_keeps_destination_wait_and_runtime_identity(self):
        self._assert_preparation(delayed_inventory=True)

    def test_existing_pin_does_not_trigger_reporting_lookup_or_reuse_stale_metadata(self):
        self._assert_preparation(existing_pin=True)

    def _assert_preparation(self, clipboard_exit=0, forbid_post_boot=False,
                            cache_failure=False, summary_failure=False, delayed_inventory=False, existing_pin=False):
        self.assertTrue(os.path.isfile(os.path.join(SCRIPTS_DIR, "ci-prepare-smoke.sh")))
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.mkdir(bindir)
            calls = os.path.join(tmp, "calls")
            inventory = {"devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
                    {"name": "iPhone 17 Pro", "udid": "PINNED", "isAvailable": True}],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
                    {"name": "iPhone 17 Pro", "udid": "OTHER", "isAvailable": True}]}}
            for name, body in {
                "defaults": 'echo "clipboard|$*" >> "$CALLS"\nexit ' + str(clipboard_exit),
                "xcrun": 'echo "xcrun|$*" >> "$CALLS"\n'
                         'if [ "$*" = "simctl boot PINNED" ]; then touch "$BOOTED"; fi\n'
                         'if [ "$*" = "simctl list devices available -j" ]; then\n'
                         'if [ "$FORBID_POST_BOOT" = 1 ] && [ -f "$BOOTED" ]; then exit 42; fi\n'
                         'if [ "$DELAYED_INVENTORY" = 1 ] && [ ! -f "$FIRST_LOOKUP" ]; then\n'
                         'touch "$FIRST_LOOKUP"; echo \'{"devices":{}}\'; exit 0; fi\n'
                         'if [ "$CACHE_FAILURE" = 1 ] && [ -n "${SIMULATOR_INVENTORY_CACHE:-}" ]; then\n'
                         'if [ -f "$SIMULATOR_INVENTORY_CACHE" ]; then\n'
                         'rm -f "$SIMULATOR_INVENTORY_CACHE"; mkdir "$SIMULATOR_INVENTORY_CACHE"; fi; fi\n'
                         "cat <<'JSON'\n" + json.dumps(inventory) + "\nJSON\nfi",
                "sleep": 'if [ "$1" = 10 ]; then exit 0; fi\n/bin/sleep "$@"',
            }.items():
                path = os.path.join(bindir, name)
                with open(path, "w") as fh:
                    fh.write("#!/bin/bash\n" + body + "\n")
                os.chmod(path, 0o755)
            env = dict(os.environ, PATH=bindir + os.pathsep + os.environ["PATH"],
                       CALLS=calls, SIMULATOR_NAME="iPhone 17 Pro", GATE_SLEEP_SCALE="0",
                       GITHUB_ENV=os.path.join(tmp, "env"),
                       GITHUB_STEP_SUMMARY=os.path.join(tmp, "summary"),
                       LOG_DIR=os.path.join(tmp, "logs"), BOOTED=os.path.join(tmp, "booted"),
                       FIRST_LOOKUP=os.path.join(tmp, "first_lookup"),
                       FORBID_POST_BOOT=str(int(forbid_post_boot)),
                       CACHE_FAILURE=str(int(cache_failure)), DELAYED_INVENTORY=str(int(delayed_inventory)))
            env.pop("SIMULATOR_UDID", None)
            env.pop("SIMULATOR_INVENTORY_CACHE", None)
            if existing_pin:
                env["SIMULATOR_UDID"] = "PINNED"
                os.mkdir(env["LOG_DIR"])
                with open(os.path.join(env["LOG_DIR"], "devices.json"), "w") as fh:
                    json.dump({"devices": {"STALE-RUNTIME": [{"udid": "PINNED"}]}}, fh)
            if summary_failure:
                os.mkdir(env["GITHUB_STEP_SUMMARY"])
            proc = subprocess.run(["bash", os.path.join(SCRIPTS_DIR, "ci-prepare-smoke.sh")],
                                  env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            if clipboard_exit:
                self.assertIn("::warning::could not disable pasteboard sync", proc.stdout)
            if cache_failure:
                self.assertIn("::warning::simulator inventory cache unavailable", proc.stderr)
            with open(calls) as fh:
                operations = fh.read().splitlines()
            self.assertTrue(operations[0].startswith("clipboard|"), operations)
            self.assertIn("xcrun|simctl shutdown PINNED", operations)
            self.assertIn("xcrun|simctl boot PINNED", operations)
            self.assertIn("xcrun|simctl bootstatus PINNED -b", operations)
            self.assertFalse(any("OTHER" in op or "erase" in op for op in operations))
            boot_index = operations.index("xcrun|simctl boot PINNED")
            self.assertFalse(any("simctl list devices" in op for op in operations[boot_index:]),
                             "diagnostic reporting must not add a post-boot inventory probe")
            if delayed_inventory:
                self.assertGreaterEqual(operations.count("xcrun|simctl list devices available -j"), 3)
            if existing_pin:
                self.assertFalse(any("simctl list devices" in op for op in operations))
            with open(env["GITHUB_ENV"]) as fh:
                self.assertIn("DESTINATION=platform=iOS Simulator,id=PINNED,arch=arm64", fh.read())
            with open(os.path.join(env["LOG_DIR"], "preparation.json")) as fh:
                doc = json.load(fh)
            self.assertEqual(doc["udid"], "PINNED")
            self.assertEqual(doc["runtime"], "unknown" if cache_failure or existing_pin else "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
            self.assertEqual(set(doc["seconds"]), {"lookup", "shutdown", "boot", "boot_readiness"})
            if summary_failure:
                self.assertIn("::warning::simulator preparation reporting unavailable", proc.stdout)
            else:
                with open(env["GITHUB_STEP_SUMMARY"]) as fh:
                    self.assertIn("PINNED", fh.read())


@unittest.skipUnless(os.name == "posix", "requires POSIX shell execution")
class ConfirmBootTests(unittest.TestCase):
    """scripts/ci-confirm-boot.sh: a boot the preparation couldn't confirm
    gets a second wait, then a reboot, before the tests (2026-12-03 Nightly)."""

    def _run(self, confirmed, bootstatus_results, udid="PINNED"):
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.mkdir(bindir)
            calls = os.path.join(tmp, "calls")
            results = os.path.join(tmp, "results")
            with open(results, "w") as fh:
                fh.write("".join("%d\n" % r for r in bootstatus_results))
            with open(os.path.join(bindir, "xcrun"), "w") as fh:
                fh.write('#!/bin/bash\necho "$*" >> "$CALLS"\n'
                         'case "$*" in *bootstatus*)\n'
                         'rc=$(head -n 1 "$RESULTS"); sed -i.bak 1d "$RESULTS"; exit "${rc:-0}";;\n'
                         'esac\nexit 0\n')
            os.chmod(os.path.join(bindir, "xcrun"), 0o755)
            log_dir = os.path.join(tmp, "logs")
            os.mkdir(log_dir)
            prep = os.path.join(log_dir, "preparation.json")
            with open(prep, "w") as fh:
                json.dump({"udid": udid, "boot_confirmed": confirmed}, fh)
            env = dict(os.environ, PATH=bindir + os.pathsep + os.environ["PATH"],
                       CALLS=calls, RESULTS=results, LOG_DIR=log_dir, GATE_SLEEP_SCALE="0",
                       GITHUB_STEP_SUMMARY=os.path.join(tmp, "summary"))
            proc = subprocess.run(["bash", os.path.join(SCRIPTS_DIR, "ci-confirm-boot.sh")],
                                  env=env, capture_output=True, text=True, timeout=20)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            ops = open(calls).read().splitlines() if os.path.exists(calls) else []
            with open(prep) as fh:
                doc = json.load(fh)
            return ops, doc, proc.stdout

    def test_a_confirmed_boot_touches_nothing(self):
        ops, doc, _ = self._run(True, [])
        self.assertEqual(ops, [])
        self.assertNotIn("after_build", doc)

    def test_an_unconfirmed_boot_waits_again_first(self):
        ops, doc, out = self._run(False, [0])
        self.assertEqual(ops, ["simctl bootstatus PINNED -b"])
        self.assertEqual(doc["after_build"], "confirmed on a second wait")
        self.assertIn("Simulator boot confirmed after the build", out)

    def test_a_second_miss_reboots_the_own_device_only(self):
        ops, doc, _ = self._run(False, [1, 0])
        self.assertEqual(ops, ["simctl bootstatus PINNED -b", "simctl shutdown PINNED",
                               "simctl boot PINNED", "simctl bootstatus PINNED -b"])
        self.assertEqual(doc["after_build"], "confirmed after a reboot")
        self.assertFalse(any("erase" in op or "all" in op.split() for op in ops))

    def test_a_device_that_never_confirms_is_left_to_xcodebuild(self):
        ops, doc, out = self._run(False, [1, 1])
        self.assertEqual(len(ops), 4)
        self.assertEqual(doc["after_build"], "unconfirmed after a reboot")
        self.assertIn("letting xcodebuild boot the destination itself", out)

    def test_no_udid_means_no_simctl_call(self):
        ops, _, _ = self._run(False, [], udid=None)
        self.assertEqual(ops, [])

    def test_the_hosted_build_confirms_the_boot_after_building(self):
        with open(os.path.join(SCRIPTS_DIR, "ci-hosted-build.sh")) as fh:
            build = fh.read()
        self.assertLess(build.index('wait "$prepare_pid"'), build.index("ci-confirm-boot.sh"))
        self.assertLess(build.index("ci-confirm-boot.sh"), build.index("XCRUN_FILE="))
