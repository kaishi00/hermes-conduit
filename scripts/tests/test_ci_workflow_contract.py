"""Contract tests: the hosted workflow must invoke the tooling CLIs correctly.

These tests pin the workflow/script interface so it cannot silently diverge
again (e.g. passing observation files positionally when the script requires
--observations).

CI v5 shape (docs/CI.md): GitHub-hosted CI is the merge gate, and it is light.
A PR or a push runs the cheap Linux validation and ONE macOS `smoke` job
that compiles the full app (incrementally from main's latest build) and the
selected test files, with no simulator and no tests. The scheduled run on main
(every 3 hours, or dispatched) boots the simulator and runs the pinned unit
and UI smoke tests (scripts/smoke-suite.json), GuestAccessTests and every
merge's changed classes since the last scheduled run that passed.
nightly.yml runs every other unit class in balanced shards
(scripts/hosted-suite.json), the timing families with repeats and the complete
UI suite. There is NO lane matrix, NO timing-history job and NO native flake
retry that would re-run a genuine assertion until it agrees.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

from _util import SCRIPTS_DIR

REPO_ROOT = os.path.dirname(SCRIPTS_DIR)
WORKFLOW = os.path.join(REPO_ROOT, ".github", "workflows", "ci.yml")
NIGHTLY = os.path.join(REPO_ROOT, ".github", "workflows", "nightly.yml")
SCREENSHOTS = os.path.join(REPO_ROOT, ".github", "workflows", "app-store-screenshots.yml")
SMOKE_SUITE = os.path.join(SCRIPTS_DIR, "smoke-suite.json")

CACHE_PATH = ("          path: |\n"
              "            ci-derived-data\n"
              "            !ci-derived-data/Logs\n")


def _read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def _job_text(path, job_key):
    """Extract one job's text block (stdlib-only YAML slicing). Job keys sit
    at exactly two spaces of indentation; their bodies are deeper."""
    lines = _read(path).splitlines()
    start = None
    for i, line in enumerate(lines):
        if line.startswith("  ") and line.strip() == "{0}:".format(job_key):
            start = i
            break
    if start is None:
        raise AssertionError("job {0!r} not found in {1}".format(
            job_key, os.path.basename(path)))
    out = [lines[start]]
    for line in lines[start + 1:]:
        if line.startswith("  ") and line[2:3] not in ("", " ", "\t"):
            break  # next sibling job key
        out.append(line)
    return "\n".join(out)


def _step_text(job_text, step_name):
    """One step's text block inside a job block: from its `- name:` line to
    the next step."""
    lines = job_text.splitlines()
    start = None
    for i, line in enumerate(lines):
        if line.strip() == "- name: " + step_name:
            start = i
            break
    if start is None:
        raise AssertionError("step {0!r} not found".format(step_name))
    indent = len(lines[start]) - len(lines[start].lstrip(" "))
    out = [lines[start]]
    for line in lines[start + 1:]:
        if line.strip() and len(line) - len(line.lstrip(" ")) <= indent:
            break
        out.append(line)
    return "\n".join(out)


def _job_keys(path):
    """The workflow's job keys, in file order."""
    lines = _read(path).splitlines()
    start = lines.index("jobs:")
    return [line.strip()[:-1] for line in lines[start + 1:]
            if re.match(r"^  [A-Za-z0-9_-]+:$", line)]


def _assert_cache_round_trip(tc, text, saver, label, keys_script=False):
    """A job restores the newest DerivedData it can reach before building and
    saves its own only after a successful build, with the same path list (a
    different list is a different cache). The full-app cache takes its keys
    from ci-build-cache-keys.py (keys_script); the slim one keeps its prefix."""
    tc.assertIn("uses: actions/cache/restore@v5", text, label)
    tc.assertIn("uses: actions/cache/save@v5", text, label)
    tc.assertLess(text.index("actions/cache/restore@v5"),
                  text.index("bash scripts/ci-hosted-build.sh"), label)
    tc.assertLess(text.index("bash scripts/ci-hosted-build.sh"),
                  text.index("actions/cache/save@v5"), label)
    tc.assertIn("id: build", text, label)
    tc.assertIn("steps.build.outcome == 'success'", text, label)
    tc.assertIn("steps.cache.outputs.cache-hit != 'true'", text, label)
    tc.assertNotIn("head_ref", text, f"{label}: the cache must not be keyed or gated by head_ref (it is empty on push events)")
    tc.assertIn(saver, text, label)
    if keys_script:
        tc.assertIn("python3 scripts/ci-build-cache-keys.py --kind \"$kind\"", text, label)
        tc.assertIn("key: ${{ steps.cache-key.outputs.key }}\n"
                    "          restore-keys: ${{ steps.cache-key.outputs.restore-keys }}\n", text, label)
        return
    tc.assertEqual(2, text.count(CACHE_PATH), label)
    tc.assertIn("dd-v1-$kind-$xcode-${ImageVersion:-image}", text, label)
    # The key still names the image, and the image-specific prefix is tried
    # before the any-image one.
    tc.assertIn("key: ${{ steps.cache-key.outputs.prefix }}-${{ github.sha }}", text, label)
    tc.assertIn("restore-keys: |\n"
                "            ${{ steps.cache-key.outputs.prefix }}-\n"
                "            ${{ steps.cache-key.outputs.xcode-prefix }}-\n", text, label)


class WorkflowContractTests(unittest.TestCase):
    def setUp(self):
        if not os.path.exists(WORKFLOW):
            self.skipTest("ci.yml not present")

    def _workflow_text(self):
        return _read(WORKFLOW)

    def _job_text(self, job_key):
        return _job_text(WORKFLOW, job_key)

    def test_ci_gate_job_present_and_required_shape(self):
        text = self._workflow_text()
        self.assertIn("CI Gate", text)
        self.assertNotIn("Build & Test", text)

    def test_ci_runs_for_main_and_long_lived_branches(self):
        """linked-rooms' and all-live's copies run on those branches' pushes
        and the PRs into them as on main's, as pulse's copy does for pulse
        (docs/CI.md)."""
        text = self._workflow_text()
        triggers = text[text.index("\non:\n"):text.index("\nconcurrency:")]
        self.assertIn("\n  push:\n    branches: [main, linked-rooms, all-live]\n  pull_request:\n", triggers)
        self.assertRegex(triggers.split("\n  pull_request:\n", 1)[1],
                         r"\A(    #.*\n)*    branches: \[main, linked-rooms, all-live\]\n")

    def test_one_macos_job_per_run(self):
        """Runner queueing (5 concurrent macOS jobs per account) was CI v4's
        bottleneck: a PR or push run gets exactly one macOS job."""
        jobs = _job_keys(WORKFLOW)
        self.assertEqual(jobs, ["plan", "self-test", "smoke", "ci-gate"], jobs)
        self.assertEqual(len(re.findall(r"runs-on: (?:macos|xcode)-", self._workflow_text())), 1)
        self.assertIn("runs-on: xcode-27", self._job_text("smoke"))
        self.assertIn("check-weak-imports.py binaries", self._job_text("smoke"))
        self.assertNotIn("matrix", self._job_text("smoke"),
                         "the smoke job must not fan out into several macOS jobs")
        self.assertNotIn("unit-shards", self._workflow_text(),
                         "the unit shards run in nightly.yml, not on every PR")

    def test_every_macos_job_runs_on_the_same_image(self):
        """Smoke, the Nightly jobs and the screenshot jobs share one runner
        image, so an image move is one label everywhere and none is left on
        the old Xcode (the iOS 27 SDK, issue 826)."""
        screenshots = os.path.join(REPO_ROOT, ".github", "workflows",
                                   "app-store-screenshots.yml")
        labels = {}
        for path in (WORKFLOW, NIGHTLY, screenshots):
            for label in re.findall(r"runs-on: ((?:macos|xcode)-\S+)", _read(path)):
                labels.setdefault(label, []).append(os.path.basename(path))
        self.assertEqual(list(labels), ["xcode-27"], labels)
        for path in (WORKFLOW, NIGHTLY, screenshots):
            text = _read(path)
            self.assertEqual(text.count("run: sudo --preserve-env=GITHUB_ENV bash scripts/ci-select-xcode.sh"),
                             len(re.findall(r"runs-on: xcode-", text)), path)
            self.assertNotIn("xcode-select -s /Applications/Xcode.app", text, path)

    def test_a_clean_build_gets_the_longer_budget(self):
        """The first Xcode 27 build had no cache and outran 1200 s (#2319):
        a build that restored no cache gets 1800 s. A UI shard always does:
        it builds clean on a night with no smoke build from its Xcode. The
        unit shards and timing repeats get 1800 s from a restored slim cache
        (a day behind, it still outran 1200 s on Xcode 27, 2026-11-13) and
        2700 s without one, the usual case: that cache was gone by the next
        night from 11-25 to 12-01, and three of four clean app-only builds
        outran 1800 s on 12-01. Their jobs get 90 minutes to fit it. A cached
        Smoke build gets 1500 s: a near-full rebuild from main's cache outran
        1200 s (#2830)."""
        expr = ("BUILD_TIMEOUT_SECS: ${{ (steps.cache.outputs.cache-matched-key"
                " || steps.cache-legacy.outputs.cache-matched-key) && '1500' || '1800' }}")
        self.assertIn(expr, self._job_text("smoke"))
        self.assertIn('BUILD_TIMEOUT_SECS: "1800"', _job_text(NIGHTLY, "ui"))
        slim = ("BUILD_TIMEOUT_SECS: ${{ steps.cache.outputs.cache-matched-key"
                " && '1800' || '2700' }}")
        for job in ("unit", "timing"):
            text = _job_text(NIGHTLY, job)
            self.assertIn(slim, text, job)
            self.assertIn("timeout-minutes: 90", text, job)

    def test_a_push_saves_its_build_before_the_tests(self):
        """A push's UI smoke runs minutes after its build; PRs opened then
        restored an older build and recompiled main's latest merge. The save
        sits right after the build and before every test step, and PR runs
        save too, so a PR's next push restores its own last build."""
        text = self._job_text("smoke")
        save = text.index("- name: Save the build cache")
        self.assertLess(text.index("- name: No back-deployed Date comparisons"), save)
        self.assertLess(save, text.index("- name: Run the curated unit smoke classes"))
        self.assertLess(save, text.index("- name: Run the curated UI smoke suite"))
        step = text[save:text.index("- name: Run the curated unit smoke classes")]
        # PRs save too, for their own next push; an outage never skips tests.
        self.assertNotIn("github.event_name", step)
        self.assertIn("continue-on-error: true", step)

    @staticmethod
    def _select_xcode(names, no_metal=(), no_download=(), empty_download=(),
                      no_sdk=(), empty_sdk=(), default_sdk="27.0",
                      no_watch_sdk=(), empty_watch_sdk=()):
        """Runs ci-select-xcode.sh against fake /Applications entries with stub
        xcode-select, xcodebuild and xcrun. An Xcode named in no_metal can't
        run metal until a download installs it; one in no_download fails the
        download, and one in empty_download reports success but installs
        nothing. Xcode_<v>.app's simulator SDK is <v> (27.3.0 reads as 27.3),
        Xcode.app's is default_sdk. A no_sdk candidate fails the simulator SDK
        lookup, while an empty_sdk candidate succeeds without a version,
        and every watchOS simulator SDK is 13.2 unless no_watch_sdk or
        empty_watch_sdk makes its lookup fail or return no version.
        Returns (exit code, the Xcode left selected, stdout, what the script
        wrote to GITHUB_ENV)."""
        with tempfile.TemporaryDirectory() as root:
            apps = os.path.join(root, "Applications")
            stubs = os.path.join(root, "bin")
            os.mkdir(apps)
            os.mkdir(stubs)
            for name in names:
                os.mkdir(os.path.join(apps, name))
            selected = os.path.join(root, "selected")
            installed = os.path.join(root, "installed")
            github_env = os.path.join(root, "github_env")
            open(installed, "w").close()
            open(github_env, "w").close()
            stub_text = {
                "xcode-select": 'echo "${2##*/}" > "$SELECTED"\n',
                "xcrun": (
                    'if [ "$2" = watchsimulator ]; then\n'
                    '  grep -qxFf "$SELECTED" "$NO_WATCH_SDK" && exit 1\n'
                    '  grep -qxFf "$SELECTED" "$EMPTY_WATCH_SDK" && exit 0\n'
                    '  echo 13.2; exit 0\n'
                    'fi\n'
                    'if [ "$3" = --show-sdk-version ]; then\n'
                    '  grep -qxFf "$SELECTED" "$NO_SDK" && exit 1\n'
                    '  grep -qxFf "$SELECTED" "$EMPTY_SDK" && exit 0\n'
                    '  if grep -qxF Xcode.app "$SELECTED"; then echo "$DEFAULT_SDK"; exit 0; fi\n'
                    '  sed -E "s/^Xcode_(.*)\\.app$/\\1/; s/^([0-9]+\\.[0-9]+)\\.0$/\\1/" "$SELECTED"; exit 0\n'
                    'fi\n'
                    'grep -qxFf "$SELECTED" "$INSTALLED" && exit 0\n'
                    'grep -qxFf "$SELECTED" "$NO_METAL" && exit 1; exit 0\n'),
                "xcodebuild": (
                    'if [ "$1" = -version ]; then echo "Xcode $(cat "$SELECTED")"; exit 0; fi\n'
                    'grep -qxFf "$SELECTED" "$NO_DOWNLOAD" && exit 70\n'
                    'grep -qxFf "$SELECTED" "$EMPTY_DOWNLOAD" && exit 0\n'
                    'cat "$SELECTED" >> "$INSTALLED"; exit 0\n'),
            }
            for tool, body in stub_text.items():
                path = os.path.join(stubs, tool)
                with open(path, "w") as f:
                    f.write("#!/usr/bin/env bash\n" + body)
                os.chmod(path, 0o755)
            lists = {}
            for key, entries in (("NO_METAL", no_metal), ("NO_DOWNLOAD", no_download),
                                 ("EMPTY_DOWNLOAD", empty_download), ("NO_SDK", no_sdk),
                                 ("EMPTY_SDK", empty_sdk), ("NO_WATCH_SDK", no_watch_sdk),
                                 ("EMPTY_WATCH_SDK", empty_watch_sdk)):
                lists[key] = os.path.join(root, key)
                with open(lists[key], "w") as f:
                    f.write("".join(e + "\n" for e in entries) or "\n")
            proc = subprocess.run(
                ["bash", os.path.join(SCRIPTS_DIR, "ci-select-xcode.sh")],
                env=dict(os.environ, APPLICATIONS_DIR=apps, SELECTED=selected,
                         INSTALLED=installed, GITHUB_ENV=github_env,
                         DEFAULT_SDK=default_sdk,
                         PATH=stubs + os.pathsep + os.environ["PATH"], **lists),
                capture_output=True, text=True)
            chosen = None
            if os.path.exists(selected):
                with open(selected) as f:
                    chosen = f.read().strip()
            with open(github_env) as f:
                env_lines = f.read()
            return proc.returncode, chosen, proc.stdout, env_lines

    def test_select_xcode_fetches_a_missing_metal_toolchain(self):
        """Image 20261112.0361.1's Xcode 27.3 had no Metal toolchain and every
        build failed at CompileMetalFile (2026-11-16): the script downloads it.
        Apple's catalog had no toolchain for that build either (the 2026-11-16
        Nightly's timing repeat 3, "Failed fetching catalog"), so a failed
        download, or one that leaves metal still missing, moves on to the next
        newest release and then the default Xcode.app; the job fails only
        when none has one."""
        names = ["Xcode.app", "Xcode_27.2.app", "Xcode_27.3.0.app"]
        code, chosen, out, env = self._select_xcode(names, no_metal=["Xcode_27.3.0.app"])
        self.assertEqual((code, chosen, env), (0, "Xcode_27.3.0.app", ""), out)
        self.assertIn("Metal toolchain downloaded", out)
        for broken in ({"no_download": ["Xcode_27.3.0.app"]},
                       {"empty_download": ["Xcode_27.3.0.app"]}):
            code, chosen, out, _ = self._select_xcode(
                names, no_metal=["Xcode_27.3.0.app"], **broken)
            self.assertEqual((code, chosen), (0, "Xcode_27.2.app"), (broken, out))
            self.assertIn("Metal toolchain unavailable", out)
        both = ["Xcode_27.3.0.app", "Xcode_27.2.app"]
        code, chosen, out, env = self._select_xcode(names, no_metal=both, no_download=both)
        self.assertEqual((code, chosen), (0, "Xcode.app"), out)
        self.assertEqual(env, "SIMULATOR_OS=27.0\nWATCH_SIMULATOR_OS=13.2\n", out)
        everything = both + ["Xcode.app"]
        code, _, out, _ = self._select_xcode(names, no_metal=everything, no_download=everything)
        self.assertEqual(code, 1, out)
        self.assertIn("no usable Xcode on this image has the required simulator SDKs and a working Metal toolchain", out)

    def test_select_xcode_pins_the_runtime_when_it_falls_back(self):
        """The device lookup takes the newest iOS runtime, and an image with
        Xcode 27.3 likely carries iOS 27.3, which Xcode 27.2 doesn't build
        for: a fallback pins SIMULATOR_OS and WATCH_SIMULATOR_OS to the
        selected Xcode's simulator SDKs through GITHUB_ENV, which every Select
        Xcode step keeps across sudo. The newest release's own selection pins nothing."""
        names = ["Xcode.app", "Xcode_27.2.app", "Xcode_27.3.0.app"]
        code, chosen, out, env = self._select_xcode(
            names, no_metal=["Xcode_27.3.0.app"], no_download=["Xcode_27.3.0.app"])
        self.assertEqual((code, chosen, env), (0, "Xcode_27.2.app", "SIMULATOR_OS=27.2\nWATCH_SIMULATOR_OS=13.2\n"), out)
        self.assertIn("Simulator runtime pinned", out)
        code, chosen, out, env = self._select_xcode(["Xcode.app"])
        self.assertEqual((code, chosen, env), (0, "Xcode.app", ""), out)
        # Another copy of the same SDK isn't an older Xcode: an image carried
        # Xcode_27.3.app without a toolchain beside Xcode_27.3.0.app, and a
        # pin to iOS 27.3 left Smoke without a device (#2627).
        same = ["Xcode.app", "Xcode_27.2.app", "Xcode_27.3.app", "Xcode_27.3.0.app"]
        code, chosen, out, env = self._select_xcode(
            same, no_metal=["Xcode_27.3.app"], no_download=["Xcode_27.3.app"])
        self.assertEqual(code, 0, out)
        self.assertEqual((chosen, env), ("Xcode_27.3.0.app", ""), out)
        for path in (WORKFLOW, NIGHTLY):
            self.assertNotIn("sudo bash scripts/ci-select-xcode.sh", _read(path), path)
        # The App Store screenshots jobs pick their devices themselves; both
        # lookups keep only the pinned runtime when there is one.
        screenshots = _read(os.path.join(REPO_ROOT, ".github", "workflows",
                                         "app-store-screenshots.yml"))
        self.assertIn('os.environ.get("SIMULATOR_OS")', screenshots)
        self.assertIn('r.endswith("iOS-" + pin.replace(".", "-"))', screenshots)
        self.assertIn('os.environ.get("WATCH_SIMULATOR_OS")', screenshots)
        self.assertIn('r.endswith("watchOS-" + pin.replace(".", "-"))', screenshots)
        # Run both embedded lookups against a simctl inventory.
        lookups = re.findall(r"python3 -c '\n(.*?)\n\s*' \"\$", screenshots, re.S)
        self.assertEqual(len(lookups), 2)
        rt = "com.apple.CoreSimulator.SimRuntime."
        inventory = json.dumps({"devices": {
            rt + "iOS-27-2": [{"name": "iPhone 18 Pro", "udid": "ios-27-2"}],
            rt + "iOS-27-3": [{"name": "iPhone 18 Pro", "udid": "ios-27-3"}],
            rt + "watchOS-13-2": [{"name": "Apple Watch Ultra 4 (49mm)", "udid": "watch-13-2"}],
            rt + "watchOS-13-3": [{"name": "Apple Watch Ultra 4 (49mm)", "udid": "watch-13-3"}],
        }})
        def lookup(code, name, **pins):
            env = {k: v for k, v in os.environ.items()
                   if k not in ("SIMULATOR_OS", "WATCH_SIMULATOR_OS")}
            return subprocess.run(
                ["python3", "-c", textwrap.dedent(code), name], input=inventory,
                env=dict(env, **pins), capture_output=True, text=True).stdout.strip()
        ios, watch = lookups
        self.assertEqual(lookup(ios, "iPhone 18 Pro"), "ios-27-3")
        self.assertEqual(lookup(ios, "iPhone 18 Pro", SIMULATOR_OS="27.2"), "ios-27-2")
        self.assertEqual(lookup(watch, "Apple Watch Ultra 4"), "watch-13-3")
        self.assertEqual(lookup(watch, "Apple Watch Ultra 4", WATCH_SIMULATOR_OS="13.2"), "watch-13-2")

    def test_select_xcode_only_pins_an_older_default_sdk(self):
        # Xcode.app can be newer than the named releases. Compare each
        # version component numerically, including double-digit minors and
        # a missing patch component, rather than pinning every different SDK.
        for first, default, pin in (("27.3", "27.10", False),
                                    ("27.3", "27.3.0", False),
                                    ("27.10", "27.3", True),
                                    ("27.3.2", "27.3.1", True)):
            with self.subTest(first=first, default=default):
                named = "Xcode_" + first + ".app"
                code, chosen, out, env = self._select_xcode(
                    ["Xcode.app", named], no_metal=[named], no_download=[named],
                    default_sdk=default)
                expected = "SIMULATOR_OS=" + default + "\nWATCH_SIMULATOR_OS=13.2\n" if pin else ""
                self.assertEqual((code, chosen, env), (0, "Xcode.app", expected), out)
                self.assertEqual("Simulator runtime pinned" in out, pin, out)

    def test_select_xcode_skips_a_candidate_without_a_simulator_sdk(self):
        names = ["Xcode.app", "Xcode_27.2.app", "Xcode_27.3.app"]
        for failure in ("no_sdk", "empty_sdk"):
            with self.subTest(failure=failure):
                code, chosen, out, env = self._select_xcode(
                    names, no_metal=["Xcode_27.3.app"],
                    **{failure: ["Xcode_27.3.app"]})
                self.assertEqual((code, chosen, env), (0, "Xcode_27.2.app", ""), out)
                self.assertIn("no iphonesimulator SDK", out)
                self.assertNotIn("downloading it", out)
            # A broken middle candidate must not replace the first valid SDK
            # used to decide whether the eventual fallback needs a pin.
            with self.subTest(failure=failure, middle=True):
                code, chosen, out, env = self._select_xcode(
                    names, no_metal=["Xcode_27.3.app"], no_download=["Xcode_27.3.app"],
                    **{failure: ["Xcode_27.2.app"]})
                self.assertEqual((code, chosen, env),
                                 (0, "Xcode.app", "SIMULATOR_OS=27.0\nWATCH_SIMULATOR_OS=13.2\n"), out)
                self.assertIn("no iphonesimulator SDK", out)
            with self.subTest(failure=failure, all_candidates=True):
                code, _, out, env = self._select_xcode(names, **{failure: names})
                self.assertEqual((code, env), (1, ""), out)
                self.assertIn("no usable Xcode on this image has the required simulator SDKs", out)

    def test_select_xcode_skips_a_fallback_without_a_watch_simulator_sdk(self):
        names = ["Xcode.app", "Xcode_27.2.app", "Xcode_27.3.app"]
        for failure in ("no_watch_sdk", "empty_watch_sdk"):
            with self.subTest(failure=failure):
                code, chosen, out, env = self._select_xcode(
                    names, no_metal=["Xcode_27.3.app"], no_download=["Xcode_27.3.app"],
                    **{failure: ["Xcode_27.2.app"]})
                self.assertEqual((code, chosen, env),
                                 (0, "Xcode.app", "SIMULATOR_OS=27.0\nWATCH_SIMULATOR_OS=13.2\n"), out)
                self.assertIn("no watchsimulator SDK", out)
            with self.subTest(failure=failure, all_fallbacks=True):
                code, _, out, env = self._select_xcode(
                    names, no_metal=["Xcode_27.3.app"], no_download=["Xcode_27.3.app"],
                    **{failure: ["Xcode_27.2.app", "Xcode.app"]})
                self.assertEqual((code, env), (1, ""), out)
                self.assertIn("no watchsimulator SDK", out)

    def test_select_xcode_takes_the_newest_release(self):
        """The image's default Xcode.app lagged its newest release (27.1
        beside 27.2 and the iOS 27.2 runtime the device lookup picks); betas
        and release candidates never count."""
        def pick(names):
            code, chosen, out, _ = self._select_xcode(names)
            self.assertEqual(code, 0, out)
            return chosen
        self.assertEqual(pick(["Xcode.app", "Xcode_27.app", "Xcode_27.1.app",
                               "Xcode_27.2.app", "Xcode_27.2_Release_Candidate.app",
                               "Xcode_27.3_beta.app", "Xcode_27.10_beta.app"]),
                         "Xcode_27.2.app")
        self.assertEqual(pick(["Xcode.app", "Xcode_27.9.app", "Xcode_27.10.app"]),
                         "Xcode_27.10.app")
        self.assertEqual(pick(["Xcode.app", "Xcode_27.3_beta.app"]), "Xcode.app")

    def test_a_pr_run_never_waits_for_its_superseded_run(self):
        """A PR from this repository gets a concurrency group of its own run,
        and its plan job cancels the PR's older runs first, so the new run
        never waits for a cancelled Smoke job to wind down (Eric, 2026-11-02).
        A fork PR, whose token can't cancel, keeps cancel-in-progress per PR;
        a branch's pushes share a group by ref without cancelling, so one run
        goes on and only the newest push waits (Eric, 2026-11-15)."""
        text = self._workflow_text()
        same_repo = ("github.event_name == 'pull_request' && "
                     "github.event.pull_request.head.repo.full_name == github.repository")
        tests_run = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'"
        self.assertIn(
            f"group: ci-${{{{ github.workflow }}}}-${{{{ ({tests_run}) && format('tests-{{0}}', github.ref)"
            f" || ({same_repo}) && format('run-{{0}}', github.run_id)"
            " || github.event.pull_request.number || github.ref }}", text,
            "a scheduled test run has a group of its own, never cancelling a waiting push")
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", text,
                      "a fork PR cancels its older run; a push's run under way finishes")
        plan = self._job_text("plan")
        self.assertIn("actions: write", plan)
        first_step = plan.index("- name: Cancel this PR's older runs")
        self.assertLess(first_step, plan.index("- uses: actions/checkout"),
                        "the cancel runs before anything else in the run")
        self.assertIn(f"if: {same_repo}", plan)
        self.assertIn(".run_number < $GITHUB_RUN_NUMBER", plan,
                      "only older runs, so two runs never cancel each other")
        self.assertIn('.head_repository.full_name == \\"$GITHUB_REPOSITORY\\"', plan,
                      "never a fork's run on a branch of the same name")
        self.assertIn('(.pull_requests | length) == 1 and .pull_requests[0].number == $PR_NUMBER'
                      ' and .pull_requests[0].base.ref == \\"$BASE_REF\\"', plan,
                      "only this PR's runs: a branch with PRs into main and linked-rooms or all-live runs for each")
        self.assertIn('actions/runs/$id/cancel', plan)

    def _cancel_step_script(self):
        lines = self._job_text("plan").splitlines()
        start = next(i for i, l in enumerate(lines) if "- name: Cancel this PR's older runs" in l)
        run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
        indent = len(lines[run]) - len(lines[run].lstrip())
        body = []
        for line in lines[run + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) <= indent:
                break
            body.append(line)
        return textwrap.dedent("\n".join(body))

    def test_the_cancel_step_cancels_only_this_prs_older_unfinished_runs(self):
        """Runs the step's script with a stub gh over a list of runs: only the
        older, unfinished run of this PR (number and base, this repository)
        is cancelled."""
        if not shutil.which("jq"):
            self.skipTest("jq not installed")

        def run(n, status="in_progress", repo="k/conduit", prs=((7, "main"),)):
            return {"id": n, "run_number": n, "status": status,
                    "head_repository": {"full_name": repo},
                    "pull_requests": [{"number": pr, "base": {"ref": base}} for pr, base in prs]}

        runs = [run(9), run(8, status="queued"), run(11), run(10), run(5, status="completed"),
                run(4, repo="fork/conduit"), run(3, prs=((8, "main"),)),
                run(2, prs=((7, "linked-rooms"),)), run(1, prs=((7, "main"), (8, "linked-rooms"))),
                run(6, prs=())]
        with tempfile.TemporaryDirectory() as tmp:
            fixture = os.path.join(tmp, "runs.json")
            with open(fixture, "w") as f:
                json.dump({"workflow_runs": runs}, f)
            log = os.path.join(tmp, "cancelled")
            stub = os.path.join(tmp, "gh")
            with open(stub, "w") as f:
                f.write(textwrap.dedent(f"""\
                    #!/usr/bin/env bash
                    if [ "$3" = POST ]; then echo "$4" >> {log}; exit 0; fi
                    while [ $# -gt 0 ]; do
                      if [ "$1" = --jq ]; then jq -r "$2" {fixture}; exit; fi
                      shift
                    done
                    exit 1
                    """))
            os.chmod(stub, 0o755)
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", GITHUB_REPOSITORY="k/conduit",
                       GITHUB_RUN_NUMBER="10", HEAD_REF="topic", BASE_REF="main", PR_NUMBER="7")
            result = subprocess.run(["bash", "-c", self._cancel_step_script()], env=env,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            with open(log) as f:
                cancelled = f.read().split()
        self.assertEqual(sorted(cancelled), ["repos/k/conduit/actions/runs/8/cancel",
                                             "repos/k/conduit/actions/runs/9/cancel"])

    # --- the plan job owns every test-to-run mapping -----------------------

    def test_plan_job_selects_the_smoke_suite_and_nothing_else(self):
        """Smoke waits only for what it needs: the plan job holds the smoke
        selection and the skip decision, and the Linux checks run in the
        self-test job beside the build (Eric, 2026-11-02)."""
        plan = self._job_text("plan")
        self.assertIn("plan-tests.py smoke", plan,
                      "the plan job owns the smoke selection")
        self.assertIn("--suite scripts/smoke-suite.json", plan)
        self.assertIn("unit-csv: \"${{ steps.smoke.outputs.unit-csv }}\"", plan)
        self.assertIn("ui-csv: \"${{ steps.smoke.outputs.ui-csv }}\"", plan)
        self.assertIn("echo \"unit-csv=$(jq -r '.unit_csv' ci-artifacts/smoke.json)\"", plan)
        self.assertIn("echo \"ui-csv=$(jq -r '.ui_csv' ci-artifacts/smoke.json)\"", plan)
        self.assertIn("smoke-summary.py", plan)
        for check in ("plan-tests.py validate", "plan-tests.py hosted", "check-l10n-coverage.py",
                      "check-plugin-version.py", "check-feature-map.py", "unittest discover"):
            self.assertNotIn(check, plan, f"{check} runs beside the build, not before it")

    def test_self_test_job_runs_the_linux_checks_beside_the_build(self):
        checks = self._job_text("self-test")
        self.assertNotIn("needs:", checks, "the checks never delay the build")
        # A renamed nightly-only class, or a class in no list, must fail the
        # PR that caused it, not the next night.
        self.assertIn("plan-tests.py hosted", checks)
        self.assertIn("--suite scripts/hosted-suite.json", checks)
        self.assertIn("plan-tests.py validate", checks)
        self.assertIn("check-l10n-coverage.py", checks)
        self.assertIn("check-fixed-text-sizes.py", checks)
        self.assertIn("check-weak-imports.py targets", checks)
        self.assertIn("check-transcript-environment.py", checks)
        self.assertIn("check-hand-written-equality.py", checks)
        self.assertIn("check-plugin-version.py", checks)
        self.assertIn("check-card-schema.py", checks)
        self.assertIn("check-feature-map.py", checks)
        # The feature map check reads the base's map at HEAD^1.
        self.assertIn("fetch-depth: 2", checks)

    def test_the_smoke_skip_builds_for_anything_the_app_or_ci_reads(self):
        step = _step_text(self._job_text("plan"), "Does the change need the macOS build")
        self.assertIn("git -c core.quotePath=false diff --no-renames --name-only HEAD^1 HEAD", step,
                      "a rename must count by both names")
        greps = re.findall(r"grep -E(v?) '([^']+)'", step)
        self.assertEqual([flag for flag, _ in greps], ["v", "", ""])
        docs, builds, app_markdown = (re.compile(pattern) for _, pattern in greps)
        # The same-change skip builds for Markdown in an app or test folder,
        # since the change id counts Markdown only by its words.
        # core.quotePath=false keeps a non-ASCII name unquoted, so it matches.
        for path in ("Conduit/Resources/Help.md", "ConduitTests/x.md", "Shared/a/b.md",
                     "Conduit/Resources/日本語.md", '"Conduit/a\\"b.md"'):
            self.assertTrue(app_markdown.search(path), path)
        for path in ("docs/FEATURE_MAP.md", "README.md", "Conduit/App.swift"):
            self.assertFalse(app_markdown.search(path), path)
        # The review plan counts the same Markdown as code (both reviewers).
        review = _read(os.path.join(REPO_ROOT, ".github", "workflows", "opencode-review.yml"))
        code_config = re.search(r"code_config='([^']+)'", review).group(1)
        self.assertIn("|^(Conduit[^/]*|Shared)/.*\\.md$|", code_config)
        # ...and the same-change branch is gated on it and on a non-empty diff.
        self.assertIn("&& changed=$(git -c core.quotePath=false diff --no-renames --name-only HEAD^1 HEAD) && [ -n \"$changed\" ] \\\n"
                      "            && ! printf '%s\\n' \"$changed\" | grep -E '^\"?(Conduit[^/]*|Shared)/.*\\.md\"?$' >/dev/null; then\n"
                      "            repo=", step)
        # The lookup takes only a passing Smoke job on another of the PR's
        # commits, built as this PR's merge commit, with a non-empty id.
        self.assertIn('select(.name == "Smoke" and .conclusion == "success")', step)
        self.assertIn('[ "$sha" != "$PR_HEAD" ] || continue', step)
        self.assertIn('[ -n "$now" ] && [ "$now" = "$(change_id "$passed")" ]', step)
        self.assertEqual(2, step.count("[ \"$(git rev-parse -q --verify 'HEAD^2' || true)\" = \"$PR_HEAD\" ]"))

        def skips(*paths):
            return all(docs.search(p) for p in paths) and not any(builds.search(p) for p in paths)

        self.assertTrue(skips("README.md", "docs/FEATURE_MAP.md", "designs/x.md", "LICENSE",
                              "opencode.json", ".coderabbit.yaml", ".github/workflows/opencode-review.yml"))
        for path in (".github/workflows/ci.yml", "Conduit/Resources/Help.md", "Shared/notes.md",
                     "ConduitWatch/README.md", "ConduitTests/fixture.md", "scripts/ci-gate.py",
                     "project.yml", "Conduit/App.swift"):
            self.assertFalse(skips("README.md", path), path)
        # A Swift file moved to docs/ lists its old name too, so it builds.
        self.assertFalse(skips("Conduit/X.swift", "docs/X.md"))

    def _needs_build_script(self):
        step = _step_text(self._job_text("plan"), "Does the change need the macOS build")
        lines = step.splitlines()
        run = next(i for i, l in enumerate(lines) if l.strip() == "run: |")
        indent = len(lines[run]) - len(lines[run].lstrip())
        body = []
        for line in lines[run + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) <= indent:
                break
            body.append(line)
        return textwrap.dedent("\n".join(body))

    def _step_script(self, name):
        step = _step_text(self._job_text("plan"), name)
        lines = step.splitlines()
        run = next(i for i, l in enumerate(lines) if l.strip() == "run: |")
        indent = len(lines[run]) - len(lines[run].lstrip())
        body = []
        for line in lines[run + 1:]:
            if line.strip() and len(line) - len(line.lstrip()) <= indent:
                break
            body.append(line)
        return textwrap.dedent("\n".join(body))

    def test_every_run_that_tests_runs_the_guest_tests(self):
        """No PR runs GuestAccessTests, so the scheduled and dispatched runs
        always do: a break from a file guest access shares with the rest of
        the app shows within hours, not at night. A PR's or a push's
        selection, which sets what a PR compiles, never gains it."""
        for tool in ("git", "jq"):
            if not shutil.which(tool):
                self.skipTest(tool + " not installed")
        script = self._step_script("Select the hosted smoke suite")
        for tests in ("true", "false"):
            with self.subTest(tests=tests), tempfile.TemporaryDirectory() as tmp:
                # The real planner on this checkout, its files written elsewhere.
                run = (script.replace("--repo-root .", '--repo-root "$ROOT"')
                       .replace("scripts/plan-tests.py", '"$ROOT/scripts/plan-tests.py"'))
                output = os.path.join(tmp, "output")
                proc = subprocess.run(
                    ["bash", "-c", run], cwd=tmp, capture_output=True, text=True,
                    env=dict(os.environ, ROOT=REPO_ROOT, GITHUB_OUTPUT=output,
                             SINCE="HEAD", CHANGED_BUDGET="480", TESTS=tests))
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                unit = re.search("^unit-csv=(.*)$", _read(output), re.M).group(1).split(",")
                self.assertEqual(unit.count("GuestAccessTests"), 1 if tests == "true" else 0)
        step = _step_text(_job_text(WORKFLOW, "plan"), "Select the hosted smoke suite")
        self.assertIn("TESTS: ${{ steps.tests.outputs.tests }}", step)

    def test_test_since_reads_back_to_the_last_passing_scheduled_run(self):
        """A scheduled run tests every merge since the newest scheduled or
        dispatched run that passed (asked per event, a failed one never the
        baseline), skips when nothing merged since, and without such a run
        reads the last 3 hours; a PR or push reads HEAD^1 and tests nothing."""
        for tool in ("git", "jq"):
            if not shutil.which(tool):
                self.skipTest(tool + " not installed")
        script = self._step_script("Test since")

        def run(event, runs, scheduled=None):
            """runs: event -> list of (Smoke's conclusion, created_at, sha key)."""
            if scheduled is None:
                scheduled = event == "schedule"
            with tempfile.TemporaryDirectory() as tmp:
                def git(*args):
                    return subprocess.run(["git", "-C", tmp, *args], check=True,
                                          capture_output=True, text=True).stdout.strip()
                git("init", "-q")
                shas = {}
                for name in ("old", "mid", "head"):
                    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q",
                        "--allow-empty", "-m", name)
                    shas[name] = git("rev-parse", "HEAD")
                bindir = os.path.join(tmp, ".bin")
                os.makedirs(bindir)
                run_id = 0
                for ev, items in runs.items():
                    listed = []
                    for c, t, k in items:
                        run_id += 1
                        # A run's own conclusion is success whether Smoke
                        # passed or was skipped: only the job tells them apart.
                        listed.append({"id": run_id, "conclusion": "failure" if c == "failure" else "success",
                                       "created_at": t, "head_sha": shas.get(k, k)})
                        # "timeout": a Smoke stopped at its timeout-minutes,
                        # which GitHub reports as cancelled with an annotation.
                        # "unreadable": a timeout whose annotations can't be read.
                        smoke = {"name": "Smoke", "id": 100 + run_id,
                                 "conclusion": "cancelled" if c in ("timeout", "unreadable") else c,
                                 "runner_id": 7 if c in ("timeout", "unreadable", "cancelled") else None}
                        if c == "unreadable":
                            open(os.path.join(tmp, f".notes-fail-{100 + run_id}"), "w").close()
                        with open(os.path.join(tmp, f".jobs-{run_id}.json"), "w") as f:
                            json.dump({"jobs": [{"name": "Plan", "conclusion": "success"}, smoke]}, f)
                        with open(os.path.join(tmp, f".notes-{100 + run_id}.json"), "w") as f:
                            json.dump([{"message": "The job running on runner X has exceeded the maximum "
                                                   "execution time of 75 minutes." if c == "timeout"
                                        else "The operation was canceled."}], f)
                    with open(os.path.join(tmp, f".runs-{ev}.json"), "w") as f:
                        json.dump({"workflow_runs": listed}, f)
                with open(os.path.join(bindir, "gh"), "w") as f:
                    f.write(textwrap.dedent(f"""\
                        #!/usr/bin/env bash
                        ev=''; q=''; path=''
                        while [ $# -gt 0 ]; do
                          case "$1" in
                            -f) case "$2" in event=*) ev=${{2#event=}};; esac; shift;;
                            --jq) q=$2; shift;;
                            -X) shift;;
                            repos/*) path=$1;;
                          esac
                          shift
                        done
                        case "$path" in
                          */actions/runs/*/jobs*) id=${{path#*/actions/runs/}}; id=${{id%%/*}}
                            file={tmp}/.jobs-$id.json;;
                          */check-runs/*/annotations) id=${{path#*/check-runs/}}; id=${{id%%/*}}
                            [ -f {tmp}/.notes-fail-$id ] && exit 1
                            file={tmp}/.notes-$id.json;;
                          *) file={tmp}/.runs-$ev.json;;
                        esac
                        [ -f "$file" ] || file=/dev/null
                        [ -s "$file" ] && jq -r "$q" "$file"
                        exit 0
                        """))
                os.chmod(os.path.join(bindir, "gh"), 0o755)
                out = os.path.join(tmp, ".out")
                env = dict(os.environ, PATH=bindir + os.pathsep + os.environ["PATH"],
                           EVENT=event, GH_TOKEN="x", REF_NAME="main",
                           SCHEDULED="true" if scheduled else "false",
                           GITHUB_REPOSITORY="o/r", GITHUB_OUTPUT=out,
                           GITHUB_STEP_SUMMARY=os.path.join(tmp, ".summary"))
                proc = subprocess.run(["bash", "-c", script], cwd=tmp, env=env,
                                      capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                with open(out) as f:
                    got = dict(line.split("=", 1) for line in f.read().splitlines())
                got["_stdout"] = proc.stdout
                return got, shas

        got, _ = run("pull_request", {})
        self.assertEqual((got["tests"], got["since"], got["fresh"]), ("false", "HEAD^1", "true"))
        # The newer of the two events' runs whose Smoke passed; a newer failed
        # one starts no range.
        got, shas = run("schedule", {
            "schedule": [("failure", "2026-12-05T09:00:00Z", "mid"), ("success", "2026-12-05T03:00:00Z", "old")],
            "workflow_dispatch": [("success", "2026-12-05T01:00:00Z", "mid")]})
        self.assertEqual((got["tests"], got["since"], got["fresh"]), ("true", shas["old"], "true"))
        # Nothing merged since the last passing scheduled run: skip.
        got, _ = run("schedule", {"schedule": [("success", "2026-12-05T03:00:00Z", "head")]})
        self.assertEqual(got["fresh"], "false")
        # A dispatched run on an unchanged head still tests, unless the host
        # timer dispatched it (`scheduled: true`).
        got, _ = run("workflow_dispatch", {"schedule": [("success", "2026-12-05T03:00:00Z", "head")]})
        self.assertEqual(got["fresh"], "true")
        got, _ = run("workflow_dispatch", {"schedule": [("success", "2026-12-05T03:00:00Z", "head")]},
                     scheduled=True)
        self.assertEqual(got["fresh"], "false")
        # A red head already tested isn't run again until something merges;
        # a cancelled run doesn't count as tested.
        got, _ = run("schedule", {"workflow_dispatch": [("failure", "2026-12-05T06:00:00Z", "head"),
                                                        ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual(got["fresh"], "false")
        got, shas = run("schedule", {"schedule": [("cancelled", "2026-12-05T06:00:00Z", "head"),
                                                  ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual((got["fresh"], got["since"]), ("true", shas["old"]))
        # ...but a Smoke stopped at its timeout (reported as cancelled) did test it.
        got, _ = run("schedule", {"schedule": [("timeout", "2026-12-05T06:00:00Z", "head"),
                                               ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual(got["fresh"], "false")
        # A cancelled Smoke whose annotations can't be read counts as untested,
        # with a warning.
        got, shas = run("schedule", {"schedule": [("unreadable", "2026-12-05T06:00:00Z", "head"),
                                                  ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual((got["fresh"], got["since"]), ("true", shas["old"]))
        self.assertIn("Couldn't read the annotations", got["_stdout"])
        # A run that skipped Smoke (it passes) is neither tested nor a range start.
        got, shas = run("schedule", {"schedule": [("skipped", "2026-12-05T06:00:00Z", "head"),
                                                  ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual((got["fresh"], got["since"]), ("true", shas["old"]))
        # A failed run whose Smoke never ran (a plan failure) isn't tested.
        got, shas = run("schedule", {"schedule": [(None, "2026-12-05T06:00:00Z", "head"),
                                                  ("success", "2026-12-05T03:00:00Z", "old")]})
        self.assertEqual(got["fresh"], "true")
        # No passing run in reach: the last 3 hours (all three commits are newer: HEAD^1).
        got, _ = run("schedule", {})
        self.assertEqual((got["tests"], got["since"], got["fresh"]), ("true", "HEAD^1", "true"))

    def test_a_one_commit_push_of_docs_skips_smoke(self):
        """A push runs the step against the branch's tip before it: one commit
        of only docs and config skips the macOS job, and anything else (code,
        this workflow, several commits, a new branch) builds (2026-11-15: docs
        merges to main each held a macOS runner for half an hour). A docs push
        after a push whose run never passed (cancelled while it waited) builds,
        since that push was never built."""
        if not shutil.which("git"):
            self.skipTest("git not installed")
        script = self._needs_build_script()

        if not shutil.which("jq"):
            self.skipTest("jq not installed")

        def smoke_for(paths, before="parent", event="push", before_runs=("success",), shape="squash"):
            """before_runs: the conclusions of the push runs GitHub lists for
            the previous commit (None: the lookup fails). shape: "squash" (one
            commit), "two" (two commits pushed at once, PUSH_BEFORE the older
            parent) or "merge" (a merge commit whose second parent holds paths)."""
            with tempfile.TemporaryDirectory() as tmp:
                # A stub gh logs its arguments and runs the step's own --jq on
                # a runs listing, as the API would answer the query.
                bindir = os.path.join(tmp, ".bin")
                os.makedirs(bindir)
                fixture = os.path.join(tmp, ".runs.json")
                with open(fixture, "w") as f:
                    json.dump({"workflow_runs": [{"conclusion": c} for c in (before_runs or ())]}, f)
                calls = os.path.join(tmp, ".gh-calls")
                with open(os.path.join(bindir, "gh"), "w") as f:
                    f.write(textwrap.dedent(f"""\
                        #!/usr/bin/env bash
                        printf '%s\\n' "$*" >> {calls}
                        {"exit 1" if before_runs is None else ""}
                        while [ $# -gt 0 ]; do
                          if [ "$1" = --jq ]; then jq -r "$2" {fixture}; exit; fi
                          shift
                        done
                        exit 1
                        """))
                os.chmod(os.path.join(bindir, "gh"), 0o755)

                def git(*args):
                    return subprocess.run(["git", "-C", tmp, *args], check=True,
                                          capture_output=True, text=True).stdout.strip()

                def commit(files, message):
                    for path in files:
                        full = os.path.join(tmp, path)
                        os.makedirs(os.path.dirname(full) or tmp, exist_ok=True)
                        with open(full, "a") as f:
                            f.write(message)
                    git("add", "-A")
                    git("commit", "-qm", message)
                    return git("rev-parse", "HEAD")

                git("init", "-q", "-b", "main")
                git("config", "user.email", "ci@example.com")
                git("config", "user.name", "ci")
                parent = commit(["seed"], "seed")
                if shape == "two":
                    commit(["docs/first.md"], "first")
                    commit(paths, "change")
                elif shape == "merge":
                    git("checkout", "-q", "-b", "topic")
                    commit(paths, "change")
                    git("checkout", "-q", "main")
                    parent = commit(["docs/base.md"], "base")
                    git("merge", "-q", "--no-ff", "-m", "merge", "topic")
                else:
                    commit(paths, "change")
                output = os.path.join(tmp, ".out")
                env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", GITHUB_REPOSITORY="k/conduit",
                           EVENT=event, PR_HEAD="", PR_NUMBER="", BASE_REF="", FRESH="true",
                           PUSH_BEFORE={"parent": parent, "other": "0" * 40, "none": ""}[before],
                           GITHUB_OUTPUT=output, GITHUB_STEP_SUMMARY=os.path.join(tmp, ".summary"))
                result = subprocess.run(["bash", "-c", script], cwd=tmp, env=env,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                if os.path.exists(calls):
                    with open(calls) as f:
                        for call in f.read().splitlines():
                            self.assertIn("repos/k/conduit/actions/workflows/ci.yml/runs", call)
                            self.assertIn("-f event=push", call)
                            self.assertIn(f"-f head_sha={parent}", call, "the previous commit's runs")
                with open(output) as f:
                    return f.read().strip()

        self.assertEqual(smoke_for(["docs/FEATURE_MAP.md", "README.md"]), "smoke=false")
        self.assertEqual(smoke_for([".github/workflows/nightly.yml"]), "smoke=false")
        # Any passing run of the previous commit counts, beside failed reruns.
        self.assertEqual(smoke_for(["docs/x.md"], before_runs=("failure", "success")), "smoke=false")
        for paths in (["Conduit/App.swift"], ["docs/x.md", "scripts/ci-gate.py"],
                      [".github/workflows/ci.yml"], ["Conduit/Resources/Help.md"]):
            self.assertEqual(smoke_for(paths), "smoke=true", paths)
        # The previous commit's push run was cancelled while it waited (no
        # passing run), failed, or GitHub can't say: that commit was never built.
        self.assertEqual(smoke_for(["docs/x.md"], before_runs=("cancelled",)), "smoke=true")
        self.assertEqual(smoke_for(["docs/x.md"], before_runs=("failure",)), "smoke=true")
        self.assertEqual(smoke_for(["docs/x.md"], before_runs=()), "smoke=true")
        self.assertEqual(smoke_for(["docs/x.md"], before_runs=None), "smoke=true")
        # A merge commit into linked-rooms or all-live reads everything it
        # brings in: docs only skips, code from the second parent builds.
        self.assertEqual(smoke_for(["docs/x.md"], shape="merge"), "smoke=false")
        self.assertEqual(smoke_for(["Conduit/App.swift"], shape="merge"), "smoke=true")
        # Several commits pushed at once (even all docs), or a new branch, build.
        self.assertEqual(smoke_for(["docs/x.md"], shape="two"), "smoke=true")
        self.assertEqual(smoke_for(["docs/x.md"], before="other"), "smoke=true")
        self.assertEqual(smoke_for(["docs/x.md"], before="none"), "smoke=true")
        # A PR event with no merge commit of this PR builds.
        self.assertEqual(smoke_for(["docs/x.md"], event="pull_request"), "smoke=true")

    def test_a_pr_of_docs_or_with_a_built_change_skips_smoke(self):
        """The real skip logic on a PR: only docs changed, or the same change
        passed Smoke at an earlier commit."""
        # Model the merge tree and the already-filtered gh --jq responses.
        # Both commits have the same diff; use the real pr-change-id.py.
        fixtures = textwrap.dedent('''\
            # macOS lacks GNU tac. Keep the prior-pass control active there too.
            if ! command -v tac >/dev/null; then
              tac() { python3 -c 'import sys; sys.stdout.writelines(reversed(sys.stdin.readlines()))'; }
            fi
            git() {
              case "$*" in
                'rev-parse -q --verify HEAD^2') echo "$PR_HEAD" ;;
                *'diff --no-renames --name-only HEAD^1 HEAD') echo "$CHANGED" ;;
                *) return 1 ;;
              esac
            }
            gh() {
              case "$*" in
                *'/pulls/42/commits'*) echo previous; echo "$PR_HEAD" ;;
                *'/workflows/ci.yml/runs'*'head_sha=previous'*) echo 123 ;;
                *'/actions/runs/123/jobs'*) echo 1 ;;
                *'/compare/main...'*) echo "diff --git a/$CHANGED b/$CHANGED"; echo '+same' ;;
                *) return 1 ;;
              esac
            }
            ''')
        script = fixtures + self._needs_build_script()
        for path, reason in (("docs/guide.md", "only docs and config"),
                             ("Conduit/App.swift", "same as at previous")):
            with self.subTest(path=path), tempfile.TemporaryDirectory() as tmp:
                output = os.path.join(tmp, "out")
                summary = os.path.join(tmp, "summary")
                env = dict(os.environ, EVENT="pull_request", PR_HEAD="current", PR_NUMBER="42",
                           BASE_REF="main", FRESH="true", CHANGED=path,
                           GITHUB_REPOSITORY="k/conduit", GITHUB_OUTPUT=output, GITHUB_STEP_SUMMARY=summary)
                result = subprocess.run(["bash", "-c", script], cwd=REPO_ROOT, env=env,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(_read(output).strip(), "smoke=false")
                self.assertIn(reason, _read(summary))

    def test_the_feature_map_check_knows_the_pr_and_its_base(self):
        """On a PR, an entry it edits names it on its Checked line: the step
        passes the PR's number and the base's map (HEAD^1 of the merge commit),
        and for a PR into pulse, linked-rooms or all-live, main's maps where the PR and
        its base meet main, so the entries a merge of main brings in keep
        main's Checked lines."""
        step = _step_text(self._job_text("self-test"), "Feature map paths exist")
        self.assertIn("PR_NUMBER: ${{ github.event.pull_request.number }}", step)
        self.assertIn("git show HEAD^1:docs/FEATURE_MAP.md", step)
        self.assertIn('--pr "$PR_NUMBER"', step)
        self.assertIn("--base-map", step)
        self.assertIn("BASE_REF: ${{ github.event.pull_request.base.ref }}", step)
        self.assertIn('if [ "$BASE_REF" != "main" ]', step)
        # Only a PR that merges main (fewer of main's commits left to take
        # than its base) gets main's maps, from where its head and its base
        # meet main.
        self.assertIn("BASE_SHA: ${{ github.event.pull_request.base.sha }}", step)
        self.assertIn('compare="repos/$GITHUB_REPOSITORY/compare/main..."', step)
        self.assertIn("meets='\"\\(.merge_base_commit.sha) \\(.behind_by)\"'", step)
        self.assertIn('"$compare$HEAD_SHA?per_page=1" --jq "$meets"', step)
        self.assertIn('"$compare$BASE_SHA?per_page=1" --jq "$meets"', step)
        self.assertIn('elif [ "${head#* }" -lt "${base#* }" ]', step)
        self.assertIn('git fetch --no-tags --depth=1 origin "${head% *}" "${base% *}"', step)
        self.assertIn('git show "${head% *}:docs/FEATURE_MAP.md"', step)
        self.assertIn('git show "${base% *}:docs/FEATURE_MAP.md"', step)
        self.assertIn("--main-map", step)
        self.assertIn("--main-base-map", step)
        # GitHub out of reach: warn and check as before, like the notifier lookup.
        self.assertIn("::warning::Couldn't ask GitHub whether the PR merges main", step)
        self.assertIn("::warning::Couldn't read docs/FEATURE_MAP.md on main", step)

    def test_smoke_job_builds_on_its_own_runner(self):
        """The smoke job builds its own products: no shared-artifact hop.
        What the build script does in which order: HostedBuildTests in
        test_hosted_ci.py."""
        text = self._job_text("smoke")
        self.assertIn("bash scripts/ci-hosted-build.sh", text)
        self.assertIn("needs: plan", text)
        self.assertNotIn("build-products", text)
        self.assertEqual(1, text.count("bash scripts/ci-hosted-build.sh"),
                         "both test steps run on the one build")
        build = _read(os.path.join(SCRIPTS_DIR, "ci-hosted-build.sh"))
        self.assertIn("ci-prepare-smoke.sh", build)
        self.assertIn("ci-build-for-testing.sh", build)
        self.assertIn("XCRUN_FILE=", build)

    def test_the_build_resolves_its_own_packages(self):
        """No separate package resolution before the build: it took 105-312 s
        for the one cached package while the build's own took under 3 s
        (2026-11-18, #2747)."""
        build = _read(os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh"))
        code = "\n".join(line for line in build.splitlines()
                          if not line.lstrip().startswith("#"))
        self.assertNotIn("-resolvePackageDependencies", code)

    def test_smoke_job_runs_unit_then_ui_on_the_same_build(self):
        text = self._job_text("smoke")
        build = text.index("- name: Build, then boot a simulator if this run tests")
        unit = text.index("- name: Run the curated unit smoke classes")
        ui = text.index("- name: Run the curated UI smoke suite")
        self.assertLess(build, unit)
        self.assertLess(unit, ui)

    def test_a_unit_smoke_failure_does_not_skip_the_ui_step(self):
        """On scheduled and dispatched runs, the UI step runs after
        a failed unit step (any failed step still fails the job), and only a
        failed build or a cancelled run skips it."""
        gate = "if: ${{ !cancelled() && steps.build.outcome == 'success' && needs.plan.outputs.tests == 'true' }}"
        ui = _step_text(self._job_text("smoke"), "Run the curated UI smoke suite")
        self.assertIn(gate, ui)
        remove = _step_text(self._job_text("smoke"), "Remove the app before UI smoke")
        self.assertIn(gate, remove)
        unit = _step_text(self._job_text("smoke"), "Run the curated unit smoke classes")
        self.assertEqual(unit.count("if:"), 1, "the unit step runs only after a good build")
        self.assertIn("if: needs.plan.outputs.tests == 'true'", unit)
        # A failed step fails the job; only the cache saves may fail quietly
        # (an Actions cache outage is no verdict on the change).
        job = self._job_text("smoke")
        saves = _step_text(job, "Save the build cache")
        self.assertEqual(job.count("continue-on-error"), saves.count("continue-on-error"),
                         "a failed step must fail the job")

    def test_unit_smoke_step_runs_the_curated_classes_once_and_retries_no_test(self):
        unit = _step_text(self._job_text("smoke"), "Run the curated unit smoke classes")
        self.assertIn('UNIT_CLASSES: "${{ needs.plan.outputs.unit-csv }}"', unit)
        self.assertIn("-only-testing:ConduitTests/", unit)
        self.assertEqual(1, unit.count("xcodebuild test-without-building"),
                         "the curated unit classes are ONE invocation")
        for flag in ("-parallel-testing-enabled NO",
                     "-collect-test-diagnostics never",
                     "-test-timeouts-enabled YES",
                     '-default-test-execution-time-allowance "${UNIT_TEST_ALLOWANCE_S:-180}"'):
            self.assertIn(flag, unit)
        self.assertIn('UNIT_TEST_ALLOWANCE_S: "180"', unit)
        # A genuine assertion must FAIL the run: no Xcode-native retry, and no
        # job-level retry either. The one second invocation is for a
        # simulator runtime lost before any test ran, and only the recovery
        # script decides that.
        self.assertIn('bash scripts/ci-recover-lost-runtime.sh "$UNIT_SMOKE_LOG"', unit)
        self.assertNotIn("-test-iterations", unit)
        self.assertNotIn("-retry-tests-on-failure", unit)
        self.assertNotIn("smoke-retry-classes.py", unit)
        self.assertIn("::error title=unit smoke failures::", unit,
                      "the failing cases must reach an annotation")

    def test_a_pr_smoke_builds_only_its_selected_tests(self):
        """A PR's Smoke builds the ConduitTests files its selected classes need
        (smoke-test-sources.py): every test file recompiled on about three in
        four PR runs (2026-12-02). Pushes build every test, and a PR whose
        selection misses a helper builds every test from project.yml."""
        smoke = self._job_text("smoke")
        self.assertIn('if [ "$EVENT" = "pull_request" ] && [ -n "$UNIT_CLASSES" ]; then', smoke)
        self.assertIn("UNIT_CLASSES: ${{ needs.plan.outputs.unit-csv }}", smoke)
        self.assertIn('python3 scripts/smoke-test-sources.py --why --classes "$UNIT_CLASSES" '
                      '--overlay ci-smoke-project.yml', smoke)
        self.assertIn('echo "SMOKE_FULL_TESTS_SPEC=project.yml" >> "$GITHUB_ENV"', smoke)
        self.assertLess(smoke.index("smoke-test-sources.py"), smoke.index("bash scripts/ci-hosted-build.sh"))
        # The overlay includes project.yml relative to itself.
        self.assertNotIn("/ci-smoke-project.yml", smoke)
        self.assertIn("ci-smoke-project.yml", _read(os.path.join(REPO_ROOT, ".gitignore")))
        build = _read(os.path.join(REPO_ROOT, "scripts", "ci-build-for-testing.sh"))
        self.assertIn('xcodegen generate --spec "$SMOKE_FULL_TESTS_SPEC"', build)

    def test_smoke_job_builds_the_full_app(self):
        """Smoke builds the full app on every PR and push, so a PR starts from
        the build main's latest merge saved and recompiles only its change.
        The app-only build (project-tests.yml) restored last night's cache,
        so a PR recompiled the whole day's main: 682 s against 537 s to
        a finished build, medians of 2026-10-22..29."""
        smoke = self._job_text("smoke")
        self.assertIn("spec=project.yml\n", smoke)
        self.assertIn('xcodegen generate --spec "$spec"', smoke)
        self.assertNotIn("project-tests.yml\n", smoke)
        self.assertNotIn("ui-spec", self._workflow_text())
        self.assertIn("kind=full\n", smoke)
        self.assertNotIn("kind=slim", smoke)
        overlay = _read(os.path.join(REPO_ROOT, "project-tests.yml"))
        self.assertIn("- path: project.yml", overlay)
        self.assertIn("dependencies:REPLACE:", overlay)
        self.assertNotIn("- target:", overlay)

    def test_app_only_overlay_keeps_every_package(self):
        """project-tests.yml REPLACEs the Conduit target's dependencies, so it
        lists every package project.yml's Conduit target uses again: missing
        SwiftMath (#3580) failed every nightly unit and timing build on
        2026-11-30 with "Unable to resolve module dependency"."""
        def conduit_packages(path, key):
            # The Conduit target's own list under `key`, and nothing from any
            # other target: its block runs to the next target, the list to the
            # next key of the target (no PyYAML on the CI image).
            spec = _read(os.path.join(REPO_ROOT, path))
            targets = spec.split("\ntargets:\n", 1)[1]
            block = re.search(r"^  Conduit:\n(.*?)(?=^  \S|\Z)", targets, re.M | re.S)
            self.assertIsNotNone(block, f"{path} has a Conduit target")
            listed = re.search(r"^    " + re.escape(key) + r":\n((?:      .*\n|[ \t]*\n)*)",
                               block.group(1), re.M)
            self.assertIsNotNone(listed, f"{path}'s Conduit target has {key}")
            return set(re.findall(r"^      - package: (\S+)", listed.group(1), re.M))

        app_packages = conduit_packages("project.yml", "dependencies")
        self.assertIn("WebRTC", app_packages)
        self.assertEqual(app_packages, conduit_packages("project-tests.yml", "dependencies:REPLACE"))

    def test_smoke_job_builds_incrementally_and_pushes_save_the_full_build(self):
        """The smoke job restores the newest DerivedData it can reach (main's,
        and on a PR into pulse, linked-rooms or all-live that branch's) before
        building, and saves its own on every run (a push for later PRs, a PR
        for its own next push; always the full app), after a successful build,
        with the same path list (a different list is a different cache)."""
        text = self._job_text("smoke")
        _assert_cache_round_trip(self, text, "continue-on-error: true", "smoke", keys_script=True)
        # Both restores and the save, with one path list.
        self.assertEqual(3, text.count(CACHE_PATH))
        self.assertIn("BASE_SHA: ${{ github.event.pull_request.base.sha }}", text)
        # The old-layout restore runs only after the new keys matched nothing.
        legacy = _step_text(text, "Restore an older build cache")
        self.assertIn("steps.cache.outputs.cache-matched-key == ''", legacy)
        self.assertIn("restore-keys: ${{ steps.cache-key.outputs.legacy-keys }}", legacy)
        self.assertLess(text.index("id: cache\n"), text.index("id: cache-legacy"))
        build = _read(os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh"))
        self.assertIn("ci-normalize-mtimes.py", build)
        self.assertIn("IgnoreFileSystemDeviceInodeChanges", build)
        self.assertIn('[ "${GITHUB_ACTIONS:-}" = "true" ]', build,
                      "never restamp a developer checkout or change their Xcode defaults")
        self.assertIn('[ -d "$DERIVED_DATA_PATH/SourcePackages/checkouts" ] || return 0', build,
                      "-skipPackageUpdates only when the restored cache holds the checkout")
        self.assertIn('${package_flag:+"$package_flag"}', build)

    def test_a_stopped_build_is_never_saved_for_another_run(self):
        """A killed build's DerivedData loses the Swift driver's fingerprints:
        a run that restored one (#3565's `-unfinished-` save) recompiled 881-895
        app files on 19 of 26 such runs, and as main's newest entry it beat
        main's last finished build (2026-12-05)."""
        smoke = self._job_text("smoke")
        self.assertNotIn("unfinished", smoke)
        self.assertEqual(1, smoke.count("uses: actions/cache/save@"))
        build = _read(os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh"))
        self.assertNotIn('> "$LOG_DIR/budget-stopped"', build)

    def test_a_skipped_smoke_reports_no_tests(self):
        """A scheduled run with nothing new claims no coverage: the Test since
        step names no range and the selection summary is left out."""
        ci = _read(os.path.join(REPO_ROOT, ".github", "workflows", "ci.yml"))
        self.assertIn('[ "$fresh" = false ] || echo "- smoke tests cover', ci)
        summary = ci.split("- name: Smoke selection summary", 1)[1].split("run:", 1)[0]
        self.assertIn("if: steps.needs-build.outputs.smoke != 'false'", summary)

    def test_the_resume_stops_build_services_only_on_hosted_runners(self):
        """Before a budget-stopped build goes on, the leftover build
        service and compiler jobs are stopped, on hosted runners only: on a
        developer Mac they could be the user's own Xcode builds (#3295)."""
        build = _read(os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh"))
        helper = build[build.index("stop_build_services() {"):]
        helper = helper[:helper.index("\n}\n")]
        guard = helper.index('if [ "${GITHUB_ACTIONS:-}" = "true" ]; then')
        guard_end = helper.index("\n  fi")
        for name in ("SWBBuildService", "XCBBuildService", "swift-frontend"):
            kill = helper.index("pkill -x " + name)
            self.assertTrue(guard < kill < guard_end, name + " is stopped outside the hosted guard")
        self.assertEqual(3, build.count("pkill -x "), "only the helper stops build services")
        resume = build[build.index('if [ "$status" -eq 124 ]'):]
        self.assertLess(resume.index("stop_build_services"),
                        resume.index("XCODEBUILD_POLL_INTERVAL_S=2 run_build"))

    def test_a_failed_build_posts_its_source_errors(self):
        """A failed build posts its first source errors as annotations, which
        the API serves when the job log can't be read."""
        build = _read(os.path.join(SCRIPTS_DIR, "ci-build-for-testing.sh"))
        self.assertIn('echo "::error file=${file#"$PWD/"},line=$row,col=$col::$message"', build)
        # A message escapes % and a carriage return, as workflow commands need.
        self.assertIn('message="${rest//%/%25}"; message="${message//$\'\\r\'/%0D}"', build)
        self.assertLess(
            build.index("  annotate_source_errors\n"),
            build.index('echo "::error::build-for-testing failed'),
        )

    def test_no_shared_build_job_remains(self):
        text = self._workflow_text()
        self.assertFalse(
            any(line.startswith("  ") and line.strip() == "build:"
                for line in text.splitlines()),
            "the shared build job is gone: the smoke job builds for itself")
        self.assertNotIn("upload-artifact@v4\n        with:\n          name: build-products", text)

    def test_ui_smoke_step_runs_the_curated_classes(self):
        ui = _step_text(self._job_text("smoke"), "Run the curated UI smoke suite")
        self.assertIn('UI_CLASSES: "${{ needs.plan.outputs.ui-csv }}"', ui)
        self.assertIn("-only-testing:ConduitUITests/", ui)
        self.assertNotIn("-test-iterations", ui)
        self.assertNotIn("-retry-tests-on-failure", ui)
        self.assertIn("one targeted retry", ui,
                      "UI smoke absorbs exactly one runner-level flake, visibly")
        # A simulator lost before any UI test ran gets a new device for that
        # retry, its destination sourced before the retry runs (#3718).
        recover = ui.index('bash scripts/ci-recover-lost-runtime.sh "$UI_SMOKE_LOG"')
        self.assertLess(recover, ui.index("lost-runtime-destination.env"))
        self.assertLess(ui.index("lost-runtime-destination.env"), ui.index('"$RESULT_DIR/retry.xcresult"'))

    def test_smoke_steps_fail_closed_on_an_empty_selection(self):
        # With no -only-testing filter, xcodebuild runs the WHOLE suite.
        smoke = self._job_text("smoke")
        for step in ("Run the curated unit smoke classes", "Run the curated UI smoke suite"):
            self.assertIn("refusing to run unfiltered", _step_text(smoke, step),
                          f"{step} must refuse an empty selection")

    def test_every_hosted_invocation_skips_failure_diagnostics(self):
        # Xcode's on-failure default gathers a simulator payload under its own
        # 600s timeout (docs/CI.md): ten minutes of dead time per failed batch.
        for path in (WORKFLOW, NIGHTLY):
            text = _read(path)
            self.assertEqual(
                text.count("xcodebuild test-without-building"),
                text.count("-collect-test-diagnostics never \\"), path)

    def test_smoke_job_pins_the_simulator_destination(self):
        # A name-only destination lets xcodebuild pick the first of several
        # devices with that name; the shared ci-lib.sh helpers pin the UDID.
        preparation = _read(os.path.join(SCRIPTS_DIR, "ci-prepare-smoke.sh"))
        for needle in ("ci-lib.sh", "wait_for_destination_device",
                       "build_destination", "shutdown_own_simulator",
                       "LOG_DIR=", "export LOG_DIR"):
            self.assertIn(needle, preparation)
        smoke = self._job_text("smoke")
        for step in ("Run the curated unit smoke classes", "Run the curated UI smoke suite"):
            text = _step_text(smoke, step)
            self.assertIn('-destination "$DESTINATION"', text, step)
        self.assertNotIn("platform=iOS Simulator,name=", smoke,
                         "the smoke job must not hand xcodebuild an unpinned destination")

    def test_smoke_diagnostics_keep_both_logs(self):
        upload = _step_text(self._job_text("smoke"), "Upload hosted smoke diagnostics")
        self.assertIn("if: always()", upload)
        self.assertIn("ci-lane/unit-smoke.log", upload)
        self.assertIn("ci-lane/ui-smoke.log", upload)
        self.assertIn("UNIT_SMOKE_LOG: ci-lane/unit-smoke.log", self._job_text("smoke"))

    def test_the_self_test_job_runs_full_discovery_and_stays_required(self):
        text = self._job_text("self-test")
        self.assertNotIn("matrix", text)
        self.assertIn("python3 scripts/ci-self-test.py", text)
        self.assertIn("self-test]", self._job_text("ci-gate"))
        self.assertIn('--self-test "${{ needs.self-test.result }}"', self._job_text("ci-gate"))

    def test_ci_gate_requires_plan_smoke_and_self_test(self):
        gate = self._job_text("ci-gate")
        self.assertIn("needs: [plan, smoke, self-test]", gate)
        self.assertIn("if: always()", gate)
        self.assertIn("name: CI Gate", gate)
        self.assertIn('--plan "${{ needs.plan.result }}"', gate)
        self.assertIn('--smoke "${{ needs.smoke.result }}"', gate)
        # Without it every legitimately skipped smoke job fails the gate.
        self.assertIn('--smoke-needed "${{ needs.plan.outputs.smoke }}"', gate)
        self.assertIn("if: needs.plan.outputs.smoke != 'false'", self._job_text("smoke"))
        self.assertNotIn("needs.unit.", gate)
        self.assertNotIn("needs.ui-smoke.", gate)

    def test_no_write_only_build_metadata_artifact(self):
        self.assertNotIn("name: build-meta", self._workflow_text(),
                         "nothing consumes build-meta once the report job is gone")

    def test_no_lane_matrix_or_timing_history_machinery_remains(self):
        text = self._workflow_text()
        self.assertNotIn("fromJSON(needs.plan.outputs.matrix)", text)
        self.assertNotIn("fromJSON(needs.plan.outputs.ui-matrix)", text)
        # The only cache left is the build cache (DerivedData); the
        # timing-history cache is gone with its job.
        self.assertNotIn("timing-history", text)
        for obsolete in ("report:", "timing-history-update:", "unit-smoke:",
                         "unit:", "ui-smoke:"):
            self.assertFalse(
                any(line.startswith("  ") and line.strip() == obsolete
                    for line in text.splitlines()),
                f"obsolete job {obsolete!r} still present in ci.yml")

    def test_ci_gate_script_verdict_matches_spec_examples(self):
        spec = {
            ("success", "success", "success"): True,
            # No hosted job is ever legitimately skipped: a skip is always an
            # upstream failure cascade - and fails the gate.
            ("success", "skipped", "success"): False,
            ("success", "failure", "success"): False,
            ("success", "timed_out", "success"): False,
            ("success", "cancelled", "success"): False,
            ("success", "success", "failure"): False,
            ("failure", "skipped", "skipped"): False,
            ("cancelled", "success", "success"): False,
        }
        for (plan, smoke, self_test), expected in spec.items():
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "ci-gate.py"),
                 "--plan", plan, "--smoke", smoke, "--self-test", self_test],
                capture_output=True, text=True)
            self.assertEqual(
                proc.returncode == 0, expected,
                f"gate({plan},{smoke},{self_test}) -> {proc.stdout}")


class NightlyWorkflowTests(unittest.TestCase):
    def setUp(self):
        if not os.path.exists(NIGHTLY):
            self.skipTest("nightly.yml not present")
        self.text = _read(NIGHTLY)

    def test_nightly_never_runs_on_pull_requests(self):
        self.assertIn("schedule:", self.text)
        self.assertIn("workflow_dispatch:", self.text)
        self.assertNotIn("pull_request", self.text)

    def test_nightly_runs_full_unit_shards_timing_and_the_whole_ui_suite(self):
        self.assertEqual(_job_keys(NIGHTLY), ["plan", "unit", "timing", "ui"])
        plan = _job_text(NIGHTLY, "plan")
        self.assertIn("plan-tests.py hosted", plan)
        self.assertIn("--suite scripts/hosted-suite.json", plan)
        self.assertIn("nightly_unit_csv", plan)
        for output in ("unit-shards", "timing-csv", "ui-shards"):
            self.assertIn(f'{output}: "${{{{ steps.hosted.outputs.{output} }}}}"', plan)
        self.assertIn("fromJSON(needs.plan.outputs.unit-shards)", _job_text(NIGHTLY, "unit"))
        self.assertIn("fromJSON(needs.plan.outputs.ui-shards)", _job_text(NIGHTLY, "ui"))
        self.assertIn("repeat: [1, 2, 3]", _job_text(NIGHTLY, "timing"),
                      "each timing pass is its own job, so one never outgrows its ceiling")
        self.assertIn("-collect-test-diagnostics never", self.text)
        self.assertNotIn("-retry-tests-on-failure", self.text)
        self.assertNotIn("-test-iterations", self.text)

    def test_every_nightly_test_job_fails_closed_on_an_empty_selection(self):
        for job in ("unit", "timing", "ui"):
            self.assertIn("refusing to run unfiltered", _job_text(NIGHTLY, job), job)

    def test_unit_shards_run_one_shard_per_matrix_entry_in_sequential_batches(self):
        unit = _job_text(NIGHTLY, "unit")
        self.assertIn("needs: plan", unit)
        self.assertIn("fail-fast: false", unit,
                      "one failing shard must not cancel the other")
        self.assertIn('UNIT_CLASSES: "${{ matrix.classes }}"', unit)
        self.assertIn("UNIT_BATCH_SIZE", unit)
        self.assertIn("-only-testing:ConduitTests/", unit)
        self.assertIn("-test-timeouts-enabled YES", unit,
                      "a hung unit test must be killed, not burn the job ceiling")
        self.assertIn('-destination "$DESTINATION"', unit)
        self.assertNotIn("platform=iOS Simulator,name=", unit)
        self.assertNotIn("targeted retry", unit)
        self.assertIn("bash scripts/ci-hosted-build.sh", unit)
        self.assertIn("xcodegen generate --spec project-tests.yml", unit)

    def test_timing_repeats_build_slim_and_only_restore_the_cache(self):
        """The timing families are ConduitTests classes: they build the
        app-only project from the slim cache the unit shards save, and never
        save it themselves. A clean full build outran the 1200 s budget
        beside the unit shards (2026-11-09 and 11-11)."""
        timing = _job_text(NIGHTLY, "timing")
        self.assertIn("xcodegen generate --spec project-tests.yml", timing)
        self.assertIn("SPEC: project-tests.yml", timing)
        self.assertIn("uses: actions/cache/restore@v5", timing)
        self.assertNotIn("actions/cache/save", timing)
        self.assertLess(timing.index("actions/cache/restore@v5"),
                        timing.index("bash scripts/ci-hosted-build.sh"),
                        "the cache is restored before the build")
        self.assertIn("            ${{ steps.cache-key.outputs.prefix }}-\n"
                      "            ${{ steps.cache-key.outputs.xcode-prefix }}-\n", timing)

    def test_ui_shards_restore_the_full_build_smoke_saves(self):
        """The UI shards build the full app (project.yml), which ci.yml's
        smoke job saves on every push to main, so they restore it and never
        save. Clean, two of three outran the 1800 s budget beside the other
        nightly jobs (2026-11-20)."""
        ui = _job_text(NIGHTLY, "ui")
        self.assertIn("run: xcodegen generate\n", ui)
        self.assertIn("kind=full", ui)
        self.assertIn("uses: actions/cache/restore@v5", ui)
        self.assertIn(CACHE_PATH, ui, "the path list smoke saves; another is another cache")
        self.assertNotIn("actions/cache/save", ui)
        self.assertLess(ui.index("actions/cache/restore@v5"),
                        ui.index("bash scripts/ci-hosted-build.sh"),
                        "the cache is restored before the build")
        self.assertIn("--event push --sha \"$SHA\"", ui, "the push keys smoke saves under on main")
        self.assertIn("key: ${{ steps.cache-key.outputs.key }}\n"
                      "          restore-keys: ${{ steps.cache-key.outputs.restore-keys }}\n", ui)
        smoke = _job_text(WORKFLOW, "smoke")
        self.assertIn("kind=full", smoke)
        self.assertIn(CACHE_PATH, smoke)
        self.assertIn("spec=project.yml\n", smoke)

    def test_unit_shard_one_saves_the_slim_build_cache_on_main(self):
        """The nightly unit shards build project-tests.yml and restore the
        slim cache; shard 1 saves it on main. Smoke builds the full app."""
        unit = _job_text(NIGHTLY, "unit")
        _assert_cache_round_trip(self, unit, "matrix.shard == 1", "nightly unit")
        self.assertIn("SPEC: project-tests.yml", unit)
        self.assertIn("&& github.ref == 'refs/heads/main'\n", unit,
                      "only main's builds may be saved")

    def test_nightly_documents_the_release_validation_path(self):
        self.assertIn("release", self.text.split("\non:\n")[0])


class ScreenshotWorkflowTests(unittest.TestCase):
    """app-store-screenshots.yml runs a downloaded Hermes, its plugins and
    Homebrew packages; none of that may share a job with a token that can
    write to the repository."""

    def setUp(self):
        if not os.path.exists(SCREENSHOTS):
            self.skipTest("app-store-screenshots.yml not present")
        self.text = _read(SCREENSHOTS)

    def test_the_workflow_only_reads_by_default(self):
        self.assertTrue("\npermissions:\n  contents: read\n" in self.text,
                        "the workflow-wide token must be read-only")

    def test_only_a_job_that_runs_nothing_it_checked_out_or_installed_writes(self):
        default_writes = "\npermissions:\n  contents: write\n" in self.text
        writers = [key for key in _job_keys(SCREENSHOTS)
                   if "contents: write" in _job_text(SCREENSHOTS, key)
                   or (default_writes and "permissions:" not in _job_text(SCREENSHOTS, key))]
        self.assertTrue(writers, "nothing publishes the screenshot refs")
        for key in writers:
            text = _job_text(SCREENSHOTS, key)
            for runs_code in ("actions/checkout", "scripts/", "brew install", "pip install"):
                self.assertFalse(runs_code in text, f"{key} can write and runs {runs_code}")

    def test_the_token_is_never_part_of_a_url_or_script(self):
        self.assertFalse("x-access-token:${{" in self.text, "the token is in a push URL")
        for key in _job_keys(SCREENSHOTS):
            for line in _job_text(SCREENSHOTS, key).splitlines():
                if "${{ github.token }}" in line:
                    self.assertRegex(line, r"^\s+[A-Z_]+: \$\{\{ github\.token \}\}$", key)


class WorkflowExpressionTests(unittest.TestCase):
    """GitHub rejects a workflow file whose ${{ }} expressions don't parse, and
    the run then fails before any job starts. Expressions have no arithmetic,
    which is how `strategy.job-index + 1` in a job name broke both workflows."""

    def test_no_arithmetic_inside_expressions(self):
        for path in (WORKFLOW, NIGHTLY):
            text = _read(path)
            for expr in re.findall(r"\$\{\{(.*?)\}\}", text):
                self.assertNotRegex(expr, r"[+/]|\s-\s",
                                    f"{path}: arithmetic in expression '${{{{{expr}}}}}'")

    def test_shard_matrices_carry_one_based_shard_numbers(self):
        text = _read(NIGHTLY)
        for output in ("unit-shards", "ui-shards"):
            self.assertIn(f"include: ${{{{ fromJSON(needs.plan.outputs.{output}) }}}}", text)
        self.assertEqual(2, text.count("(shard ${{ matrix.shard }})"))
        self.assertEqual(2, text.count("map({shard: (.key + 1), classes: .value})"))

    def test_every_needs_output_is_declared_by_the_plan_job(self):
        """A typo in needs.plan.outputs.<name> expands to an empty string,
        which the test steps would then refuse - or a matrix that fails to
        parse. Every output a workflow reads must be one its plan declares."""
        for path in (WORKFLOW, NIGHTLY):
            text = _read(path)
            plan = _job_text(path, "plan")
            declared = set(re.findall(r"^      ([a-z0-9-]+): \"\$\{\{ steps\.", plan, re.M))
            used = set(re.findall(r"needs\.plan\.outputs\.([a-z0-9-]+)", text))
            self.assertTrue(used, path)
            self.assertLessEqual(used, declared, path)

    def test_every_step_reference_names_a_step_of_the_same_job(self):
        for path in (WORKFLOW, NIGHTLY):
            for job in _job_keys(path):
                text = _job_text(path, job)
                ids = set(re.findall(r"^\s+id: ([a-z0-9-]+)$", text, re.M))
                for ref in re.findall(r"steps\.([a-z0-9-]+)\.", text):
                    self.assertIn(ref, ids, f"{path} job {job}: steps.{ref} has no step")


class HostedSelectionTests(unittest.TestCase):
    """plan-tests.py hosted: every unit class lands in exactly one nightly unit
    shard or the nightly-only timing list, every UI class in one nightly UI
    shard, and a stale nightly name fails the plan. With the PR gate down to
    the smoke classes, this partition is what keeps any test from dropping
    out of both workflows."""

    HOSTED_SUITE = os.path.join(SCRIPTS_DIR, "hosted-suite.json")

    def _run(self, suite_path, out_path=None):
        args = [sys.executable, os.path.join(SCRIPTS_DIR, "plan-tests.py"),
                "hosted", "--repo-root", REPO_ROOT, "--suite", suite_path]
        if out_path:
            args += ["--out", out_path]
        return subprocess.run(args, capture_output=True, text=True)

    def _write(self, tmp, doc):
        path = os.path.join(tmp, "hosted.json")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump(doc, fh)
        return path

    def test_shipped_suite_partitions_the_whole_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out.json")
            proc = self._run(self.HOSTED_SUITE, out)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            with open(out, encoding="utf-8") as fh:
                doc = json.load(fh)
        with open(self.HOSTED_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        shard_classes = [c for csv in doc["unit_shards"] for c in csv.split(",")]
        nightly = doc["nightly_unit_csv"].split(",")
        self.assertEqual(len(doc["unit_shards"]), suite["unit_shards"])
        self.assertEqual(len(shard_classes), len(set(shard_classes)))
        self.assertFalse(set(shard_classes) & set(nightly))
        self.assertEqual(len(shard_classes) + len(nightly), doc["inventory_unit"])
        ui_classes = [c for csv in doc["ui_shards"] for c in csv.split(",")]
        self.assertEqual(len(ui_classes), len(set(ui_classes)))
        self.assertEqual(len(ui_classes), doc["inventory_ui"])
        self.assertEqual(len(doc["ui_shards"]), suite["nightly_ui_shards"])

    def test_every_smoke_class_also_runs_in_a_nightly_shard(self):
        """The smoke classes are a sample of the nightly suite, not a carve-out
        from it: each one is also in a nightly unit or UI shard."""
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "out.json")
            proc = self._run(self.HOSTED_SUITE, out)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            with open(out, encoding="utf-8") as fh:
                doc = json.load(fh)
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            smoke = json.load(fh)
        shard_classes = {c for csv in doc["unit_shards"] for c in csv.split(",")}
        ui_classes = {c for csv in doc["ui_shards"] for c in csv.split(",")}
        self.assertLessEqual({t.split("/")[0] for t in smoke["unit"]}, shard_classes)
        self.assertLessEqual({t.split("/")[0] for t in smoke["ui"]}, ui_classes)

    def test_a_stale_nightly_class_fails_the_selection(self):
        with open(self.HOSTED_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        suite["nightly_only_unit"] = suite["nightly_only_unit"] + ["NoSuchClassTests"]
        with tempfile.TemporaryDirectory() as tmp:
            proc = self._run(self._write(tmp, suite))
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("NoSuchClassTests", proc.stdout)

    def test_an_unknown_schema_version_fails_the_selection(self):
        with open(self.HOSTED_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        suite["schema_version"] = 2
        with tempfile.TemporaryDirectory() as tmp:
            proc = self._run(self._write(tmp, suite))
        self.assertNotEqual(proc.returncode, 0)

    def test_a_non_positive_shard_count_fails_the_selection(self):
        with open(self.HOSTED_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        for bad in (0, -1, "2", True):
            suite["unit_shards"] = bad
            with tempfile.TemporaryDirectory() as tmp:
                proc = self._run(self._write(tmp, suite))
            self.assertNotEqual(proc.returncode, 0, repr(bad))


class SmokeSelectionTests(unittest.TestCase):
    """The hosted suite selection is a checked-in list, so its integrity is a
    contract: every class must exist, and the split must be visible."""

    def _run_smoke(self, suite_path, out_path=None):
        args = [sys.executable, os.path.join(SCRIPTS_DIR, "plan-tests.py"),
                "smoke", "--repo-root", REPO_ROOT, "--suite", suite_path]
        if out_path:
            args += ["--out", out_path]
        return subprocess.run(args, capture_output=True, text=True)

    def test_shipped_smoke_suite_validates_against_the_inventory(self):
        self.assertTrue(os.path.exists(SMOKE_SUITE), "smoke-suite.json missing")
        proc = self._run_smoke(SMOKE_SUITE)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("smoke selection OK", proc.stdout)
        self.assertIn("not in the smoke set", proc.stdout)

    def test_shipped_smoke_suite_never_names_a_timing_family(self):
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        with open(os.path.join(SCRIPTS_DIR, "hosted-suite.json"), encoding="utf-8") as fh:
            nightly_only = set(json.load(fh)["nightly_only_unit"])
        # The timing/performance/dormancy families run with repeats in the
        # nightly workflow (docs/CI.md): running them in the smoke job would
        # re-litigate timing-sensitive suites on every PR's shared runner.
        timing_families = {
            "TranscriptPerformanceFixtureTests",
            "TranscriptPerfLedgerContractTests",
            "LongContextScalingFixtureTests",
            "SettledMessageIsolationTests",
            "MarkdownRichContentHostedTests",
        }
        self.assertLessEqual(timing_families, nightly_only)
        self.assertFalse(
            nightly_only & {t.split("/")[0] for t in suite.get("unit") or []},
            "a nightly-only timing family must not be in the smoke set")
        self.assertFalse(nightly_only & set(suite.get("source_contracts") or []))
        self.assertFalse(nightly_only & {t.split("/")[0] for t in suite.get("ui") or []})

    def test_a_nonexistent_class_fails_the_selection(self):
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        suite["unit"] = list(suite["unit"]) + ["NoSuchTestsHere"]
        with tempfile.TemporaryDirectory() as tmp:
            bogus = os.path.join(tmp, "suite.json")
            with open(bogus, "w", encoding="utf-8") as fh:
                json.dump(suite, fh)
            proc = self._run_smoke(bogus)
        self.assertNotEqual(proc.returncode, 0,
                            "a renamed/deleted class must fail the plan job")
        self.assertIn("NoSuchTestsHere", proc.stdout)

    def test_a_duplicated_class_fails_the_selection(self):
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        suite["unit"] = list(suite["unit"]) + [suite["unit"][0]]
        with tempfile.TemporaryDirectory() as tmp:
            bogus = os.path.join(tmp, "suite.json")
            with open(bogus, "w", encoding="utf-8") as fh:
                json.dump(suite, fh)
            proc = self._run_smoke(bogus)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("twice", proc.stdout)

    def test_a_whole_class_entry_fails_the_selection(self):
        # A class grows with every test added to it, and the PR gate with it:
        # the curated lists pin single tests.
        def mutate(suite):
            suite["unit"] = list(suite["unit"]) + ["ProfileDiscoveryTests"]

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Class/testMethod", proc.stdout)

    def test_a_renamed_test_fails_the_selection(self):
        def mutate(suite):
            suite["ui"] = list(suite["ui"]) + ["ProfilePickerUITests/testNoSuchThing"]
            suite["max_ui_tests"] = len(suite["ui"])

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("has no test method testNoSuchThing()", proc.stdout)

    def test_a_list_over_its_cap_fails_the_selection(self):
        for key, cap in (("unit", "max_unit_tests"), ("ui", "max_ui_tests")):
            with self.subTest(key=key):
                def mutate(suite, cap=cap, key=key):
                    suite[cap] = len(suite[key]) - 1

                proc = self._run_smoke_with(mutate)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn("over its cap", proc.stdout)
                self.assertIn(cap, proc.stdout)

    def test_a_pinned_timing_family_test_fails_the_selection(self):
        with open(os.path.join(SCRIPTS_DIR, "hosted-suite.json"), encoding="utf-8") as fh:
            family = json.load(fh)["nightly_only_unit"][0]
        method = None
        for dirpath, _, files in os.walk(os.path.join(REPO_ROOT, "ConduitTests")):
            for f in files:
                with open(os.path.join(dirpath, f), encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
                m = re.search(r"^(?:final )?class " + family + r"\b.*?^    func (test\w+)\(\)",
                              text, re.M | re.S)
                if m:
                    method = m.group(1)
        self.assertTrue(method, family)

        def mutate(suite):
            suite["unit"] = list(suite["unit"])[:-1] + [f"{family}/{method}"]

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("nightly-only timing family", proc.stdout)

    def test_a_missing_cap_fails_the_selection(self):
        def mutate(suite):
            suite.pop("max_ui_tests")

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("max_ui_tests", proc.stdout)

    def _run_smoke_with(self, mutate):
        """Run `smoke` against a copy of the shipped suite after `mutate`."""
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        mutate(suite)
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "suite.json")
            with open(path, "w", encoding="utf-8") as fh:
                json.dump(suite, fh)
            return self._run_smoke(path)

    def test_a_class_in_the_wrong_target_fails_the_selection(self):
        # Validating against the union of both inventories would let a class
        # moved between ConduitTests/ and ConduitUITests/ through, and the smoke
        # job would then filter it against the wrong bundle - running zero tests
        # for it while the plan job reported success.
        def mutate(suite):
            suite["unit"] = list(suite["unit"]) + [
                "ConnectionSetupUITests/testWizardAdvancesThroughQuestionsToTailscaleBranchAndBack"]

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("ConnectionSetupUITests is not a unit test class", proc.stdout)

    def test_a_missing_target_key_fails_the_selection(self):
        def mutate(suite):
            suite.pop("ui")

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("must declare", proc.stdout)

    def test_an_empty_target_list_fails_the_selection(self):
        def mutate(suite):
            suite["ui"] = []

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)

    def test_a_non_class_name_entry_fails_the_selection(self):
        def mutate(suite):
            suite["unit"] = list(suite["unit"]) + ["Not A Class"]

        proc = self._run_smoke_with(mutate)
        self.assertNotEqual(proc.returncode, 0)

    def test_a_failing_selection_writes_no_output_file(self):
        # The plan job's `jq -r '.unit_csv' smoke.json` must never read a stale
        # or partially written selection: a failed validation writes nothing.
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "smoke.json")
            with open(SMOKE_SUITE, encoding="utf-8") as fh:
                suite = json.load(fh)
            suite.pop("ui")
            bogus = os.path.join(tmp, "suite.json")
            with open(bogus, "w", encoding="utf-8") as fh:
                json.dump(suite, fh)
            proc = self._run_smoke(bogus, out_path=out)
            self.assertNotEqual(proc.returncode, 0)
            self.assertFalse(os.path.exists(out),
                             "a failed selection must not leave a selection file")

    def test_selection_output_feeds_the_smoke_jobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "smoke.json")
            proc = self._run_smoke(SMOKE_SUITE, out_path=out)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            with open(out, encoding="utf-8") as fh:
                doc = json.load(fh)
            self.assertTrue(doc["unit_csv"])
            self.assertEqual(doc["unit_csv"].split(","), doc["unit"])
            self.assertEqual(doc["ui_csv"].split(","), doc["ui"])
            self.assertEqual(
                doc["delegated_unit"] + len({t.split("/")[0] for t in doc["unit"]}),
                doc["inventory_unit"])
            summary = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "smoke-summary.py"),
                 "--selection", out],
                capture_output=True, text=True)
        self.assertEqual(summary.returncode, 0, summary.stderr)
        self.assertIn("Hosted CI selection", summary.stdout)
        self.assertIn("nightly workflow", summary.stdout)
        # A PR or push runs no smoke test, so the summary never says it did.
        self.assertIn("pinned UI tests (scheduled runs only)", summary.stdout)
        self.assertIn("UI (scheduled runs only): ", summary.stdout)
        self.assertIn("A PR or push run builds only", summary.stdout)

    def _changed_selection(self, changed, mutate=None, extra=()):
        """Run `smoke --changed-files` on the shipped (or mutated) suite and
        return (proc, selection document or None)."""
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        if mutate:
            mutate(suite)
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "suite.json")
            with open(path, "w", encoding="utf-8") as fh:
                json.dump(suite, fh)
            listing = os.path.join(tmp, "changed.txt")
            with open(listing, "w", encoding="utf-8") as fh:
                fh.write("\n".join(changed) + "\n")
            out = os.path.join(tmp, "smoke.json")
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "plan-tests.py"),
                 "smoke", "--repo-root", REPO_ROOT, "--suite", path,
                 "--out", out, "--changed-files", listing,
                 "--hosted-suite", os.path.join(SCRIPTS_DIR, "hosted-suite.json"),
                 "--baseline", os.path.join(SCRIPTS_DIR, "test-timings.json"), *extra],
                capture_output=True, text=True)
            doc = None
            if os.path.exists(out):
                with open(out, encoding="utf-8") as fh:
                    doc = json.load(fh)
        return proc, doc

    def test_ci_passes_the_change_to_the_smoke_selection(self):
        plan = _step_text(_job_text(WORKFLOW, "plan"),
                          "Select the hosted smoke suite")
        self.assertIn('--changed-from "$SINCE"', plan)
        since = _step_text(_job_text(WORKFLOW, "plan"), "Test since")
        self.assertIn("since=HEAD^1", since,
                      "a PR or push reads its own change: the files a PR compiles")

    def test_no_pr_or_push_boots_a_simulator(self):
        """Eric, 2026-12-05 and again 2026-12-24: a PR's and a push's Smoke
        build and nothing else, whatever they change. Only scheduled, nightly
        and dispatched runs boot a simulator or run a test on one. #5096 made
        an exception for guest PRs and rewrote this test to allow it; most PRs
        then took two to three times as long for four days. If your change
        fails here, put the test in the scheduled run or the Nightly instead:
        an exception is Eric's to make, so ask him before editing this."""
        folder = os.path.join(REPO_ROOT, ".github", "workflows")
        macs = []
        for name in sorted(os.listdir(folder)):
            path = os.path.join(folder, name)
            text = _read(path)
            self.assertIn("\non:\n", text, f"{name}: can't read its triggers")
            triggers = text.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
            if not re.search(r"^  (pull_request|pull_request_target|push|merge_group):", triggers, re.M):
                continue
            for key in _job_keys(path):
                runner = re.search(r"^    runs-on: (.*)$", _job_text(path, key), re.M)
                if runner and not runner.group(1).startswith("ubuntu"):
                    macs.append((name, key))
        self.assertEqual(macs, [("ci.yml", "smoke")], "the only Mac job a PR or a push starts")

        # In that job, whatever boots or uses a simulator waits for `tests`...
        steps = re.split(r"\n(?=      - )", self._smoke_code())
        gated = []
        for step in steps:
            name = step.strip().splitlines()[0]
            if re.search(r"simctl (?!list)|xcodebuild\b.*\btest|ci-prepare-smoke|ci-confirm-boot"
                         r"|ci-recover-lost-runtime", step):
                condition = re.search(r"^        if: (.*)$", step, re.M)
                self.assertIsNotNone(condition, name)
                self.assertIn("needs.plan.outputs.tests == 'true'", condition.group(1), name)
                self.assertNotIn("||", condition.group(1), name)
                gated.append(name)
        self.assertEqual(len(gated), 3, gated)
        build = [step for step in steps if "bash scripts/ci-hosted-build.sh" in step]
        self.assertEqual(len(build), 1)
        self.assertIn("SMOKE_BOOT: ${{ needs.plan.outputs.tests == 'true' && '1' || '0' }}", build[0])

        # ...which only a scheduled or dispatched run sets.
        plan = _job_text(WORKFLOW, "plan")
        self.assertIn('tests: "${{ steps.tests.outputs.tests }}"', plan)
        since = _step_text(plan, "Test since")
        self.assertIn("tests=false\n", since)
        self.assertEqual(since.count("tests=true"), 1)
        self.assertRegex(since, r'if \[ "\$EVENT" = "schedule" \] \|\| \[ "\$EVENT" = "workflow_dispatch" \]; then\n'
                                r"\s+tests=true\n")
        self.assertIn("schedule:", _read(WORKFLOW))
        self.assertIn("workflow_dispatch:", _read(WORKFLOW))

    def _smoke_code(self):
        """The Smoke job without its comments, which name what it must not do."""
        return "\n".join(line for line in _job_text(WORKFLOW, "smoke").splitlines()
                         if not line.lstrip().startswith("#"))

    def test_the_smoke_job_reads_no_secret(self):
        """It builds a fork's PR once the PR has the run-review label."""
        smoke = _job_text(WORKFLOW, "smoke")
        self.assertNotIn("secrets.", smoke)
        self.assertIn("persist-credentials: false", smoke)

    def test_source_contracts_always_join_the_unit_invocation(self):
        proc, doc = self._changed_selection([])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        for name in ("AccessibilityLabelAuditTests", "LogRedactionTests"):
            self.assertIn(name, doc["unit"])
            self.assertIn(name, doc["unit_csv"].split(","))
        self.assertEqual(doc["changed_unit"], [])

    def test_a_changed_test_file_adds_its_classes(self):
        proc, doc = self._changed_selection(["ConduitTests/SessionPresentationCacheTests.swift"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("SessionPresentationCacheTests", doc["changed_unit"])
        self.assertEqual(doc["unit_csv"].split(","), doc["unit"])
        self.assertEqual(doc["delegated_unit"] + len({t.split("/")[0] for t in doc["unit"]}),
                         doc["inventory_unit"])

    def test_a_changed_pinned_class_runs_whole_instead_of_its_pinned_tests(self):
        proc, doc = self._changed_selection(["ConduitTests/BotModeTests.swift"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("BotModeTests", doc["changed_unit"])
        self.assertIn("BotModeTests", doc["unit"])
        self.assertFalse([t for t in doc["unit"] if t.startswith("BotModeTests/")])
        self.assertTrue([t for t in doc["curated_unit"] if t.startswith("BotModeTests/")])
        self.assertEqual(doc["replaced_unit"],
                         [t for t in doc["curated_unit"] if t.startswith("BotModeTests/")])

    def test_a_changed_app_file_adds_its_namesake_tests(self):
        proc, doc = self._changed_selection(
            ["Conduit/Services/ServerSignOut.swift", "README.md",
             "ConduitUITests/ConnectionSetupUITests.swift"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(doc["changed_unit"], ["ServerSignOutTests"])
        self.assertNotIn("ConnectionSetupUITests", doc["unit"])

    def test_a_changed_app_file_adds_its_stems_family(self):
        proc, doc = self._changed_selection(
            ["Conduit/Services/AppState+PendingSend.swift"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        # #1154 changed AppState.swift and broke an AppState class, which
        # then failed only at night: an AppState extension brings in its
        # family, cheapest first, as far as the budget reaches. With the
        # baseline measured (#2666) the 35 s AppStateChatResumeTests no
        # longer fits beside its cheaper siblings and runs at night.
        self.assertIn("AppStateMultiDashboardTests", doc["changed_unit"])
        self.assertIn("AppStateChatResumeTests", doc["changed_skipped"])
        self.assertGreaterEqual(len(doc["changed_unit"]), 5)
        for name in doc["changed_unit"]:
            self.assertTrue(name.startswith("AppState"), name)
        with open(os.path.join(SCRIPTS_DIR, "test-timings.json"), encoding="utf-8") as fh:
            baseline = json.load(fh)["classes"]
        with open(os.path.join(SCRIPTS_DIR, "smoke-suite.json"), encoding="utf-8") as fh:
            budget = json.load(fh)["changed_budget_s"]
        self.assertLessEqual(sum(baseline.get(n, 3.0) for n in doc["changed_unit"]), budget)

    def test_a_family_member_does_not_crowd_out_the_changes_own_class(self):
        def mutate(suite):
            suite["changed_max_classes"] = 1
        proc, doc = self._changed_selection(
            ["Conduit/Services/AppState.swift",
             "ConduitTests/SessionPresentationCacheTests.swift"], mutate)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(doc["changed_unit"], ["SessionPresentationCacheTests"])
        self.assertIn("AppStateChatResumeTests", doc["changed_skipped"])

    def test_a_heavy_own_class_still_runs_before_a_family_member(self):
        def mutate(suite):
            suite["changed_budget_s"] = 0.5
        proc, doc = self._changed_selection(
            ["Conduit/Services/AppState.swift",
             "ConduitTests/DashboardTicketBridgeTests.swift"], mutate)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("DashboardTicketBridgeTests", doc["changed_unit"])
        self.assertIn("runs anyway", proc.stdout)

    def test_a_family_only_change_still_runs_one_class(self):
        def mutate(suite):
            suite["changed_budget_s"] = 0
        proc, doc = self._changed_selection(
            ["Conduit/Services/AppState.swift"], mutate)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(doc["changed_unit"]), 1)
        self.assertTrue(doc["changed_unit"][0].startswith("AppState"))

    def test_a_changed_timing_family_stays_nightly_only(self):
        proc, doc = self._changed_selection(
            ["ConduitTests/LongContextScalingFixtureTests.swift"])
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("LongContextScalingFixtureTests", doc["unit"])

    def test_changed_classes_over_the_budget_are_left_to_nightly(self):
        def mutate(suite):
            suite["changed_budget_s"] = 0
        proc, doc = self._changed_selection(
            ["ConduitTests/SessionPresentationCacheTests.swift",
             "ConduitTests/DashboardTicketBridgeTests.swift"], mutate)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        # The cheapest still runs, so a change always gets one of its own.
        self.assertEqual(doc["changed_unit"], ["SessionPresentationCacheTests"])
        self.assertEqual(doc["changed_skipped"], ["DashboardTicketBridgeTests"])
        self.assertIn("classes related to this change left to nightly", proc.stdout)

    def test_a_class_a_run_always_runs_is_counted_and_takes_no_budget(self):
        """The guest tests of a scheduled run: in the summary's counts, never
        listed as left to nightly, and no changed class loses its place."""
        def mutate(suite):
            suite["changed_budget_s"] = 0
        proc, doc = self._changed_selection(
            ["ConduitTests/GuestAccessTests.swift",
             "ConduitTests/SessionPresentationCacheTests.swift"], mutate,
            ("--always", "GuestAccessTests"))
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(doc["always_unit"], ["GuestAccessTests"])
        self.assertEqual(doc["changed_unit"], ["SessionPresentationCacheTests"])
        self.assertEqual(doc["changed_skipped"], [])
        self.assertEqual(doc["unit"].count("GuestAccessTests"), 1)
        self.assertEqual(doc["unit_csv"].split(","), doc["unit"])
        self.assertEqual(doc["delegated_unit"] + len({t.split("/")[0] for t in doc["unit"]}),
                         doc["inventory_unit"])
        proc, _ = self._changed_selection([], None, ("--always", "NoSuchTests"))
        self.assertEqual(proc.returncode, 1)
        self.assertIn("NoSuchTests", proc.stdout)

    def test_changed_classes_are_capped_by_count(self):
        def mutate(suite):
            suite["changed_max_classes"] = 1
        proc, doc = self._changed_selection(
            ["ConduitTests/SessionPresentationCacheTests.swift",
             "Conduit/Services/ServerSignOut.swift"], mutate)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(len(doc["changed_unit"]), 1)
        self.assertEqual(len(doc["changed_skipped"]), 1)

    def test_shipped_smoke_invocation_fits_a_nightly_batch(self):
        with open(SMOKE_SUITE, encoding="utf-8") as fh:
            suite = json.load(fh)
        # Counted in classes, as nightly batches are: the pinned tests come
        # from a few classes.
        total = (len({t.split("/")[0] for t in suite["unit"]})
                 + len(suite.get("source_contracts", []))
                 + suite.get("changed_max_classes", 0))
        self.assertLessEqual(total, 45, "nightly.yml runs unit batches of 45")

    def test_an_unreadable_hosted_suite_adds_no_changed_classes(self):
        with tempfile.TemporaryDirectory() as tmp:
            listing = os.path.join(tmp, "changed.txt")
            with open(listing, "w", encoding="utf-8") as fh:
                fh.write("ConduitTests/LongContextScalingFixtureTests.swift\n")
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "plan-tests.py"),
                 "smoke", "--repo-root", REPO_ROOT, "--suite", SMOKE_SUITE,
                 "--changed-files", listing,
                 "--hosted-suite", os.path.join(tmp, "missing.json")],
                capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertNotIn("changed unit classes added", proc.stdout)
        self.assertIn("no changed classes added", proc.stdout + proc.stderr)

    def test_an_unknown_source_contract_fails_the_selection(self):
        def mutate(suite):
            suite["source_contracts"] = ["NoSuchAuditTests"]
        proc, doc = self._changed_selection([], mutate)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("NoSuchAuditTests", proc.stdout)
        self.assertIsNone(doc)

    def test_smoke_summary_rejects_an_empty_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = os.path.join(tmp, "empty.json")
            with open(empty, "w", encoding="utf-8") as fh:
                json.dump({"unit": [], "ui": [], "inventory_unit": 3,
                           "inventory_ui": 0}, fh)
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "smoke-summary.py"),
                 "--selection", empty],
                capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0,
                            "a smoke gate with no unit classes must not pass "
                            "silently")

    def test_smoke_summary_rejects_an_empty_ui_selection(self):
        with tempfile.TemporaryDirectory() as tmp:
            doc = os.path.join(tmp, "no-ui.json")
            with open(doc, "w", encoding="utf-8") as fh:
                json.dump({"unit": ["SomeExistingTests"], "ui": [],
                           "inventory_unit": 3, "inventory_ui": 0}, fh)
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "smoke-summary.py"),
                 "--selection", doc],
                capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0,
                            "a smoke gate with no UI classes must not pass "
                            "silently")

    def test_smoke_summary_tolerates_absent_counts(self):
        # Hand-built fixture: the summary must render, not print "None".
        with tempfile.TemporaryDirectory() as tmp:
            doc = os.path.join(tmp, "min.json")
            with open(doc, "w", encoding="utf-8") as fh:
                json.dump({"unit": ["SomeExistingTests"], "ui": ["OtherUITests"]}, fh)
            proc = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "smoke-summary.py"),
                 "--selection", doc],
                capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertNotIn("None", proc.stdout)


if __name__ == "__main__":
    unittest.main()
