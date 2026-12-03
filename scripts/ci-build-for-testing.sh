#!/usr/bin/env bash
#
# CI v2 build job: build the complete test products EXACTLY ONCE into a
# workspace-anchored DerivedData directory, so the generated .xctestrun and
# every referenced product path is identical on every runner of this repo
# (/Users/runner/work/<repo>/<repo>/...). The Build/ tree is uploaded as an
# artifact and downstream lanes run test-without-building from it.
#
# One retry only: an incremental build (from a restored cache) that fails with
# no error in a source file is retried once from scratch, since the cache
# itself could be the cause. A build its budget stopped with no error in a
# source file goes on once from what it compiled (BUILD_RESUME_TIMEOUT_SECS,
# 900 s by default). Any other failure is deterministic. Budget:
# BUILD_TIMEOUT_SECS per attempt.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/ci-lib.sh"

PROJECT="Conduit.xcodeproj"
SCHEME="Conduit"
# Workspace-anchored by default: GITHUB_WORKSPACE is byte-identical across
# GitHub-hosted runners for the same repository, which is what makes the
# absolute paths inside the .xctestrun portable without rewriting anything.
DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$PWD/ci-derived-data}"
# Read as base 10 with a 1200 fallback: the value goes straight into
# run_with_deadline's $(( )), where a non-numeric or leading-zero override
# would abort the build job.
BUILD_TIMEOUT_SECS=$(decimal_seconds "${BUILD_TIMEOUT_SECS:-}" 1200)
LOG_DIR="ci-lane/build"
mkdir -p "$LOG_DIR"

prep_start=$(date +%s)
if [ -n "${BUILD_DESTINATION:-}" ]; then
  # Hosted jobs (ci-hosted-build.sh) build for a generic simulator: the
  # products and .xctestrun are the same, but neither this script nor
  # xcodebuild has to reach CoreSimulator while the job's simulator boots.
  # With the device as destination, the lookup here took 4-64 s and
  # xcodebuild sat silent until 30-75 s after the boot ended (2026-10-15).
  DESTINATION="$BUILD_DESTINATION"
  echo "build-for-testing: destination $DESTINATION"
else
  SIMULATOR_NAME="${SIMULATOR_NAME:-iPhone 18 Pro}"
  build_destination

  # Destination readiness gate: absorb the fresh-runner CoreSimulator
  # settlement race before spending the build budget on a guaranteed
  # destination-resolution failure (observed as an empty available-destinations
  # list and "Unable to find a device matching the provided destination
  # specifier", which skips every downstream lane).
  if ! wait_for_destination_device; then
    build_status_token="failed"
    printf '{"schema_version": 1, "status": "%s", "duration_s": %d, "started_at": "%s", "finished_at": "%s", "xctestrun": "%s", "shared_artifact": true}\n' \
      "$build_status_token" 0 "$(now_iso)" "$(now_iso)" "" > "$LOG_DIR/build-result.json"
    echo "::error::destination device '$SIMULATOR_NAME' never became available; build-for-testing skipped"
    exit 1
  fi
fi
destination_s=$(( $(date +%s) - prep_start ))

# Build-time trims (2026-10-13: builds of 800-900 s were common and a third of
# a day's runs hit the budget). None of these change what the tests exercise:
# - OTHER_SWIFT_FLAGS -driver-show-incremental: the Swift driver says why it
#   queued each file, for ci-build-rebuild-causes.py. Adding it changed every
#   compile's command, so the first builds after it (2026-12-03) compiled
#   everything once.
# - COMPILER_INDEX_STORE_ENABLE=NO: no IDE index is written alongside every
#   compile (it was on: `-index-store-path` on each swift-frontend call).
# - -enableCodeCoverage NO: the scheme gathers coverage, which instruments
#   every Conduit file (`-profile-generate`); nothing in CI reads coverage.
# - ARCHS = the destination's arch (SIMULATOR_ARCH, arm64 by default, as in
#   build_destination): the embedded Watch app is a dependency on another
#   platform, so ONLY_ACTIVE_ARCH did not apply and it compiled for x86_64
#   too.
# Not whole-module: tried 2026-10-15 (#629), it made the 3-core hosted builds
# slower (full app 20.5 min against 11-16), since the app is one large module
# and whole-module type-checks it on one core.
# -showBuildTimingSummary prints where the time went; the slowest phases are
# echoed after the build and posted as a notice on the job.
#
# Incremental builds from a restored cache (2026-10-15): ci.yml restores the
# DerivedData of the newest build it can reach (main's, or its own branch's),
# so only what changed since recompiles.
# Xcode reuses a result only when its inputs' file info matches exactly, and a
# fresh runner gives every file a new inode and the checkout time. So the
# sources get content-derived timestamps (ci-normalize-mtimes.py), and XCBuild
# is told to ignore device and inode changes, the setting Apple suggests for
# CI caches. The cached SDK modules, and the Xcode and package modules built
# on them, get the current time: a new runner's SDK files are newer than them,
# which rebuilt every SDK module and 288 app files (#3814's Smoke). A failed incremental build with no error in a source file is
# retried once from scratch, in case the cache itself is the problem.
# Hosted runners only: on a developer Mac both would touch the checkout and
# the user's Xcode settings.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  python3 "$SCRIPT_DIR/ci-normalize-mtimes.py" --repo-root . --generated "$PROJECT" \
    --sdk-modules "$DERIVED_DATA_PATH/SDKExplicitPrecompiledModules" \
    --sdk-modules "$DERIVED_DATA_PATH/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules" \
    || echo "::warning::could not stamp the sources by content; this build will recompile everything"
  defaults write com.apple.dt.XCBuild IgnoreFileSystemDeviceInodeChanges -bool YES
  export IgnoreFileSystemDeviceInodeChanges=1
fi
build_kind="clean"
if [ -d "$DERIVED_DATA_PATH/Build/Intermediates.noindex" ]; then
  build_kind="incremental"
fi
echo "build-for-testing: $build_kind build"

# With the packages' checkouts in the restored DerivedData,
# -skipPackageUpdates resolves from them instead of the network. A package
# project.yml pins that the restored checkouts lack (one just added, like
# SwiftMath on 2026-11-30) leaves the flag off, so the build fetches it. A new
# pinned version of a package already there fails the build, and the clean
# retry below resolves it from scratch.
# Whether this xcodebuild knows the flag is asked once: an xcodebuild launch
# took up to 30 s while the job's simulator booted (2026-10-15).
skip_flag_supported=no
case "$(xcodebuild -help 2>&1 || true)" in
  *-skipPackageUpdates*) skip_flag_supported=yes ;;
esac
# The checkout folder of every package project.yml pins: the last part of its
# url, without .git. Only `url:` pins are read (both packages are pinned that
# way); a package pinned another way would need adding here.
pinned_package_checkouts() {
  [ -f project.yml ] || return 0
  awk '/^packages:/ { p = 1; next } /^[^ #]/ { p = 0 }
       p && $1 == "url:" { n = $2; sub(/\.git$/, "", n); sub(/.*\//, "", n); print n }' project.yml
}
skip_package_updates() {
  [ -d "$DERIVED_DATA_PATH/SourcePackages/checkouts" ] || return 0
  local have name
  have=$(ls "$DERIVED_DATA_PATH/SourcePackages/checkouts" | tr '[:upper:]' '[:lower:]')
  for name in $(pinned_package_checkouts | tr '[:upper:]' '[:lower:]'); do
    case "
$have
" in
      *"
$name
"*) ;;
      *) return 0 ;;
    esac
  done
  if [ "$skip_flag_supported" = "yes" ]; then echo "-skipPackageUpdates"; fi
}

run_build() {
  local package_flag
  package_flag=$(skip_package_updates)
  run_with_deadline "$BUILD_TIMEOUT_SECS" "$LOG_DIR/build.log" \
  build-for-testing \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -destination "$DESTINATION" \
  -configuration Debug \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  ${package_flag:+"$package_flag"} \
  -enableCodeCoverage NO \
  -showBuildTimingSummary \
  COMPILER_INDEX_STORE_ENABLE=NO \
  OTHER_SWIFT_FLAGS='$(inherited) -driver-show-incremental' \
  ARCHS="${SIMULATOR_ARCH:-arm64}" \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER=""
}

# ci-hosted-build.sh boots the job's simulator alongside this script and names
# the file its preparation writes when it ends (BUILD_AFTER). The build waits
# for it (2026-10-15, #629, 3-core 7 GB hosted runners): a build beside the
# first boot slowed the boot badly (2 of 3 missed their 200 s readiness
# budget, and the tests then waited 4-7 minutes for the device). No build
# started after the preparation had ended was held up.
#
# No separate package resolution: the timed `-resolvePackageDependencies`
# call that ran first took 105-219 s after the boot and 312 s beside it, for
# the one package the restored checkout already held, while the build's own
# resolution right after took 3 s and then 0.05 s (2026-11-18, #2747, runs
# 44250218036, 44254955888 and 44273352801). A stall in the build's own
# resolution shows in the quiet-stretches notice.
boot_wait_s=""
if [ -n "${BUILD_AFTER:-}" ]; then
  boot_wait_budget="${BUILD_AFTER_TIMEOUT_S:-600}"
  case "$boot_wait_budget" in ''|*[!0-9]*) boot_wait_budget=600 ;; esac
  wait_start=$(date +%s)
  while [ ! -e "$BUILD_AFTER" ] && [ $(( $(date +%s) - wait_start )) -lt "$boot_wait_budget" ]; do
    sleep 2
  done
  boot_wait_s=$(( $(date +%s) - wait_start ))
  if [ -e "$BUILD_AFTER" ]; then
    echo "build-for-testing: waited ${boot_wait_s}s for the simulator to boot"
  else
    echo "::warning::the simulator was still being prepared after ${boot_wait_s}s; building alongside it"
  fi
fi

# Where xcodebuild sits quietly (package resolution, build graph, waiting on
# the simulator service) never shows in the timing summary, which counts only
# tasks. A sampler records the log's length every 2 s; the longest stretches
# without a new line are posted with the line they followed. A clean retry
# starts a fresh timeline, so the notice describes the attempt whose build.log
# it quotes.
timeline="$LOG_DIR/build-timeline.txt"
sampler=""
start_sampler() {
  : > "$timeline"
  (
    t0=$(date +%s)
    while :; do
      lines=$( { wc -l < "$LOG_DIR/build.log"; } 2>/dev/null || echo 0)
      echo "$(( $(date +%s) - t0 )) ${lines// /}" >> "$timeline"
      sleep 2
    done
  ) &
  sampler=$!
}
stop_sampler() {
  if [ -n "$sampler" ]; then kill "$sampler" 2>/dev/null || true; fi
  sampler=""
}
trap stop_sampler EXIT
start_sampler

started_at=$(now_iso)
start=$(date +%s)
status=0
# Poll every 2 s instead of 15: an incremental build can be done in seconds.
XCODEBUILD_POLL_INTERVAL_S=2 run_build || status=$?
# The second grep reads all its input (no -q): stopping early could kill the
# first with SIGPIPE, which pipefail would read as "no source error".
if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ "$build_kind" = "incremental" ] \
  && ! grep -E ':[0-9]+:[0-9]+: error:' "$LOG_DIR/build.log" | grep -F "$PWD/" >/dev/null; then
  echo "::warning::the incremental build failed (exit $status) with no error in a source file; retrying from scratch"
  stop_sampler
  mv "$LOG_DIR/build.log" "$LOG_DIR/build-incremental.log"
  rm -rf "$DERIVED_DATA_PATH"
  build_kind="clean retry"
  status=0
  start_sampler
  XCODEBUILD_POLL_INTERVAL_S=2 run_build || status=$?
fi
# The deadline kills xcodebuild's process group, but the build service it
# started, and that service's compiler jobs, are not in it (the 283 run's
# cleanup still found a swift-frontend). One left running would hold the
# build database the next run opens, or write into DerivedData while Smoke
# saves it as an unfinished build. Hosted runners only: on a developer Mac
# these could be the user's own Xcode builds.
stop_build_services() {
  if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
    pkill -x SWBBuildService 2>/dev/null || true
    pkill -x XCBBuildService 2>/dev/null || true
    pkill -x swift-frontend 2>/dev/null || true
    sleep 2
  fi
}

# A build its budget stopped (exit 124) with no error in a source file gets
# one more run on the same DerivedData, which goes on from what the first one
# compiled. The budget is there to stop a wedged xcodebuild, and a slow hosted
# runner can spend it on a healthy build: on 2026-11-25 (run 45615420344,
# TestFlight 283) the Conduit module started compiling 574 s into the build,
# against 27-349 s on the 31 runs before it, and the 1500 s budget ran out
# mid-compile with no errors. A second stop fails the build.
if [ "$status" -eq 124 ] \
  && ! grep -E ':[0-9]+:[0-9]+: error:' "$LOG_DIR/build.log" | grep -F "$PWD/" >/dev/null; then
  BUILD_RESUME_TIMEOUT_SECS=$(decimal_seconds "${BUILD_RESUME_TIMEOUT_SECS:-}" 900)
  echo "::warning title=Build ran out of its ${BUILD_TIMEOUT_SECS}s budget::no error in a source file; going on from what it compiled, with ${BUILD_RESUME_TIMEOUT_SECS}s more"
  stop_sampler
  mv "$LOG_DIR/build.log" "$LOG_DIR/build-stopped.log"
  stop_build_services
  build_kind="$build_kind, resumed"
  BUILD_TIMEOUT_SECS="$BUILD_RESUME_TIMEOUT_SECS"
  status=0
  start_sampler
  XCODEBUILD_POLL_INTERVAL_S=2 run_build || status=$?
fi
# A PR's Smoke builds only its selected tests' files (SMOKE_FULL_TESTS_SPEC
# names the spec with every test; scripts/smoke-test-sources.py). When it
# failed with source errors in test files alone, the selection may have
# missed a helper: the project is generated with every test and built again
# on the same DerivedData, so only the tests compile. An error in the app
# itself is the PR's, and stands.
source_errors() {
  grep -E ':[0-9]+:[0-9]+: error:' "$LOG_DIR/build.log" | grep -F "$PWD/" || true
}
if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ -n "${SMOKE_FULL_TESTS_SPEC:-}" ] \
  && [ -n "$(source_errors)" ] && ! source_errors | grep -vF "$PWD/ConduitTests/" >/dev/null; then
  echo "::warning title=Building every test::the build with only the selected tests' files failed in ConduitTests alone; generating $SMOKE_FULL_TESTS_SPEC and building again"
  stop_sampler
  mv "$LOG_DIR/build.log" "$LOG_DIR/build-selected-tests.log"
  if xcodegen generate --spec "$SMOKE_FULL_TESTS_SPEC"; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
      python3 "$SCRIPT_DIR/ci-normalize-mtimes.py" --repo-root . --generated "$PROJECT" || true
    fi
    build_kind="$build_kind, every test"
    status=0
    start_sampler
    XCODEBUILD_POLL_INTERVAL_S=2 run_build || status=$?
  else
    echo "::error::xcodegen could not generate $SMOKE_FULL_TESTS_SPEC"
    mv "$LOG_DIR/build-selected-tests.log" "$LOG_DIR/build.log"
  fi
fi
stop_sampler
finished_at=$(now_iso)
duration=$(( $(date +%s) - start ))

# A build that ends stopped by its budget (after the resume above) with no
# error in a source file is unfinished, not broken: ci.yml saves its
# DerivedData under a key of its own so a rerun goes on from it
# (ci-build-cache-keys.py). Anything else leaves no marker.
rm -f "$LOG_DIR/budget-stopped"
if [ "$status" -eq 124 ] \
  && ! grep -E ':[0-9]+:[0-9]+: error:' "$LOG_DIR/build.log" | grep -F "$PWD/" >/dev/null; then
  stop_build_services
  echo "$build_kind" > "$LOG_DIR/budget-stopped"
fi

xctestrun=""
if [ "$status" -eq 0 ]; then
  xctestrun="$(ls -t "$DERIVED_DATA_PATH"/Build/Products/*.xctestrun 2>/dev/null | head -n 1 || true)"
  if [ -z "$xctestrun" ]; then
    echo "::error::build-for-testing produced no .xctestrun under $DERIVED_DATA_PATH/Build/Products"
    status=1
  fi
fi

# build-result.json records this job's own build outcome (diagnostics only:
# the report job that consumed it was removed in CI v3). Values are script-controlled
# (status token, integer seconds, ISO stamps, one path) - safe to printf.
build_status_token="failed"
[ "$status" -eq 0 ] && build_status_token="ok"
printf '{"schema_version": 1, "status": "%s", "duration_s": %d, "started_at": "%s", "finished_at": "%s", "xctestrun": "%s", "shared_artifact": true}\n' \
  "$build_status_token" "$duration" "$started_at" "$finished_at" "$xctestrun" \
  > "$LOG_DIR/build-result.json"

# The first source errors go on the job as annotations, which the API
# serves when the job log can't be read (it comes from storage some
# networks can't reach). A step keeps 10 error annotations: 8 errors and
# the failure line below.
annotate_source_errors() {
  grep -E ':[0-9]+:[0-9]+: error: ' "$LOG_DIR/build.log" | grep -F "$PWD/" | awk '!seen[$0]++' | head -n 8 \
    | while IFS= read -r line; do
        file="${line%%:*}"; rest="${line#*:}"
        row="${rest%%:*}"; rest="${rest#*:}"
        col="${rest%%:*}"; rest="${rest#*: error: }"
        # A workflow command's message escapes % and a carriage return.
        message="${rest//%/%25}"; message="${message//$'\r'/%0D}"
        echo "::error file=${file#"$PWD/"},line=$row,col=$col::$message"
      done
}

if [ "$status" -ne 0 ]; then
  annotate_source_errors
  echo "::error::build-for-testing failed (exit $status); full log: $LOG_DIR/build.log"
  tail -n 100 "$LOG_DIR/build.log" || true
  exit 1
fi

echo "build-for-testing ok in ${duration}s ($build_kind)"
du -sh "$DERIVED_DATA_PATH"/* "$DERIVED_DATA_PATH"/Build/* 2>/dev/null || true
# How many Swift files each target compiled, so a slow incremental build
# shows what it rebuilt (ci-build-compiled-counts.py).
if ! compiled=$(python3 "$SCRIPT_DIR/ci-build-compiled-counts.py" "$LOG_DIR/build.log"); then
  compiled="not counted"
  echo "::warning::could not count the Swift files this build compiled"
fi
echo "build-for-testing: Swift files compiled: ${compiled:-none}"
# What made it recompile: the files whose interface changed and the names
# other files depend on, from the driver's -driver-show-incremental remarks
# (ci-build-rebuild-causes.py). Posted when any target compiled 50 files or
# more, the rebuilds worth chasing.
if ! causes=$(python3 "$SCRIPT_DIR/ci-build-rebuild-causes.py" "$LOG_DIR/build.log"); then
  causes=""
  echo "::warning::could not read what made this build recompile"
fi
if [ -n "$causes" ]; then
  echo "::group::what made this build recompile"
  echo "$causes"
  echo "::endgroup::"
  if printf '%s\n' "$compiled" | grep -Eq '(^|, )([5-9][0-9]|[0-9]{3,}) '; then
    echo "::notice title=Build ${duration}s - what made it recompile (${compiled})::$(printf '%s\n' "$causes" | sed 's/%/%25/g' | awk '{printf "%s%s", (NR > 1 ? "%0A" : ""), $0}')"
  fi
fi
# The notice is readable from the job's annotations, where a long test log
# would bury the build step's output.
timing=$(sed -n '/Build Timing Summary/,$p' "$LOG_DIR/build.log" | grep -E '\| *[0-9.]+ seconds' \
  | sort -t'|' -k2 -rn | head -n 12 || true)
if [ -n "$timing" ]; then
  echo "::group::build timing summary"
  echo "$timing"
  echo "::endgroup::"
  dd_size=$(du -sh "$DERIVED_DATA_PATH" 2>/dev/null | cut -f1 || true)
  prep_note="before the build: destination ${destination_s}s"
  if [ -n "$boot_wait_s" ]; then prep_note="$prep_note, ${boot_wait_s}s waiting for the simulator"; fi
  echo "::notice title=Build ${duration}s ($build_kind build; DerivedData ${dd_size:-?}) - slowest phases::$(printf 'cache: %s\ncompiled: %s\n%s\n%s\n' "${BUILD_CACHE:-not used}" "${compiled:-none}" "$prep_note" "$timing" | sed 's/%/%25/g' | awk '{printf "%s%s", (NR > 1 ? "%0A" : ""), $0}')"
else
  echo "::warning::no Build Timing Summary in $LOG_DIR/build.log"
fi
quiet=$(python3 "$SCRIPT_DIR/ci-build-quiet-stretches.py" "$timeline" "$LOG_DIR/build.log" 2>/dev/null || true)
if [ -n "$quiet" ]; then
  echo "::group::longest quiet stretches of the build"
  echo "$quiet"
  echo "::endgroup::"
  echo "::notice title=Build ${duration}s - longest stretches with no new output::$(printf '%s\n' "$quiet" | sed 's/%/%25/g' | awk '{printf "%s%s", (NR > 1 ? "%0A" : ""), $0}')"
fi
echo "xctestrun=$xctestrun"
exit 0
