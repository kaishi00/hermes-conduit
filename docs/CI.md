# CI — GitHub-hosted CI is the merge gate (CI v5)

**As of 2026-09-30, GitHub-hosted CI is the only merge gate.** No merge or
release needs a Mac result. The Mac local gate it replaced (`local-ci-gate.sh`,
`local-gate.py`, `ci-test-lane.sh`, `ci-gate-lock.sh` and their tests) was
deleted on 2026-10-25; git history has it, and this document's history before
that date describes it.

## CI v5 at a glance

CI v5 pairs CI v3's lightweight merge gate with CI v4's comprehensive
coverage, moved to the nightly run. CI v4 ran three macOS jobs on every PR and
every push to `main` (two unit shards with every unit class, plus UI smoke),
about 18 minutes per run, and with GitHub's limit of 5 concurrent macOS jobs
per account, waiting for a runner had become the main cost.

| Workflow | When | What runs | Gates a merge? |
|---|---|---|---|
| `.github/workflows/ci.yml` | every PR and every push to `main`, `linked-rooms` or `all-live` (each of those branches runs its own copy) | the Linux validation and CI-tooling self-test, and **one macOS job** (`Smoke`, left out of a docs-only PR or one-commit docs-only push, and [held on a fork's PR](#fork-prs-and-the-mac)) that builds the app and its test targets once, with no simulator and no tests, whatever the PR changes ([Tests every 3 hours](#tests-every-3-hours)) | yes, through the single `CI Gate` check |
| `.github/workflows/ci.yml`, scheduled | every 3 hours on `main`, dispatched by a timer on the Hermes host at :11 past 00, 03, ... UTC ([scripts/nightly-timer/](../scripts/nightly-timer/README.md)) with its own cron (:41) as a backup, either skipped when the run on `main` before it tested the same head (passed, failed or hit its timeout), and on demand (Actions > CI > Run workflow, any branch) | the same build, then on a booted simulator the pinned unit smoke tests, `GuestAccessTests`, the unit classes the merges since that run touched, and the pinned UI smoke tests | no; whoever merged a break fixes `main` forward |
| `.github/workflows/nightly.yml` | nightly on `main` at 3:17 AM ET, dispatched by a timer on the Hermes host ([scripts/nightly-timer/](../scripts/nightly-timer/README.md)) with its own cron as a backup that skips when that run happened, and on demand (Actions > Nightly > Run workflow) | **every unit class** except the timing families in `unit_shards` balanced jobs, the timing/performance/dormancy families repeated 3 times, and the **complete UI suite** in `nightly_ui_shards` jobs, no job retrying its own tests (`nightly-rerun.yml` reruns only a nightly run's jobs that never got a runner; an invocation whose simulator runtime was lost before any test ran runs once more after a reboot, `scripts/ci-recover-lost-runtime.sh`). Its Plan job's summary also lists which features have a guide and which nobody has looked at (`check-guides.py --coverage`), a report that fails nothing and opens no issue | no; a failed nightly run opens a `nightly-red` issue (`ci-red-issues.yml`) and emails the owner |
| `.github/workflows/ci-red-issues.yml` | each scheduled or dispatched CI or Nightly run on `main` that completes | `scripts/ci-red-issue.py`: a failed scheduled smoke run (its Smoke job ran and failed or hit its timeout, which GitHub reports as cancelled) or nightly run (not one lost only to unacquired jobs before its third attempt) opens a `smoke-red` or `nightly-red` issue naming the run, its failed jobs and the merges since the last pass, or comments on the open one; a passing run closes it | no |
| `.github/workflows/nightly-rerun.yml` | a nightly Nightly run that failed: the cron's or the timer's "Nightly (overnight)" (never another dispatched one, so a release candidate's run keeps its result) | reruns the run's failed jobs when every one of them was cancelled without ever getting a runner (macOS capacity), at most twice; a run with a job that ran and failed is left alone | no |
| `.github/workflows/ci-rerun.yml` | a CI run that failed, on a PR or a branch | reruns the run's failed jobs when the only ones lost were cancelled without ever getting a runner (macOS capacity; `CI Gate`, which fails with them, doesn't count), up to 12 attempts, about 3 hours; a run with another job that ran and failed, one a newer run replaced and a closed PR's are left alone. hermes-conduit-desktop carries the same file | no |
| `.github/workflows/pr-desktop.yml` | a PR opened, pushed to, reopened, marked ready, or its description edited | fails when the description's Desktop section doesn't say what Conduit for desktop needs: Done with the desktop PR, Not needed with a reason, or Follow-up with more than a placeholder; it can't tell whether a reason holds or a follow-up is really tracked, which reviewers check (`scripts/check-pr-desktop.py`; the notifier runs the same check). Its summary also lists the feature map entries the changed paths point at (`scripts/affected-features.py`) and what the Discovery section is missing (`scripts/check-guides.py --pr-section`), hints that never fail it | no: not a required check in branch protection (only `CI Gate` is), so a red run blocks a merge only by the merge rules (hosted CI green), until the owner adds `Desktop section` to the required checks |
| `.github/workflows/contributor-label.yml` | a push or PR comment by the author of a PR labeled `waiting on contributor`, and that label being added | swaps the label for `waiting on Eric` (and back); it only edits labels and checks nothing out | no |

**Releases** have no workflow of their own: a release candidate is validated
by dispatching Nightly on the release ref (Actions > Nightly > Run workflow,
pick the release branch, or `gh workflow run nightly.yml --ref <release-branch>`)
before the TestFlight upload, and checking that every job passed. That run
is the full unit suite, the timing repeats and the complete UI suite on the
exact code being shipped.

`scripts/smoke-suite.json` owns the smoke selection: single tests, pinned as
`Class/testMethod` (70 unit, 4 UI), capped by `max_unit_tests` and
`max_ui_tests`, and `plan-tests.py smoke` validates them against the
discovered inventory on every run: a renamed test, a whole class or a list
over its cap fails the plan job. The tests run only in the scheduled and
dispatched runs, not on PRs or pushes (Eric, 2026-12-05, [Tests every 3 hours](#tests-every-3-hours)). `scripts/hosted-suite.json` owns the nightly shape: the shard counts and
the `nightly_only_unit` list. `plan-tests.py hosted` puts every discovered
unit class in exactly one nightly unit shard or the nightly-only list, and
every UI class in one nightly UI shard. It runs in ci.yml's self-test job too, so a
renamed class fails the PR that renamed it, not the next night, and no test
can drop out of both workflows.

Two additions ride in the same unit invocation. The **source contracts**
(`source_contracts`: the accessibility label audit, log redaction, the privacy
manifest) are static scans that take seconds and that a PR breaks without
touching them. The **change's own classes**: `plan-tests.py smoke
--changed-from HEAD^1` adds every unit class declared or extended in a changed
`ConduitTests/` file, and `<Stem>Tests` for a changed app file `<Stem>.swift`,
cheapest first within `changed_budget_s` of baseline time (a class with no
baseline counts 3 s) and `changed_max_classes`. What budget is left goes to
the stem's family, `<Stem><Topic>Tests`, also cheapest first: a change to
`AppState.swift` or `AppState+Composer.swift` brings in about fifteen of the
`AppState...Tests` (`AppStateMultiDashboardTests` among them), and a heavy
member that no longer fits, such as the 35 s `AppStateChatResumeTests`, runs
at night. The rest are named in a notice and the step summary. A changed class
runs whole, in place of any tests pinned from it.
Timing families are never added, and neither are changed UI classes: UI
tests take 36-150 s each, so a UI test a PR adds or edits first runs at
night. Most red nights from 2026-10-19 to 10-22
were tests a PR had added or edited and never run before merge; 2026-10-24's
was an `AppState.swift` change (#1154) that broke `AppStateChatResumeTests`.

What a PR still does not get is the full unit suite: a unit test outside
these that a PR breaks fails that night's run on `main`, and whoever merged
the breaking PR fixes `main` forward.

### How a macOS test job spends its time

Each macOS job (`smoke` and every nightly job) runs
`scripts/ci-hosted-build.sh`. It builds the test products
(`ci-build-for-testing.sh`) and, in a run that tests, then prepares the pinned
simulator (`ci-prepare-smoke.sh`: its lookup, boot and `bootstatus`) on the same
runner. One at a time, the build first: see "A generic build destination,
built before the boot" below.

What gets compiled (2026-10-15, when builds had grown to 9-17 minutes):

- **The full app on every PR, from main's latest build.** The smoke job
  builds `project.yml`, the app as shipped with its Watch app and
  extensions, on every PR and push that builds (a docs-only one skips,
  see CI Gate). From 2026-10-15 to 10-29 a PR that
  didn't touch those targets built `project-tests.yml` instead, an xcodegen
  overlay of `project.yml` whose only change is that the Conduit target no
  longer embeds the Watch app and the app extensions. But the only cache of
  that build is the one nightly unit shard 1 saves, so such a PR recompiled
  everything main had merged since the night: over 275 green Smoke runs from
  2026-10-22 to 10-29 its build finished after 682 s (median), against 537 s
  for a PR building the full app from the latest merge's cache, Watch app
  included. A full build also catches a Watch or extension compile error
  before merge. The nightly unit shards and timing repeats still build
  `project-tests.yml`.
- **Incremental builds from an earlier build.** Builds on `main` save their
  DerivedData to the Actions cache, keyed by project kind,
  Xcode build and runner image (the full app's keys come from
  `scripts/ci-build-cache-keys.py`: `dd-v1-full-<xcode>-push-<image>-<sha>`
  for a push, `dd-v1-full-<xcode>-pr-<base sha>-<image>-<sha>` for a PR;
  the slim build keeps `dd-v1-slim-<xcode>-<image>-<sha>`): the
  smoke job of every push to `main` that builds saves the full app (right
  after its build and weak-imports check; a push runs no tests since #3956,
  and the scheduled test run saves its build the same way before its tests), and nightly unit
  shard 1 saves the app-only (slim) build when it runs on `main`. A push to
  `linked-rooms` or `all-live` saves its full app as well, for that branch's
  later pushes and the PRs into it (GitHub gives a run its own branch's
  entries, a PR's base branch's and main's). A PR's Smoke run saves its
  build too (since 2026-11-16), so the PR's next push, often a review fix,
  restores the PR's own last build and recompiles only what changed since,
  not the PR again on top of main's (or its base branch's) build. Only a
  build made on the same base commit, though: GitHub searches a run's own
  ref with the key and every restore key before its base branch's, so with
  one shared prefix a "Merge main" push restored the PR's build from before
  main moved and recompiled everything main had merged since, and on
  2026-11-29 #3545 and #3550 ran out of their budget five times that way
  while main's newer build went unused. A PR's restore keys name its base
  commit, then fall back to its base branch's push builds, and none matches
  a PR build on another base. Builds saved before this layout are a second restore, for a PR only when the first matched nothing (in one list the PR's own old build would win again); a push keeps them as its last restore key. A build its budget stopped is not saved:
  from 2026-11-29 (#3565) to 12-05 Smoke saved it as `<key>-unfinished-<attempt>`,
  but a killed build leaves the Swift driver's dependency graph without its
  fingerprints, so the 26 green runs of 12-03 to 12-05 that restored one
  compiled 881-895 Conduit files on 19, and, as the newest entry under main's
  prefix, it outranked main's last finished build, so main's pushes ran out of
  their budget from it in turn (8 push runs failed that way). A PR's save costs about half a minute of upload
  per run and more churn under the repository's cache limit, where main's
  newest entry, which every run can fall back to, stays. A failed save only warns. The
  smoke job, the nightly unit shards and the nightly UI shards (the full app
  smoke saves, restore only, since 2026-11-20: clean, two of three UI shards
  outran 1800 s beside the other nightly jobs) restore the newest matching entry before
  building (from the same runner
  image if there is one, otherwise a push build from any image with the same
  Xcode build, which happens while GitHub rolls out a new image; a build
  saved before the per-base layout is reached from the same image only), so a PR recompiles only
  what it changed since its own last build or, on its first run, main's latest merge. Xcode trusts a restored build only when each input's file
  info matches exactly, and a fresh checkout stamps every file with the clone
  time, so `ci-build-for-testing.sh` first gives every tracked file (and the
  generated project) a timestamp derived from its content
  (`ci-normalize-mtimes.py`) and sets XCBuild's
  `IgnoreFileSystemDeviceInodeChanges`. An incremental build that fails with
  no error in a source file is retried once from scratch. A build its budget
  stopped with no error in a source file goes on once from what it compiled,
  with 900 s more (`BUILD_RESUME_TIMEOUT_SECS`) and a warning naming the
  budget: on 2026-11-25 a slow runner started the Conduit module 574 s into
  the build (27-349 s on the 31 runs before) and spent the 1500 s budget on a
  healthy compile (run 45615420344, TestFlight 283). A second stop fails the
  build. The build's notice
  and log line name how many Swift files each target compiled, so a slow
  incremental build shows what it rebuilt. A new Xcode build
  misses the cache and builds clean, and a build that restored no cache gets 1800 s instead of 1500 s: the first
  Xcode 27 build outran 1200 s (#2319), and a PR's near-full rebuild from
  main's cache outran 1200 s (#2830, 2026-11-19). The nightly UI shards get 1800 s. The unit
  shards and timing repeats get 1800 s from a restored slim cache (the last
  Nightly's; builds from it still outran 1200 s beside the other nightly jobs,
  2026-11-13) and 2700 s without one, in 90-minute jobs. That is the usual
  case: the slim cache was gone by the next night on every Nightly from 11-25
  to 12-01, and on 12-01 three of four clean app-only builds outran 1800 s.
  The resume after a budget stop doesn't save a clean build: on 12-01 it
  compiled the Conduit module again from the start. Every macOS job selects the newest
  released Xcode on its image (`ci-select-xcode.sh`), not the image's default
  `Xcode.app`, which can lag it (27.1 beside 27.2 and its iOS 27.2 runtime). When the selected Xcode can't run `metal` (image 20261112.0361.1's
  Xcode 27.3 shipped without the Metal toolchain component, and every build
  failed at CompileMetalFile), the script downloads it first; every macOS job on such an image pays that fetch until GitHub updates the image. When the download fails too (Apple's catalog had no toolchain for that build, the 2026-11-16 Nightly), the script selects the next newest release and tries again, then the image's default `Xcode.app`. A candidate whose iOS simulator SDK lookup fails or returns no version is skipped before the Metal check. A fallback that needs runtime pins is also skipped when its watchOS simulator SDK lookup fails or returns no version. The step fails when no candidate has the required simulator SDKs and a working Metal toolchain. A job that falls back to an Xcode with an older simulator SDK than the first candidate with an SDK pins `SIMULATOR_OS` and `WATCH_SIMULATOR_OS` to its Xcode's simulator SDK versions through `GITHUB_ENV` (the Select Xcode steps run `sudo --preserve-env=GITHUB_ENV`). Versions are compared numerically: another copy of the same version (such as `Xcode_27.3.app` beside `Xcode_27.3.0.app`) or a newer default `Xcode.app` pins nothing. This keeps the device lookups' newest-runtime rule (`scripts/ci-lib.sh`, and the App Store screenshots jobs' own iPhone, iPad and Watch lookups) from picking a runtime that Xcode can't build for. The nightly timing repeats build
  `project-tests.yml` too and restore the slim cache without saving it
  (since 2026-11-11: their clean full builds ran 1162-1590 s beside the unit
  shards and outran the 1200 s budget on 11-09 and 11-11). A night with a
  new Xcode build has no slim cache yet, so its timing repeats still build
  clean, now without the Watch app and extensions.
- **Packages from the restored checkout.** When the restored DerivedData
  holds a checkout of every package `project.yml` pins by `url:` (WebRTC
  and SwiftMath), the build passes `-skipPackageUpdates` and resolves from them
  instead of the network; a package the cache lacks, such as one just added,
  leaves the flag off so the build fetches it. A new pinned version of a
  package already there fails that build, and the clean retry resolves it
  from the network. `project-tests.yml` replaces the Conduit target's
  dependencies, so it lists every package again (a contract test checks it):
  without SwiftMath every nightly unit and timing build failed on 2026-11-30.
- **A generic build destination, built before the boot.** With nothing to
  compile, the first incremental builds still took 139-340 s: 4-64 s finding
  the pinned device, then 116-213 s with no output around "Resolve Package
  Graph", with or without `-skipPackageUpdates`. The silence ended 30-75 s
  after the simulator booting alongside was ready: with that device as its
  destination, xcodebuild waited for it. Hosted jobs now build for
  `generic/platform=iOS Simulator` (`BUILD_DESTINATION`, set by
  `ci-hosted-build.sh`), which needs no device; the products and `.xctestrun`
  are the same, and the tests still run on the booted device. Building during
  the boot was tried in #629 and starved it on the 3-core runners: 2 of 3
  boots missed their 200 s readiness budget, and the tests then waited 4-7
  minutes for the device. Even a `-resolvePackageDependencies` call alone
  during the boot sat at "Resolve Package Graph" until 43-73 s after the boot
  ended (2 of 3 jobs). Tried again on 2026-12-03 (#3794)
  with the generic destination and the build at nice 10: xcodebuild sat at
  "Resolve Package Graph" for 458 s (02:05:34 to 02:13:12, run 47013082426),
  past the boot's end. So the two take turns, and until 2026-12-24 (#5321)
  the boot went first and the build ran beside the booted, idle simulator.
  That halved the build's speed on the 3-core, 7 GB runners: over the runs of
  2026-12-14 to 12-23 a rebuild of the whole app took 558-595 s with no
  simulator booted and 1253-1345 s with one, and each changed file cost
  1.08 s against 1.84 s. All 18 builds that ran out of their 1500 s in those
  days (12 scheduled or dispatched, 6 PRs running guest tests) had a simulator booted; no
  build-only run did. Now the simulator boots once the build is
  done, and a failed build boots none. A separate, timed package
  resolution ran first until 2026-11-18 (#2747 and the change after it): it
  took 105-219 s after the boot and 312 s beside it, while the build's own
  resolution right after took 3 s and then 0.05 s. The build now resolves
  for itself, and a stall there shows in the quiet-stretches notice.
- **No whole-module Swift.** Tried in #629: the 3-core hosted runners built
  the full app in 20.5 minutes against 11-16 before, because the app is one
  large module type-checked on one core.
- **No hand-written `==`.** What an incremental build recompiles depends
  on the change, and one kind cost a near-full rebuild: adding any member,
  stored or computed, to a type with a hand-written `static func ==`
  recompiled 718 of the app's 766 files (measured on a Mac with CI's build
  command, Xcode 27.2, 2026-11-17), as almost every file uses `==` and Swift
  resolves the operator across all of them. With a synthesized `==` the
  same change recompiled 3 (`TranscriptCellEnvironment`) to 46 files, 217
  for `BackgroundChat`, a new AppState property about 280, a body edit 1. One such change (#2665, `ConversationAgentIdentity`)
  sent the next PRs' Smoke builds to 1,500 s of compile from main's cache.
  So types let Swift synthesize `==` and wrap a field that compares another
  way in `Conduit/Services/EquatableWrappers.swift`'s `@EqualityIgnored`,
  `@IdentityEquatable` or `@OptionalIdentityEquatable` (that file stays in
  `Conduit/Services`: the same file in `Conduit/Models` brought the 719-file
  rebuilds back for every type using a wrapper, for reasons the build log
  doesn't show);
  `check-hand-written-equality.py` fails a new hand-written `==` and lists
  the files that still hold one. Two more full rebuilds are known and left:
  a removed or renamed Swift file turns incremental compilation off for its
  target ("inputs were used in the previous compilation but not in this
  one"), and any change to the app's interface recompiles every test file
  that is built, since they `@testable import Conduit`.
- **A PR builds only the tests it selects.** Every test file recompiled on
  about three in four PR runs (27 runs, 2026-12-02), though Smoke then ran a
  handful of classes (since #3956 a PR runs none; it compiles the pinned classes' files and
  its selected changed classes', up to `changed_max_classes`; a changed
  nightly-only class compiles first at night). So a PR's Smoke generates its project from an overlay
  (`ci-smoke-project.yml`, written by `scripts/smoke-test-sources.py`)
  whose ConduitTests target holds only the files its selected classes need:
  every file of each class, the bundle's principal class, and, until
  nothing new comes in, the files declaring a name an included file uses
  (private ones excepted), a conformance of a type it uses, or a member an
  extension adds that it calls. The step lists each file and why. The app
  and its Watch app and extensions are built whole. A build that fails with
  errors in test files alone may have missed a helper:
  `ci-build-for-testing.sh` generates `project.yml` (`SMOKE_FULL_TESTS_SPEC`)
  and builds again on the same DerivedData. A class the scan can't place
  builds every test from the start. Pushes and the nightly build every test,
  so a test a PR stops compiling without selecting it fails main's push run
  after the merge (Eric's pick, 2026-12-03).

Each build posts up to three notices on its job: the slowest build phases from
`-showBuildTimingSummary` (with the cache it restored, how many Swift files
each target compiled (`ci-build-compiled-counts.py`), and the seconds spent on the destination before the
build), and the longest
stretches where the build log stopped growing, with the lines around each
(`ci-build-quiet-stretches.py`). The second shows time the first cannot:
package resolution, build planning, waiting on the simulator service. A
build that fails posts its first source errors (up to 8) as annotations,
which the API serves when the job log can't be read: the log is fetched
from storage some networks can't reach. A build that compiled 50 or more files in a target posts a third: what
made it recompile (`ci-build-rebuild-causes.py`), from the notes the Swift
driver writes under `-driver-show-incremental` (in `OTHER_SWIFT_FLAGS`): the
SDK modules it rebuilt and the ones it called older than their inputs, a
target where it turned incremental off, the changed files, and any traced
roots ranked by how many files each sent to compile (no notice when the log
has none). A third of PR Smoke runs on 2026-12-02 rebuilt 280-873 app files
and the log never said why. #3814's own run did: every cached SDK module in
`SDKExplicitPrecompiledModules` was "older than input file" (the new
runner's SDK modulemaps), so all of them rebuilt in every target and took
288 app files along. `ci-normalize-mtimes.py --sdk-modules` now stamps them
with the current time after the cache is restored, and the Xcode and
package modules built on them (`Build/Intermediates.noindex/SwiftExplicitPrecompiledModules`:
WebRTC, XCTest, XCUIAutomation) with them; the cache key pins the Xcode
build and runner image, so they still match their SDK. #3816's Smoke then
compiled 1 Conduit file and built in 666 s (#3814's: 288 and 1266 s), and
#3817's, with both directories stamped, compiled no Conduit file and rebuilt
no module; a restored build missing either directory warns. The notices
find the next pattern to fix, each with a check like
`check-hand-written-equality.py`.
Smoke uploads `ci-lane/build/build*.log` (every attempt's log) with its diagnostics.

The smoke job then runs its test steps on the one build and booted
simulator. **Unit smoke** runs the pinned unit tests as one
`test-without-building` invocation with no retry of a test (an invocation
that lost its simulator runtime before any test ran gets one more attempt
after a reboot, `scripts/ci-recover-lost-runtime.sh`); a failure posts xcodebuild's
list of failing tests and the first error lines as an annotation, and the
invocation posts how long it took and how much of that ran tests. **UI smoke**
runs the pinned UI tests as one invocation with one targeted retry (see
[What the hosted gate deliberately does NOT do](#what-the-hosted-gate-deliberately-does-not-do)).
Both run only in the scheduled and dispatched runs ([Tests every 3 hours](#tests-every-3-hours)). There the UI step runs even when the unit
step failed, so a run always reports both; only a failed build or a cancelled
run skips it, and the job fails if either step failed.

#### Tests every 3 hours

A PR's and a push's Smoke build the app and run no tests, whatever they
change: no simulator boots (Eric, 2026-12-05 and again 2026-12-24).
`test_no_pr_or_push_boots_a_simulator` holds it, and an exception is Eric's to
make. #5096 made one from 2026-12-20 to 12-24: a PR that touched any file
mentioning guests (`AppState.swift`, `RootView.swift`, the main string
catalogs) booted a simulator and ran `GuestAccessTests`. That was 66 of the 94
app merges in those days, and their Smoke jobs took 23-32 minutes against 5-11
for the rest (daily medians). #5321 took it out, and every scheduled or
dispatched run that tests now runs that class whole, whatever changed, since
guest access breaks from files it shares with the rest of the app.

Over the 68 green Smoke runs of
2026-12-04 and 12-05 the job's median was about 30 minutes, of which the
build waited a median 230 s for the simulator's boot and the unit smoke step
took a median 241 s; the build itself was the rest. The build still gates
every PR, since no one writing a PR in a cloud session can compile the app,
and a PR still compiles the test files its change's classes need
(`smoke-test-sources.py`, every changed class selected whatever its time, up
to `changed_max_classes`), so a test it adds or edits must
compile.

The tests run in `ci.yml`'s scheduled run instead, every 3 hours on `main`
(and dispatched by hand on any branch): the plan job's "Test since" step finds
the newest scheduled or dispatched run on the branch that passed, and the
unit classes every merge since it touched join the pinned tests, held to a
480 s `changed_budget_s` (`plan-tests.py smoke --changed-budget-s`) instead of
the suite's 120 s default, since one run reads several merges and blocks none. Without such
a run in reach (the first, or one more than 300 commits back) it reads only
the last 3 hours' merges, so older merges' classes wait for the nightly run. The
host timer dispatches it with `scheduled: true` every 3 hours, since GitHub's
cron never fired in the 6 hours after #3956 merged; the cron stays as a backup.
Either skips the Mac job when the newest scheduled or dispatched run on the
branch whose Smoke job passed, failed or hit its timeout (reported as
cancelled; its annotation tells) tested the same head (a run that
skipped Smoke passes, so runs are judged by that job, and only one whose
Smoke passed starts the next range), so a red head isn't rerun
every 3 hours until a fix merges; one dispatched by hand always tests. A failed
run opens (or comments on) one `smoke-red` issue and a later passing run closes
it (`ci-red-issues.yml`, Eric 2026-12-05); a nightly run does the same with
`nightly-red`. It has a concurrency group of its own, so it never cancels a push run
waiting in `main`'s group. A failure there, like a nightly one, is fixed
forward on `main` by whoever merged the break. Its build restores the push
build of the same commit, usually an exact hit.

#### UI smoke after the merge

Superseded on 2026-12-05 by [Tests every 3 hours](#tests-every-3-hours): the
UI smoke tests run in the scheduled run, not on pushes.


From 2026-11-02 (Eric) a PR's Smoke runs no UI tests. They took 3-5 of a PR
run's 18-22 minutes and were its flakiest step, while the two reviews took
9-14. A PR still builds every UI test (a test that no longer compiles fails
it), and the unit tests run inside the app, so a PR that breaks its launch
still fails. A UI regression shows up in `main`'s run after the merge, or that
night, and whoever merged it fixes `main` forward, as for any unit test
outside the smoke set. The same change started the smoke job beside the Linux
checks instead of after them: `plan` holds only the smoke selection and the
skip decision (about 20 seconds), and the checks moved to `self-test`.

A push skips the smoke job as a PR does when it changes only docs and config
(Markdown outside the app and test folders, docs/, LICENSE, review config,
`.github/` other than ci.yml), read against the branch's tip before it. Only a
one-commit push (main's squash merges, a merge commit into `linked-rooms` or
`all-live`) is read that way; a push of several commits or a new branch builds.
Nothing such a commit changes reaches the build or the smoke tests, and on
2026-11-15 each feature-map merge to `main` still held a macOS runner for
about half an hour (with UI smoke) while PRs queued behind it.

Nightly unit shards run their classes as sequential `test-without-building`
batches on the one booted simulator: the fewest batches of at most
`UNIT_BATCH_SIZE` (45) classes, split evenly, so a shard of about 78 classes
runs as two batches of about 39. A failing batch does not stop the shard:
every batch runs, and the job fails at the end listing the failed batches.
Each failed batch also posts its failing cases as an annotation, since the
job log API returns only a job's last 5,000 lines and a large first batch's
failures fall outside them. Every batch also posts how long it took and how
much of that ran tests: on a freshly booted simulator, the first batch spent
154 s outside its tests and the second 20 s (#629).
`-test-timeouts-enabled YES` with a 180s allowance (unit smoke and the unit
shards alike) kills a hung test instead of letting it burn the job ceiling.
UI smoke uses a 480s allowance (`UI_TEST_ALLOWANCE_S`; the slowest passing
hosted UI test took 246s), so a hung launch or idle-wait stall ends and the
targeted retry still runs inside the job timeout.

Why 45 and not 7: the 7-class cap came from hosted stalls in PRs #178-#183.
Since then the hosted hangs we have traced were test bugs, for example the
scene-phase fixtures fixed in #272/#273 and the dropped fake-socket frames
fixed in #274. Every invocation has a fixed hosted cost, so fewer, larger
batches are what make the full suite affordable: measured 2026-10-15
(#629), an invocation spends 40-60 s before its first test, and the first one
on a fresh simulator about 100 s. With a cap of 35 each shard ran a third
batch of 7-9 classes, one of them 39 s for 0.8 s of tests. If a stall
reappears, lower `UNIT_BATCH_SIZE` in `nightly.yml` and root-cause the test.

### Budget

The repository is public, so standard hosted runners cost nothing, but GitHub
allows **5 concurrent macOS jobs** per account, and in CI v4 waiting for one
was the main bottleneck. A PR run now uses **1** (`smoke`), and
a PR's newer run cancels its superseded ones, which leaves room for the
next push. For a PR from this repository, the newer run's plan job cancels
them (Cancel this PR's older runs), and each run has a concurrency group of
its own, so the new run starts at once instead of waiting the 3.5 minutes a
cancelled Smoke job takes to wind down (2026-11-02). It cancels only runs
whose one PR is this one (number and base), so a branch with PRs into both
`main` and `linked-rooms` (or `all-live`) never cancels the other PR's run. A fork PR, whose
token can't cancel runs, keeps one group per PR with `cancel-in-progress`.
Pushes to a branch share one concurrency group without cancelling (Eric,
2026-11-15): the run under way finishes, the newest push waits, and GitHub
cancels a waiting push's run when a newer push arrives, so main has at most
one run going and one waiting. A docs-only push after a cancelled one builds
anyway (see CI Gate), so a merge whose run was cancelled is always built by the
next run. Neither a PR nor a push runs tests: the scheduled run reads every
merge since the last scheduled or dispatched run that passed, so a cancelled push's merge is
still read; its changed classes run there as they fit the 480 s budget and the
class cap, and the rest wait for the nightly run. Branch protection does not require PRs to be up
to date with main, and main's run is what catches two PRs that are green alone
but break together (within the smoke set; the nightly run catches the rest);
the waiting run holds every merge since the last one, so a break shows there,
named by a range of merges rather than one. Whoever merged the breaking PR
fixes main forward. Before, every merge got its own run: on 2026-11-14 twenty
merges in five hours held up to 6 of the 5 macOS runners, main's Smoke jobs
queued 83-86 minutes with PRs behind them, and the build cache PRs restore fell
14 merges behind. So up to five PR or push runs can run side by side before
anything queues, and main takes at most one of them. "Require branches to be up to date
before merging" is a repository setting (Settings > Branches > main) that this
workflow assumes is off; if it is turned back on, PRs must update again. Grow
the smoke set or add a macOS job to ci.yml only with that ceiling in mind.
Pushes to `linked-rooms` and `all-live` run the same way, in that branch's
copy of the workflow. `all-live` holds the all-live rework (several chats
and Hermes instances live at once) until Eric has tested each stage; its
TestFlight builds are archived from that branch, see
[RELEASE_WORKFLOW.md](RELEASE_WORKFLOW.md#builds-from-a-long-lived-branch).

#### Fork PRs and the Mac

A fork's PR gets a macOS runner only when its author is on the trusted list
(`opencode-review.yml`'s; `ci.yml` has a copy, and a test keeps them the same)
or it has the `run-review` label. On 2026-12-23 one contributor's 20 draft PRs
in hermes-conduit-desktop held the five runners for hours, with `main`, our PRs
and a desktop release queued behind them, so Eric asked that other
contributors' PRs not take one by themselves. The Linux checks still run on
every push. The plan job's `smoke` output is `held` (never for a PR that needs
no Mac build, such as a docs-only one), Smoke is skipped, and `CI Gate` fails
with a message that nothing is wrong with the PR, because nothing has compiled
it.

A maintainer adds `run-review` after reading the PR. That starts the reviews,
and `opencode-review.yml`'s `mac-build` job runs the head's CI again when no
macOS job built it (stopping it first if it's still going). The plan job reads
the PR's labels when it runs, not from the event, so that rerun and every later
push build while the label stays. hermes-conduit-desktop has the same rule for
its macOS package, which is left out of the matrix; Linux and Windows still
package.

A nightly run schedules 8 macOS jobs (2 unit shards + 3 timing repeats + 3 UI
shards), so three of them queue behind the ceiling, and a nightly that
overlaps a PR run slows both. That is accepted: nightly results are not
time-critical. Each extra `unit_shards` or `nightly_ui_shards` shard adds one
more build and one more queued job.

They must not be in the day's way, though. GitHub created Nightly's cron
events 7 to 10 hours late (2026-11-09..14: 15:07-18:50 UTC for a 08:17 UTC
cron), so the run held the macOS runners through Eric's mornings and his PRs'
Smoke jobs queued behind it. Nightly is now dispatched at 3:17 AM ET by a
systemd timer on the Hermes host, with `nightly: true`, which titles the run
"Nightly (overnight)" ([scripts/nightly-timer/](../scripts/nightly-timer/README.md)).
The cron moved to 09:47 UTC, after the timer in EDT and EST alike, as a
backup: its plan job skips the run when a dispatched Nightly ran on `main` in
the last 20 hours (cron runs don't count, so yesterday's skipped backup can't
hide a missed timer), and otherwise runs with a warning: that no dispatch
reached GitHub (the timer's journal shows a refused or failed dispatch, such
as an expired token; no entry for 03:17 means the service never started, so
check that the host was up and `systemctl list-timers conduit-nightly.timer`),
or, when the run lookup itself fails,
that it's unknown whether the timer ran.

When macOS arm64 capacity runs short, GitHub gives up on a queued job after
about 40 minutes: it ends `cancelled` with no runner and no steps ("The job was
not acquired by Runner of type hosted even after multiple attempts"). Nightly
lost 2 jobs that way on 2026-10-28 and 3 on 2026-10-29. `nightly-rerun.yml`
reruns a nightly run's failed jobs (the cron's or the timer's), up to twice, but only when every failed job
is one of these; those jobs never ran a test, so the rerun hides no flake.

PR and branch runs lose their Smoke job the same way, after about 15 minutes: on
2026-12-22, 33 of the two repositories' 46 macOS jobs since noon UTC never got a
runner. `ci-rerun.yml` reruns those, so a red `CI Gate` whose Smoke was cancelled
with no steps needs nobody to rerun it by hand.

## Hosted gate architecture

The CI v5 shape of `.github/workflows/ci.yml` (every PR, and every push to
`main`, `linked-rooms` or `all-live`):

```
        source scan (inventory)                     validate & self-test (ubuntu)
                 |                                   inventory, localization,
   scripts/smoke-suite.json                          feature map, plugin version,
   (validated against the inventory)                 the nightly partition
                 |                                   (plan-tests.py hosted) and
   plan-tests.py smoke  -> unit-csv / ui-csv         the CI-tooling suites - runs
   does the change need the build -> smoke           concurrently, never delays
                 |                                   the build
                 v
   smoke (ONE macOS job)
     restore the PR's own last build, else main's (or its base branch's)
     build-for-testing, then the simulator's boot in a run that tests  (ci-hosted-build.sh)
     check-weak-imports; save the full build cache
     scheduled and dispatched runs only:
     unit smoke: 70 pinned tests + GuestAccessTests + changed classes, ONE invocation, no test retry (a lost runtime: once more)
     UI smoke:   4 pinned tests, ONE invocation, one
                 targeted retry (runs even if unit smoke failed)
                 |
                 v
          ci-gate  ->  "CI Gate" (the single required status check)
```

`.github/workflows/nightly.yml` runs its own plan job (`plan-tests.py hosted`)
and fans out into `unit` (one job per unit shard, sequential batches; shard 1
saves the slim build cache on `main`), `timing` (three repeats of the
nightly-only families, on the slim build and cache) and `ui` (one job per UI shard).

### Jobs

| Job | Runner | Purpose |
|---|---|---|
| `plan` | ubuntu | Only what `smoke` needs to start: the **smoke selection** (`plan-tests.py smoke`: `unit-csv`, `ui-csv`) and whether the PR or push needs the smoke job at all (`smoke`, below). About 20 seconds, so the macOS job starts almost at once. |
| `self-test` (`Validate & self-test`) | ubuntu | Inventory validation (`plan-tests.py validate`), localization coverage, the recommended plugin version, the feature map's paths and entry shape (each entry's Desktop app line included) and, on a PR, that each entry it adds or edits names the PR on its Checked line (`check-feature-map.py`, given the base's map from `HEAD^1` and, on a PR into `linked-rooms` or `all-live` that merges main, main's maps where the PR and its base meet main, so the entries a merge of main brings in keep main's Checked lines (if GitHub can't say whether the PR merges main or give those maps, it warns and checks without them, so those entries fail as the PR's edits until a re-run); its notifier/ and desktop/ paths are looked up on the plugin's and the desktop app's main, so a file removed there turns every PR red until the map follows, and a GitHub outage during that lookup only warns), the feature guides (`check-guides.py`: what a `docs/guides/` file calls available is there, its texts in every language, and the map's Discovery lines link it; the desktop's side fails only a PR that changes that guide), the **nightly partition** check (`plan-tests.py hosted`) and the CI-tooling regression suites (`plan-tests.py` tests, destination lookup, gate/contract tests, the bash wrapper tests included), concurrent with `smoke`. |
| `smoke` (`Smoke`) | xcode-27 | The only macOS job: restores the PR's own last build on the same base commit, else main's newest push build (on a PR into `linked-rooms` or `all-live`, that branch's when it has one), builds the app and its test targets once (the compile gate; a build its budget stopped goes on once); on a scheduled or dispatched run only, it then boots the simulator and runs the pinned unit tests, `GuestAccessTests` and the merges' changed classes (one invocation, no test retried; an invocation that lost its simulator runtime before any test ran runs once more after a reboot, `scripts/ci-recover-lost-runtime.sh`) and the pinned UI tests (one invocation, one targeted retry) on that build. Saves the full build cache after the build and its weak-imports check and before the tests: a push's for later PRs, a PR's for its own next push on the same base. |
| `ci-gate` | ubuntu | The single stable branch-protection verdict (`CI Gate`), aggregating `plan`, `smoke` and `self-test` via `scripts/ci-gate.py`. |

The self-test job's timeout layering holds: each synthetic hang in the suites
is watchdog-killed within a 1–6 s test budget, far under the job's 10-minute
ceiling, so GitHub is never the first layer to kill a regression suite.

Every hosted macOS job uses `scripts/ci-prepare-smoke.sh`, a hosted-only wrapper around
`ci-lib.sh`'s bounded operations. It attempts to disable automatic clipboard
sync before boot, warning and continuing if the preference cannot be written.
It waits for the destination inventory, retains the selected `SIMULATOR_UDID`,
and uses that ID for shutdown, boot, boot readiness and the test destination.
This avoids re-resolving an already-selected device by an ambiguous name across
multiple installed runtimes. Destination settlement remains fatal when no
device appears; shutdown and boot remain best-effort, with the existing 60s
command and 200s readiness budgets. Unresolvable IDs retain the existing
name-based destination fallback. No device erase is added. A boot whose readiness wasn't confirmed
gets one more 200s `bootstatus` wait after the build, then one shutdown and
boot of its own device when that misses too, before any test launches the app
(`scripts/ci-confirm-boot.sh`; the 2026-12-03 Nightly's UI shard 1 lost its
first test to "Timed out while launching application via Xcode" on an
unconfirmed boot). A confirmed boot skips it; a device that still won't
confirm is left to xcodebuild, as before.

Before the simulator boots, its services that no test uses are turned off
(`quiet_simulator` and its `UNUSED_SIMULATOR_SERVICES` in `scripts/ci-lib.sh`):
push, the widget host, and store, mail, iCloud, Home and Siri daemons. With
them on, one 25-minute run (2026-12-24, issue 5334) sat at 0% idle from the
boot to its end (load average 240-777 on 3 cores, 91 GB read from disk as the
7 GB of memory paged), and tests met main-thread stalls of 10-20 s. Push
(`apsd`) was the worst: it finds no certificate on a runner, tries again
without end and logs every try, about 750 CPU-seconds with the logging. With
them off the simulator took half the CPU (750 s against 1572) and the same 482
unit tests ran beside a load average of 65-140 instead of 420-690, their step in
243 s instead of 328. They are turned off in the file launchd reads as the
simulator starts, since `simctl spawn ... launchctl disable` timed out while a
simulator booted. Apple doesn't document that file, so the job warns when push
runs all the same. A test that needs one of them has to take it off the list.

The shared library has an optional
`SIMULATOR_INVENTORY_CACHE` diagnostic sink, enabled only by hosted preparation:
successful live device lookups retain their inventory without affecting which
device is selected. Cache-write failures warn and preserve the lookup result.

`ci-lane/destination/preparation.json` and the job summary report device ID,
runtime, boot confirmation, and separate lookup, shutdown, boot and readiness
seconds. The existing three-second settling delay is additional. Runtime
reporting reuses that retained pre-boot inventory; it never adds a post-boot
`simctl list` probe. Each preparation gets a fresh diagnostic file so an existing
UDID pin cannot reuse stale metadata. Missing diagnostics report runtime unknown.
Summary/report failures warn and continue; exporting the destination to the next
step remains required. Reporting is outside those phase measurements.

`scripts/ci-self-test.py` runs full unittest discovery of `scripts/tests/`. It
removes the wrapper-skip flag (`CONDUIT_CI_SKIP_BASH_WRAPPER_TESTS`, for local runs) first, so nothing is skipped there,
and fails on discovery/import errors, on an empty discovery, or on a failing
test.

### The smoke selection

`scripts/smoke-suite.json` is the checked-in selection behind the scheduled
run's tests and, on every PR (`smoke-test-sources.py`), the test files Smoke
compiles. `plan-tests.py smoke` validates it against the discovered inventory
on every run:

* a class that is **renamed, deleted or moved between targets fails the plan
  job** — hosted coverage can never silently shrink;
* duplicates fail;
* the run summary states the split (selected vs left to the nightly run) so
  it is visible which coverage came from where.

Selection policy — a few pinned tests from one class per risk area (ten
each for the unit areas, two per UI class), chosen for fast deterministic
signal:

| Risk area | Smoke coverage (tests pinned from) |
|---|---|
| app/session lifecycle | `AppStateForegroundLifecycleTests` |
| profile/store/session restoration | `ProfileDiscoveryTests` |
| Bot Mode isolation | `BotModeTests` |
| connection/protocol | `HermesClientTests` |
| settings/persistence | `ComposerDraftStoreTests` |
| transcript/Markdown correctness | `MarkdownLargeDocumentTests` |
| notifications/push routing | `NotificationDashboardOwnershipTests` |
| basic UI launch/navigation | `ConnectionSetupUITests`, `ProfilePickerUITests` |

**Pinned tests under a cap, and that is the design.** Until 2026-10-29 the
list named whole classes, so every test added to one of them joined every
PR's run: from 2026-10-18 to 10-29 the seven unit classes went from about 500
tests to 680 and unit smoke from 195 s to 240 s with the list unchanged, and
the 8 UI tests took about 460 s, 150 s of it one setup walk. Pinned tests
(4 UI, about 180 s) grow only when someone edits the list, and
`max_unit_tests` and `max_ui_tests` make that a deliberate change: replace a
test rather than add one, and raise a cap only with the reason in the PR.
Every
`test-without-building` invocation has a fixed hosted cost (40-100 s before
its first test, measured 2026-10-15), and the merge gate's job is a fast
verdict on a shared, queue-limited runner pool. The pinned unit tests are one
invocation. Since #3956 the set runs only in the scheduled run, so growing it
adds that run's test time (and a PR's compile of each newly pinned class's
files) without adding coverage the nightly run lacks: it is the exhaustive authority, and the smoke
job only has to answer "does it build, and is anything obviously broken?".
(The CI v3 numbers behind the original sizing, from 2026-09-23: the whole
137-class unit suite was 13.9 minutes of *test* time on a hosted runner, while
one invocation then cost ~12 minutes of xcodebuild + simulator + test-host
overhead.)

**Left to the nightly run** (deliberately NOT in the smoke set): every other
unit class, in the nightly unit shards, and every other UI class, in the
nightly UI shards (154 unit + 6 UI classes on 2026-10-18). In particular the
timing/performance/dormancy families — `TranscriptPerformanceFixtureTests`,
`TranscriptPerfLedgerContractTests`, `LongContextScalingFixtureTests`,
`SettledMessageIsolationTests`, `MarkdownRichContentHostedTests`
(`nightly_only_unit` in `scripts/hosted-suite.json`) — run there with three
repeats. Those suites measure scheduling and rendering behaviour; running
them on every PR's shared runner produced flakes that cost more than they
caught. `SmokeSelectionTests` asserts they never enter the smoke set, and
`HostedSelectionTests` that every smoke class also runs in a nightly shard.

### What the hosted gate deliberately does NOT do

* **No dynamic lane fanout.** The PR gate is ONE job with one invocation per
  target, and the nightly shards are a fixed count from
  `scripts/hosted-suite.json`; lane balancing buys nothing at this size and
  made job count unpredictable.
* **No Xcode-native flake retry** (`-test-iterations` / `-retry-tests-on-failure`).
  A genuine assertion failure must fail the run — never be re-run until it
  agrees. (Contract-tested in `WorkflowContractTests`.) The one exception is the
  UI smoke job, which applies one rule for a failing UI batch:
  **one** targeted retry of the failed selected classes, with the original
  failure and retry scope reported, and a class that fails twice failing the job.
  Each invocation writes a separate result bundle. `smoke-retry-classes.py`
  uses the existing result extractor's normalizer, with a hosted-only 30s read
  deadline. Narrowing requires results for every selected class, recognized
  passed/failed states, and consistent failure attribution. Missing, incomplete,
  synthetic, unknown, skipped or unreadable evidence retains the whole selection.
  The initial extraction and fallback reason are retained in `ui-retry.json`;
  it cannot turn an empty result into an unfiltered test invocation.
  UI tests are the only part of the hosted gate with a measured flake rate on
  shared runners (over three runs of the introducing PR, two different UI tests
  failed — a photo picker that did not appear inside its 15 s wait, a wizard step
  that never advanced — and one run was green with nothing changed in between),
  and the unit classes are deterministic, so the retry exists there and nowhere
  else. A red UI run costs one extra invocation, but no longer repeats classes
  already known to have passed when attribution is reliable. Compact initial
  logs, retry evidence and preparation timings are uploaded as UI diagnostics;
  large result bundles are not uploaded on the normal path.
* **No timing history.** The EWMA cache + `update-timing-history.py` and the
  main-only job that wrote it are gone, and so is the lane planner that read
  it.
* **No watchdogs or recovery plumbing.** A wedged hosted runner fails the job
  and is re-run by a human, deliberately. Two bounded exceptions: a test
  invocation whose simulator runtime was lost before any test ran reboots the
  device and runs once more, and one whose own device was gone ("Unable to
  find a device matching the provided destination specifier" naming its
  `SIMULATOR_UDID`) gets a new device of the same type on an installed runtime
  and runs once more on it (`scripts/ci-recover-lost-runtime.sh`, the Nightly
  reruns entry in docs/FEATURE_MAP.md); and a build its budget stopped with no
  error in a source file goes on once from what it compiled, with
  `BUILD_RESUME_TIMEOUT_SECS` (900 s) more, so a wedged build fails after its
  budget plus 900 s and a second stop fails it (#3295). The job ceilings bound
  the rare compounds: a failed incremental build, then a clean retry its budget
  stopped, then the resume can reach Smoke's 75 minutes, and a nightly UI build
  stopped at 1800 s that then resumes leaves little of its job's 60 minutes for
  the tests (the unit shards and timing repeats have 90); either way the job fails, as it would have without the resume.

### Cost

CI v5: one macOS job per PR run or push run, none for a docs-only one unless it follows a cancelled push (one build, with no boot or
tests; the scheduled run every 3 hours adds a boot, the unit invocation and the UI
invocation, and skips when main hasn't moved), against CI v4's three (each with
its own build and boot, ~18 minutes of wall clock per run). The full unit
suite's macOS minutes moved to the nightly run, which spends them once a day
instead of on every push.

The history below is CI v2 and v3.

Measured on the last full v2 run of main (18 jobs): **129.2 macOS minutes** per
run, wall clock ~20–21 minutes, longest job 18.8 min. The original v3 shape was 6 jobs:
`plan` + `self-test` + `ci-gate` on Linux (the same work as before), and three
macOS jobs — the unchanged compile-everything `build`, plus one `unit-smoke`
and one `ui-smoke` job.

Measured on the v3 shape itself (runs on 2026-09-23, PR #203): plan 1m44s,
self-test 9m52s, build 2m44s, `ui-smoke` **15m03s green** (5m of device
settle/boot + one invocation), `unit-smoke` ~17m once the curated set was sized
to one invocation. That is roughly **35 macOS minutes** against 129.2 — a ~3.7×
cut — plus a much smaller flake surface: no lane matrix, no timing families, no
retries. Two overshoots on the way there are recorded in the PR: a 32-class
selection that spent ~25 minutes of wall clock on 2.9 minutes of tests, and a
14-class one that still exceeded the job ceiling because it paid for two
invocations.

macOS minutes are the smaller part of the win: the point is that the hosted
verdict no longer depends on shared runners re-litigating timing-sensitive
suites.

## Test discovery


`scripts/plan-tests.py` discovers XCTestCase classes by scanning
`ConduitTests/` and `ConduitUITests/` sources:

* A class is a **test class** if it directly inherits `XCTestCase` (repo
  convention) or is named `*Tests` and inherits `XCTestCase` transitively.
  This matches the XCTest runtime inventory exactly (verified against
  `xcodebuild -enumerate-tests`; at the time the smoke split landed the
  inventory stood at 137 unit + 7 UI classes).
* Classes that merely resolve to `XCTestCase` without the above (mocks such
  as `MockGateway`, `FakeSocket`) enumerate zero tests and are excluded from
  lanes - the same behavior as the old static shard guard.
* Target membership comes from the **directory** (`ConduitTests/` vs
  `ConduitUITests/`), never from the class name.
* Duplicates, and `*Tests`-named classes that do not resolve to
  `XCTestCase`, are hard errors. A new test class can never silently miss CI.

## Timing data

* `scripts/test-timings.json` - checked-in **baseline** (seconds per class).
  Smoke charges each changed unit class its time against `changed_budget_s`
  (a class missing from it is charged 3 s), and `plan-tests.py hosted` splits
  the nightly unit shards with it. The unit classes come from a green nightly's two
  unit shards on the hosted runners: `scripts/refresh-test-timings.py
  --baseline scripts/test-timings.json <shard logs>` reads each class's
  `Test Suite ... passed|failed` and `Executed ... (S) seconds` lines and
  replaces the classes it measured, keeping the rest (UI classes, the
  nightly-only timing families). Rerun it when classes are added or grow:
  the August seed had drifted until half the unit classes had no entry and
  app-code PRs ran 4-6 minutes of changed classes against the 120 s budget
  (refreshed 2026-11-17). Unseen classes get a conservative default (20 s)
  when the nightly shards are split, so new classes don't all pile into one
  shard.
* **Timing history** - there is none any more. The `timing-history-v1-*`
  Actions cache and the main-only job that wrote it were removed in CI v3, and
  the CI v2 lane planner they fed (`plan-tests.py plan`: 8 unit lanes of 4
  batches of 7 classes) was removed on 2026-11-25, after no workflow had run
  its lanes since CI v5 and its batch policy still capped the unit suite at
  224 classes.

## Destination readiness gate

Hosted test jobs skip this gate for the build, which targets a generic
simulator (see "What gets compiled"); their preparation step still waits for
the pinned device before the tests run. The gate applies when
`ci-build-for-testing.sh` runs without `BUILD_DESTINATION`.

The build job pins one known simulator name (`SIMULATOR_NAME`, no `simctl`
enumeration on the happy path). Fresh hosted runners occasionally reach the
build step before CoreSimulator has settled its device pairs; xcodebuild then
fails destination resolution with an **empty** available-destinations list
("Unable to find a device matching the provided destination specifier") and
every downstream lane is skipped. Before invoking xcodebuild,
`ci-build-for-testing.sh` now runs `wait_for_destination_device`
(`ci-lib.sh`): a bounded poll (default 180 s, `DESTINATION_SETTLE_TIMEOUT_S`,
read as base 10 and clamped to one day)
of `simctl list devices available` that absorbs the settlement race and, if
the pinned device never appears, fails fast with the full device/runtime
inventory instead of a misleading xcodebuild error. The gate never
substitutes another device for the pinned name - an image refresh that
renames devices still fails, with an explicit diagnostic. The lookup behind
the gate (`simulator_udid`) is also OS-qualified: when `SIMULATOR_OS` is
set, only a device with the pinned name on that exact runtime satisfies it
(exact numeric-component match, so `26.1` never matches `26.10`), with no
fallback to another runtime - the resolved UDID always belongs to the
destination xcodebuild will use. `SIMULATOR_OS` must be numeric dotted
components (e.g. `26.0`); xcodebuild-only values such as `latest` are not
supported by the pin and fail the gate.

The resolved UDID is also what every invocation actually targets:
`build_destination` emits `platform=iOS Simulator,id=<UDID>,arch=arm64`
(falling back to the `name=` form only when the UDID cannot be resolved; the
arch is `SIMULATOR_ARCH`-overridable), so build and lane jobs can never
disambiguate a name that matches several runtimes and never have to choose
between the arm64 and Rosetta-x86_64 candidates every Apple Silicon
simulator registers - the source of the "multiple matching destinations"
warning, where xcodebuild silently uses the first match and can bypass the
OS pin.

## CI Gate (branch protection)

The `CI Gate` job is the single stable required status check for branch
protection. It passes only when:

* `plan`, `smoke` and `self-test` all succeed (CI v5). `smoke` fails when
  its build, or on a scheduled run its unit or UI smoke step, failed. The one
  legitimate skip is the plan job's: its `smoke` output is `false` on a PR
  or push that doesn't need the macOS build, and the gate passes a skipped `smoke`
  only then. A fork's PR waiting for the `run-review` label has `held` there, and
  fails the gate ([Fork PRs and the Mac](#fork-prs-and-the-mac)). Otherwise `plan-tests.py smoke` fails closed on an empty curated
  selection and both smoke test steps refuse to run unfiltered, so a
  `skipped` job means an upstream failure cascade — which fails the gate.

A PR doesn't need the smoke job when it changes only what the build and the
smoke tests never read (Markdown, `docs/`, `LICENSE`, `opencode.json`,
`.coderabbit.yaml`, `.github/` other than `ci.yml`; a file under `Conduit*/` or
`Shared/` always builds, and a rename counts by both names), or when its change is the
same as at an earlier commit of it whose smoke job passed:
`scripts/pr-change-id.py` hashes the PR's diff from its base without hunk
headers or blob ids, and its Markdown by the words the PR adds and removes, so
merging main or resolving a feature map conflict keeps it. That merge commit
is then never built on the PR, which is the ruling for any merge of main
that keeps the change id, not only a feature map conflict (Eric, 2026-10-29,
#1467: the same exposure as a PR that never merged main); main's own run after
the merge still builds, and catches two PRs that break together, as it does
for any PR that wasn't up to date. The review plan in
`opencode-review.yml` hashes the same way with an inline copy of the script,
and `scripts/tests/test_pr_change_id.py` holds the two to the same ids. A
passing Smoke counts whatever PR it ran for (GitHub can't say which PR a run
belonged to), so a commit that passed in a PR into `linked-rooms` or `all-live`
counts for a PR into `main` from the same branch; Markdown under an app or
test folder always builds, since the id counts Markdown only by its words.
A push builds unless it is one commit (main's squash merge, or a merge commit
into `linked-rooms` or `all-live`) of only docs and config, read against the
branch's tip before it, and that tip's own push run passed: a push whose run
GitHub cancelled while it waited (see Budget) was never built, so the next
push builds even if it is docs. The same-change skip is for PRs only, and every
lookup that fails builds.

Branch protection must require **CI Gate** (and nothing else from this
workflow): the jobs behind it are implementation detail, and any job that can
be renamed or split must never be pinned individually — CI v5 removed the
`unit` shard and `ui-smoke` jobs without touching branch protection. The
verdict is produced by `scripts/ci-gate.py`, whose policy is contract-tested.

The gate covers the PR shape only. The nightly workflow (full unit suite,
timing repeats, complete UI suite) never gates a merge; it reports on `main`
every night, and a release is validated by dispatching it on the release ref.

Each run whose Smoke job runs ends with a smoke-selection summary (selected classes per target and
the count left to the nightly run) so the coverage split is visible on the
run page. When the smoke job fails, its annotations and log name the class
and method; there is no retry layer that could turn a genuine unit assertion
into a green run.

## Adding a test

Just add it. The nightly run picks it up through `plan-tests.py hosted`, which
puts every discovered class in a nightly shard — no shard-assignment files to
maintain. Before pushing:

```
python3 scripts/plan-tests.py validate
python3 scripts/plan-tests.py smoke
python3 -m unittest discover -s scripts/tests
```

`validate` checks inventory completeness (every class discovered, none
duplicated or malformed, no cap on how many); `smoke` is the command that actually
reads `scripts/smoke-suite.json`, so it is the one that catches a pinned test
whose class or method was renamed, deleted or moved between targets, or a list
over its cap — the same check the hosted
plan job runs (`validate` runs in the self-test job).

**Hosted smoke coverage is a decision, not a default.** A new test runs on
GitHub before merge only if its class is part of the change (the change's own
classes) or it is pinned in `scripts/smoke-suite.json`; the smoke gate does
not grow with the suite, which is what keeps it cheap (see
[The smoke selection](#the-smoke-selection)). Pin a test when it covers a
risk area the smoke set does not already cover, and swap one out to stay
under the cap. A name in the file that no longer exists fails the plan job, so the
selection cannot silently decay; the timing/performance/dormancy families must
stay out (a contract test enforces that).

**New timing/performance/dormancy class?** Add it to `nightly_only_unit` in
`scripts/hosted-suite.json`, so it runs in the nightly timing job's three
repeats rather than in a unit shard, and stays out of the smoke set.

## Local run directories

The CI workspace uses `ci-derived-data/`, `ci-lane/` and `ci-artifacts/` (all
gitignored); the same paths work for local rehearsal of the scripts.
