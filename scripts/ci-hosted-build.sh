#!/usr/bin/env bash
# CI v4: build the test products on THIS runner, then boot the pinned
# simulator for the tests. One at a time, and the build first: a hosted runner
# has 3 cores and 7 GB. A build beside the simulator's boot starves the boot
# (#629), and beside a booted, idle simulator it compiles at about half speed:
# the same full app took 558-595 s with none booted and 1253-1345 s with one
# (2026-12-20 to 12-23; docs/CI.md).
# Exports XCRUN_FILE, DESTINATION and SIMULATOR_UDID for the later steps
# through $GITHUB_ENV.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
mkdir -p ci-lane
DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$PWD/ci-derived-data}"
export DERIVED_DATA_PATH

# The build targets a generic simulator and needs no device, so none has to be
# found or booted for it. The tests run on the booted device (DESTINATION,
# from the preparation).
export BUILD_DESTINATION="${BUILD_DESTINATION:-generic/platform=iOS Simulator}"

step_start=$(date +%s)
build_rc=0
bash "$SCRIPT_DIR/ci-build-for-testing.sh" || build_rc=$?
build_s=$(( $(date +%s) - step_start ))
if [ "$build_rc" -ne 0 ]; then
  echo "::error::build-for-testing failed (exit $build_rc) after ${build_s}s"
  exit "$build_rc"
fi

# SMOKE_BOOT=0: a run that runs no tests (a PR's or a push's Smoke, since
# Eric's 2026-12-05 ruling; the scheduled run on main tests) boots no
# simulator: that took 120-360 s of every PR (docs/CI.md).
if [ "${SMOKE_BOOT:-1}" = "0" ]; then
  echo "::notice title=Build done after ${build_s}s::no simulator booted: this run builds only"
  exit 0
fi

boot_start=$(date +%s)
prepare_rc=0
echo "::group::simulator preparation"
bash "$SCRIPT_DIR/ci-prepare-smoke.sh" || prepare_rc=$?
echo "::endgroup::"
if [ "$prepare_rc" -ne 0 ]; then
  echo "::error::simulator preparation failed (exit $prepare_rc) after a ${build_s}s build"
  exit "$prepare_rc"
fi

# A boot the preparation couldn't confirm gets one more wait, and a reboot
# when that fails, before any test launches the app (scripts/ci-confirm-boot.sh,
# the 2026-12-03 Nightly's first-launch timeout). Returns at once otherwise.
bash "$SCRIPT_DIR/ci-confirm-boot.sh" || true
echo "::notice title=Build done after ${build_s}s - simulator ready $(( $(date +%s) - boot_start ))s later::the step took $(( $(date +%s) - step_start ))s"

xctestrun=$(ls -t "$DERIVED_DATA_PATH"/Build/Products/*.xctestrun 2>/dev/null | head -n 1 || true)
if [ -z "$xctestrun" ]; then
  echo "::error::no .xctestrun under $DERIVED_DATA_PATH/Build/Products"
  exit 1
fi
printf 'XCRUN_FILE=%s\n' "$xctestrun" >> "${GITHUB_ENV:-/dev/null}"
