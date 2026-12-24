"""Hosted-only preparation, retry selection, and discovery regressions."""
import json
import os
import plistlib
import shutil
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

    def test_a_simulator_whose_services_cannot_be_turned_off_is_still_prepared(self):
        self._assert_preparation(services_file="unreadable")

    def test_a_service_already_turned_off_stays_off(self):
        self._assert_preparation(services_file="another service")

    def _assert_preparation(self, clipboard_exit=0, forbid_post_boot=False,
                            cache_failure=False, summary_failure=False, delayed_inventory=False, existing_pin=False,
                            services_file=None):
        self.assertTrue(os.path.isfile(os.path.join(SCRIPTS_DIR, "ci-prepare-smoke.sh")))
        with tempfile.TemporaryDirectory() as tmp:
            bindir = os.path.join(tmp, "bin")
            os.mkdir(bindir)
            calls = os.path.join(tmp, "calls")
            services = os.path.join(tmp, "com.apple.CoreSimulator.SimDevice.PINNED", "disabled.plist")
            if services_file:
                os.mkdir(os.path.dirname(services))
                with open(services, "wb") as fh:
                    fh.write(plistlib.dumps({"com.example.other": True})
                             if services_file == "another service" else b"not a plist")
            inventory = {"devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
                    {"name": "iPhone 17 Pro", "udid": "PINNED", "isAvailable": True}],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
                    {"name": "iPhone 17 Pro", "udid": "OTHER", "isAvailable": True}]}}
            for name, body in {
                "defaults": 'echo "clipboard|$*" >> "$CALLS"\nexit ' + str(clipboard_exit),
                "xcrun": 'echo "xcrun|$*" >> "$CALLS"\n'
                         'if [ "$*" = "simctl boot PINNED" ]; then touch "$BOOTED"; cp "$SERVICES" "$AT_BOOT"; fi\n'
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
                       SIMULATOR_LAUNCHD_ROOT=tmp, SERVICES=services, AT_BOOT=os.path.join(tmp, "at_boot"),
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
            # The simulator's launchd reads the file as it starts, and a
            # `simctl spawn` during the boot hangs for minutes instead.
            self.assertFalse(any("simctl spawn" in op for op in operations))
            warned = "::warning::could not turn off the simulator's unused services" in proc.stdout
            self.assertEqual(warned, services_file == "unreadable", proc.stdout + proc.stderr)
            if not warned:
                with open(env["AT_BOOT"], "rb") as fh:
                    off = plistlib.load(fh)
                self.assertEqual("com.example.other" in off, services_file == "another service")
                self.assertEqual({off.get(name) for name in ("com.apple.apsd", "com.apple.chronod")}, {True})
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


class HostedBuildTests(unittest.TestCase):
    """scripts/ci-hosted-build.sh builds, and only then boots the simulator:
    beside a booted one the same build took twice as long, and PRs that ran
    GuestAccessTests outran their budget (2026-12-20 to 12-23)."""

    def _run(self, build_rc=0, prepare_rc=0, smoke_boot=None):
        with tempfile.TemporaryDirectory() as tmp:
            scripts = os.path.join(tmp, "scripts")
            work = os.path.join(tmp, "work")
            os.mkdir(scripts)
            os.mkdir(work)
            shutil.copy(os.path.join(SCRIPTS_DIR, "ci-hosted-build.sh"), scripts)
            # Each stub writes a line as it starts and as it ends, so one
            # running beside another would show.
            for name, rc, body in (
                    ("ci-build-for-testing", build_rc,
                     'mkdir -p "$DERIVED_DATA_PATH/Build/Products"\n'
                     'touch "$DERIVED_DATA_PATH/Build/Products/Conduit.xctestrun"\n'),
                    ("ci-prepare-smoke", prepare_rc, 'echo "DESTINATION=pinned" >> "$GITHUB_ENV"\n'),
                    ("ci-confirm-boot", 0, "")):
                with open(os.path.join(scripts, name + ".sh"), "w") as fh:
                    fh.write(f'#!/bin/bash\necho "{name} starts" >> "$CALLS"\nsleep 0.1\n{body}'
                             f'echo "{name} ends" >> "$CALLS"\nexit {rc}\n')
            calls = os.path.join(tmp, "calls")
            exported = os.path.join(tmp, "github_env")
            env = dict(os.environ, CALLS=calls, GITHUB_ENV=exported,
                       DERIVED_DATA_PATH=os.path.join(work, "dd"))
            env.pop("SMOKE_BOOT", None)
            if smoke_boot is not None:
                env["SMOKE_BOOT"] = smoke_boot
            proc = subprocess.run(["bash", os.path.join(scripts, "ci-hosted-build.sh")],
                                  cwd=work, env=env, capture_output=True, text=True, timeout=20)
            with open(calls) as fh:
                order = fh.read().splitlines()
            env_file = ""
            if os.path.exists(exported):
                with open(exported) as fh:
                    env_file = fh.read()
            return proc, order, env_file

    def test_the_simulator_boots_only_after_the_build(self):
        proc, order, exported = self._run()
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(order, ["ci-build-for-testing starts", "ci-build-for-testing ends",
                                 "ci-prepare-smoke starts", "ci-prepare-smoke ends",
                                 "ci-confirm-boot starts", "ci-confirm-boot ends"])
        self.assertIn("DESTINATION=pinned\n", exported)
        self.assertRegex(exported, r"XCRUN_FILE=.*Conduit\.xctestrun\n")
        self.assertRegex(proc.stdout, r"title=Build done after \d+s - simulator ready \d+s later::")

    def test_a_run_without_tests_boots_nothing(self):
        proc, order, _ = self._run(smoke_boot="0")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(order, ["ci-build-for-testing starts", "ci-build-for-testing ends"])
        self.assertIn("no simulator booted", proc.stdout)

    def test_a_failed_build_fails_the_step_and_boots_nothing(self):
        for smoke_boot in (None, "0"):
            with self.subTest(smoke_boot=smoke_boot):
                proc, order, exported = self._run(build_rc=65, smoke_boot=smoke_boot)
                self.assertEqual(proc.returncode, 65)
                self.assertEqual(order, ["ci-build-for-testing starts", "ci-build-for-testing ends"])
                self.assertIn("::error::build-for-testing failed (exit 65)", proc.stdout)
                self.assertNotIn("XCRUN_FILE", exported)

    def test_a_failed_preparation_fails_the_step(self):
        proc, _, exported = self._run(prepare_rc=3)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("::error::simulator preparation failed (exit 3)", proc.stdout)
        self.assertNotIn("XCRUN_FILE", exported)
