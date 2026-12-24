"""scripts/ci-recover-lost-runtime.sh: which failed test invocations it
recovers, and the new device it makes when the job's own device vanished
(issue 3687). A fake `xcrun` on PATH stands in for simctl; no simulator,
no real Xcode."""

import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest

from _util import SCRIPTS_DIR

SCRIPT = os.path.join(SCRIPTS_DIR, "ci-recover-lost-runtime.sh")
OWN = "E9A4AE21-D50D-471B-A586-FA9961A8E36C"
NEW = "11111111-2222-3333-4444-555555555555"

RUNTIMES = {
    "runtimes": [
        {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "version": "27.0",
         "isAvailable": True, "bundlePath": "/nonexistent/27.0",
         "supportedDeviceTypes": [{"name": "iPhone 18 Pro"}]},
        {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "version": "27.2",
         "isAvailable": False, "bundlePath": "/nonexistent/27.2",
         "supportedDeviceTypes": [{"name": "iPhone 18 Pro"}]},
        {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-4", "version": "26.4",
         "isAvailable": True, "bundlePath": "/nonexistent/26.4",
         "supportedDeviceTypes": [{"name": "iPhone 17 Pro"}]},
    ]
}

FAKE_XCRUN = """#!/usr/bin/env bash
echo "$*" >> "$FAKE_XCRUN_CALLS"
case "$1 $2" in
  "simctl list") cat "$FAKE_RUNTIMES" ;;
  "simctl create") echo "%s" ;;
esac
exit 0
""" % NEW

VANISHED = (
    "xcodebuild: error: Unable to find a device matching the provided destination specifier:\n"
    "    { platform:iOS Simulator, arch:arm64, id:%s }\n"
)


@unittest.skipUnless(os.name == "posix" and shutil.which("bash") and shutil.which("jq"),
                     "bash and jq are required to run the recovery script")
class LostRuntimeRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.work, True)
        bin_dir = os.path.join(self.work, "bin")
        os.mkdir(bin_dir)
        xcrun = os.path.join(bin_dir, "xcrun")
        with open(xcrun, "w") as f:
            f.write(FAKE_XCRUN)
        os.chmod(xcrun, 0o755)
        self.runtimes = os.path.join(self.work, "runtimes.json")
        with open(self.runtimes, "w") as f:
            json.dump(RUNTIMES, f)
        self.calls = os.path.join(self.work, "calls.txt")
        open(self.calls, "w").close()
        self.destination_file = os.path.join(self.work, "destination.env")
        self.github_env = os.path.join(self.work, "github.env")
        open(self.github_env, "w").close()
        self.env = dict(
            os.environ,
            PATH=bin_dir + os.pathsep + os.environ.get("PATH", ""),
            FAKE_XCRUN_CALLS=self.calls,
            FAKE_RUNTIMES=self.runtimes,
            LOST_RUNTIME_DESTINATION_FILE=self.destination_file,
            GITHUB_ENV=self.github_env,
            LOG_DIR=os.path.join(self.work, "logs"),
            RUNNER_TEMP=self.work,
            GATE_SLEEP_SCALE="0",
            SIMULATOR_LAUNCHD_ROOT=self.work,
            SIMULATOR_NAME="iPhone 18 Pro",
            SIMULATOR_UDID=OWN,
        )
        self.env.pop("GITHUB_STEP_SUMMARY", None)

    def run_script(self, log_text, **env):
        log = os.path.join(self.work, "xcodebuild.log")
        with open(log, "w") as f:
            f.write(log_text)
        merged = dict(self.env, **env)
        return subprocess.run(["bash", SCRIPT, log], env=merged, capture_output=True,
                              text=True, timeout=120)

    def read(self, path):
        with open(path) as f:
            return f.read()

    def test_a_vanished_own_device_is_made_again_on_an_installed_runtime(self):
        proc = self.run_script(VANISHED % OWN)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        calls = self.read(self.calls)
        self.assertIn("simctl create iPhone 18 Pro iPhone 18 Pro com.apple.CoreSimulator.SimRuntime.iOS-27-0", calls,
                      "the newest available runtime that takes the type, not the lost 27.2")
        self.assertIn("simctl boot %s" % NEW, calls)
        with open(os.path.join(self.work, "com.apple.CoreSimulator.SimDevice.%s" % NEW, "disabled.plist"), "rb") as f:
            self.assertTrue(plistlib.load(f)["com.apple.apsd"], "a new device starts with its push service on")
        taken = subprocess.run(
            ["bash", "-c", '. "$1"; printf "%s\\n%s" "$DESTINATION" "$SIMULATOR_UDID"', "_", self.destination_file],
            capture_output=True, text=True,
        ).stdout.splitlines()
        self.assertEqual(taken, ["platform=iOS Simulator,id=%s,arch=arm64" % NEW, NEW])
        self.assertIn("SIMULATOR_UDID=%s" % NEW, self.read(self.github_env))

    def test_another_devices_specifier_or_a_test_already_run_is_not_recovered(self):
        self.assertEqual(self.run_script(VANISHED % NEW).returncode, 1, "not the job's own device")
        started = VANISHED % OWN + "Test Case '-[ConduitUITests.A testB]' started.\n"
        self.assertEqual(self.run_script(started).returncode, 1, "a test already ran")
        self.assertEqual(self.run_script(VANISHED % OWN, SIMULATOR_UDID="").returncode, 1, "no device of its own")
        self.assertEqual(self.run_script("** TEST FAILED **\n").returncode, 1)
        self.assertNotIn("simctl create", self.read(self.calls))

    def test_a_lost_runtime_reboots_the_same_device(self):
        proc = self.run_script("The iOS 27.2 simulator runtime is not available.\n")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        calls = self.read(self.calls)
        self.assertNotIn("simctl create", calls)
        self.assertIn("simctl boot %s" % OWN, calls)
        self.assertEqual(self.read(self.destination_file), "", "no new destination to take up")


if __name__ == "__main__":
    unittest.main()
