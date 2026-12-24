#!/usr/bin/env bash
# Answers whether a failed hosted test invocation lost its simulator runtime
# before any test ran, and if so records why and reboots the device, so the
# caller can run that invocation once more.
#
#   bash scripts/ci-recover-lost-runtime.sh <xcodebuild log>
#
# Exit 0: the log has the lost-runtime signature and no test ran; the
# diagnostics are printed and the device was rebooted. Retry once.
# Exit 1: anything else (a real failure, or a test already ran). Don't retry.
#
# A second signature (the 12-01 Nightly, issue 3687): xcodebuild found no
# device for its destination, "Unable to find a device matching the provided
# destination specifier", naming the job's own SIMULATOR_UDID, before any
# test. The device itself is gone, so a reboot can't bring it back: a new
# device of the same type (SIMULATOR_NAME) is made on the newest iOS runtime
# still installed that takes it, and booted. Its destination is written to
# $LOST_RUNTIME_DESTINATION_FILE (the caller sources it before the retry) and
# to $GITHUB_ENV for the job's later steps.
#
# The 2026-11-17 Nightly lost two of its five test jobs this way: the iOS 27.2
# runtime that the device had booted on was gone at install, every invocation
# failed in seconds with "The iOS 27.2 simulator runtime is not available ...
# runtime path not found", while `simctl list runtimes` still listed it and
# the other jobs on the same image ran. No test runs before the install, so a
# second attempt is not a retry of a test; the job still fails if it fails
# again, and the diagnostics say which runtime path went missing.
set -uo pipefail

log="${1:-}"
[ -n "$log" ] && [ -f "$log" ] || exit 1
vanished=false
if grep -q 'simulator runtime is not available' "$log"; then
  :
elif [ -n "${SIMULATOR_UDID:-}" ] \
     && grep -q 'Unable to find a device matching the provided destination specifier' "$log" \
     && grep -qF "id:$SIMULATOR_UDID" "$log"; then
  vanished=true
else
  exit 1
fi
# A test case already started: whatever failed, it is not the install.
if grep -qE "^Test Case '" "$log"; then
  exit 1
fi
destination_file="${LOST_RUNTIME_DESTINATION_FILE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lost-runtime-destination.env}"
# Nothing to take up unless this recovery makes a new device.
: > "$destination_file" 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOG_DIR="${LOG_DIR:-$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lost-runtime.XXXXXX")}"
mkdir -p "$LOG_DIR"
export LOG_DIR
# shellcheck source=ci-lib.sh
source "$SCRIPT_DIR/ci-lib.sh"

if [ "$vanished" = true ]; then
  echo "::warning title=Simulator device lost::the destination's device ${SIMULATOR_UDID} was gone before any test ran; making a new '${SIMULATOR_NAME:-?}' on an installed runtime and running the invocation once more"
else
  echo "::warning title=Simulator runtime lost::the destination's simulator runtime was not available at install (no test ran); rebooting ${SIMULATOR_UDID:-the device} and running the invocation once more"
fi
echo "::group::simulator runtime diagnostics"
if bounded_run 60 xcrun simctl list runtimes -j; then
  runtimes_json="$BOUNDED_OUTPUT"
  # Each iOS runtime's bundle path, and whether it is on disk now.
  if command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$runtimes_json" \
      | jq -r '.runtimes[]? | select(.identifier | test("iOS")) | "\(.identifier) \(.buildversion // "?") \(.bundlePath // "-")"' 2>/dev/null \
      | while read -r identifier build path; do
          if [ -e "$path" ]; then state="present"; else state="MISSING"; fi
          echo "$identifier ($build): $path [$state]"
        done | tee "$LOG_DIR/lost-runtime-paths.txt"
    # Kept on the run page too: a recovered loss leaves the job green, and
    # nobody opens a green job's log.
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      {
        echo "### Simulator runtime lost before any test ran (rebooted, ran once more)"
        echo '```'
        cat "$LOG_DIR/lost-runtime-paths.txt"
        echo '```'
      } >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
    fi
  else
    printf '%s\n' "$runtimes_json"
  fi
fi
bounded_run 60 xcrun simctl runtime list && printf '%s\n' "$BOUNDED_OUTPUT"
df -h / 2>/dev/null || true
echo "::endgroup::"

# A device of SIMULATOR_NAME's type on the newest available iOS runtime
# that takes it, trying older ones if the create fails; it becomes this
# job's device (SIMULATOR_UDID, DESTINATION).
recreate_vanished_device() {
  local type="${SIMULATOR_NAME:-}" candidates runtime udid
  if [ -z "$type" ]; then
    echo "::error::SIMULATOR_NAME is not set - cannot make a new device of the lost one's type"
    return 1
  fi
  command -v jq >/dev/null 2>&1 || { echo "::error::jq not found - cannot pick a runtime for a new device"; return 1; }
  bounded_run 60 xcrun simctl list runtimes -j || return 1
  candidates=$(printf '%s\n' "$BOUNDED_OUTPUT" | jq -r --arg t "$type" '
    [.runtimes[]?
      | select((.identifier // "") | test("SimRuntime\\.iOS"))
      | select(.isAvailable == true)
      | select(((.supportedDeviceTypes // []) | length) == 0
               or any(.supportedDeviceTypes[]; .name == $t))]
    | sort_by(.version // "0" | split(".") | map(tonumber? // 0))
    | reverse | .[].identifier' 2>/dev/null)
  for runtime in $candidates; do
    if bounded_run 60 xcrun simctl create "$type" "$type" "$runtime"; then
      udid=$(printf '%s\n' "$BOUNDED_OUTPUT" | tail -n 1 | tr -d '[:space:]')
      [ -n "$udid" ] || continue
      echo "new device: '$type' on $runtime, $udid"
      SIMULATOR_UDID="$udid"
      export SIMULATOR_UDID
      build_destination
      reset_and_boot_simulator 0 || true
      quiet_simulator "$SIMULATOR_UDID"
      printf 'DESTINATION=%q\nSIMULATOR_UDID=%q\n' "$DESTINATION" "$SIMULATOR_UDID" > "$destination_file"
      if [ -n "${GITHUB_ENV:-}" ]; then
        printf 'DESTINATION=%s\nSIMULATOR_UDID=%s\n' "$DESTINATION" "$SIMULATOR_UDID" >> "$GITHUB_ENV"
      fi
      return 0
    fi
  done
  echo "::error::no installed iOS runtime took a new '$type' - the shard can't run again"
  return 1
}

if [ "$vanished" = true ]; then
  recreate_vanished_device || exit 1
  exit 0
fi
reset_and_boot_simulator 0 || true
exit 0
