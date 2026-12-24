#!/usr/bin/env bash
#
# Shared CI runner primitives for Hermes Conduit CI v2.
#
# Sourced by ci-build-for-testing.sh and ci-prepare-smoke.sh. Bash 3.2 compatible
# (GitHub macOS runners default to /bin/bash).
#
# Helpers:
#   run_with_deadline          - xcodebuild under a wall-clock watchdog; kills
#                                the whole process group (xcodebuild + xctest +
#                                simulator agents) on expiry. Returns 124. Once
#                                the log says the test session ended, the
#                                deadline becomes a bounded finalize grace, so
#                                a hung finalize step cannot spend the rest of
#                                the test budget.
#   bounded_run                - any short command under a deadline so a wedged
#                                CoreSimulatorService costs a bounded warning,
#                                not the job. Output lands in BOUNDED_OUTPUT.
#   simulator_udid             - resolve the destination device UDID.
#   reset_and_boot_simulator   - bounded shutdown/erase/boot recovery.
#   quiet_simulator            - turns off a simulator's unused services
#                                before it boots.
#   now_iso                    - UTC timestamp for lane result documents.
#   decimal_seconds            - a seconds override read as base 10, with a
#                                fallback and a one-day ceiling.

# Whether the test session itself has ENDED and xcodebuild is only finalizing.
# Two markers say so: xcodebuild's own "** TEST [EXECUTE ]SUCCEEDED/FAILED **"
# (printed last, once finalizing is done), and XCTest's top-level suite summary
# ("Test Suite 'Selected tests' passed at ...", 'All tests' for an unfiltered
# run), printed before finalizing, which can hang. Only the LAST top-level
# suite line counts: under -retry-tests-on-failure a failed summary is followed
# by a new "started" line for the retry iteration. The result verdict still
# comes exclusively from the process exit status.
log_has_terminal_result_marker() {
  local last
  grep -q -E '\*\* TEST (EXECUTE )?(SUCCEEDED|FAILED) \*\*' "$1" 2>/dev/null && return 0
  last=$(grep -E "^Test Suite '(Selected tests|All tests)' (started|passed|failed) at " "$1" 2>/dev/null | tail -n 1)
  case "$last" in
    *"' passed at "*|*"' failed at "*) return 0 ;;
  esac
  return 1
}

# Stream log lines not yet printed. $1 = log path, $2 = NAME of the caller's
# variable holding the last printed line count (written back via printf -v).
# NOTE: no local may share that variable's name - a local would shadow the
# caller's binding under bash dynamic scoping and the counter would never
# advance, re-printing the whole log every poll.
stream_new_lines() {
  local logfile="$1"
  local printed_var="$2"
  local total=0
  if [ -f "$logfile" ]; then
    total=$(wc -l < "$logfile" | tr -d ' ')
  fi
  if [ "$total" -gt "${!printed_var}" ]; then
    tail -n +"$(( ${!printed_var} + 1 ))" "$logfile"
    printf -v "$printed_var" '%s' "$total"
  fi
}

# Print a seconds override as a plain decimal number, or $2 when $1 is empty
# or not all digits. Every such value ends up inside $(( )), where bash reads
# a leading zero as octal (08 and 09 abort, 060 is 48) and silently wraps an
# oversized number, possibly to a negative one. So leading zeros are dropped
# as text and anything above one day (86400) is clamped to one day. The
# fallback must itself be all digits: a caller that passes anything else gets
# a message on stderr and status 2, never the bad value printed back.
decimal_seconds() {
  local value="$1"
  case "$2" in
    ''|*[!0-9]*)
      echo "decimal_seconds: fallback '$2' is not a whole number of seconds" >&2
      return 2 ;;
  esac
  case "$value" in ''|*[!0-9]*) value="$2" ;; esac
  value="${value#"${value%%[!0]*}"}"
  [ -z "$value" ] && value=0
  if [ "${#value}" -gt 5 ] || [ "$value" -gt 86400 ]; then
    value=86400
  fi
  printf '%s\n' "$value"
}

# Run the command given after the first two args under a wall-clock deadline
# (arg 1 = budget seconds, arg 2 = log path). Streams the log into the step
# log; returns the command's exit status, or 124 when the deadline killed it.
# The caller owns retry policy - this function never retries.
#
# Finalize grace: as soon as the log says the TEST SESSION is finished, the
# process is only finalizing (writing its xcresult, collecting diagnostics),
# and the deadline becomes NOW + XCODEBUILD_FINALIZE_GRACE_S (default 180s).
# That extends a nearly spent budget, so a completed run is not converted into
# a timeout (run #500) or a truncated result bundle, and it shortens a large
# one, so a hung finalize step cannot spend the rest of the test budget. If a
# retry iteration starts afterwards, the test budget's deadline applies again.
# Success is still only ever returned from the process's real exit status -
# the marker never fakes a result - and a process that outlives the grace
# window is killed and classified as a timeout exactly as before.
run_with_deadline() {
  local budget="$1"
  local log="$2"
  shift 2
  local started deadline poll printed heartbeat timed_out now remaining runner grace
  local finalize_grace grace_granted budget_deadline
  # A non-numeric override would make the deadline arithmetic read it as 0
  # (an instant kill) or abort the script, and a leading zero (08, 09) is
  # invalid octal there; decimal_seconds falls back to 180 and reads base 10.
  finalize_grace=$(decimal_seconds "${XCODEBUILD_FINALIZE_GRACE_S:-}" 180)
  [ "$finalize_grace" -lt 1 ] && finalize_grace=1
  # Poll cadence. 15s keeps hosted-lane log streaming and deadline checks
  # cheap for minute-scale invocations; the state-machine tests shrink it so
  # stub invocations (which exit instantly) do not each pay a full interval.
  poll="${XCODEBUILD_POLL_INTERVAL_S:-15}"
  case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
  [ "$poll" -lt 1 ] && poll=1

  started=$(date +%s)
  budget_deadline=$(( started + budget ))
  deadline=$budget_deadline
  rm -f "$log"

  # Job control (set -m) puts this one background job into its own process
  # group so a deadline kill takes down the command AND its children without
  # signalling this script itself.
  set -m
  xcodebuild "$@" >"$log" 2>&1 3>&- &
  runner=$!
  set +m

  # Poll liveness, stream new output, and enforce the deadline. Sleeps never
  # cross the deadline, so the kill lands within one poll of the budget.
  printed=0
  heartbeat=0
  timed_out=0
  grace_granted=0
  while kill -0 "$runner" 2>/dev/null; do
    now=$(date +%s)
    if log_has_terminal_result_marker "$log"; then
      if [ "$grace_granted" -eq 0 ]; then
        grace_granted=1
        deadline=$(( now + finalize_grace ))
        echo "::warning::xcodebuild's test session ended but the process is still running - allowing "${finalize_grace}"s finalize grace for the xcresult and diagnostics"
      fi
    elif [ "$grace_granted" -eq 1 ]; then
      grace_granted=0
      deadline=$budget_deadline
      echo "xcodebuild started another test iteration - back on its "${budget}"s test budget"
    fi
    remaining=$(( deadline - now ))
    if [ "$remaining" -le 0 ]; then
      timed_out=1
      break
    fi
    stream_new_lines "$log" printed
    heartbeat=$(( heartbeat + 1 ))
    if [ "$(( heartbeat % 4 ))" -eq 0 ]; then
      echo "... xcodebuild still running ($(( now - started ))s elapsed, "${remaining}"s of budget left)"
    fi
    [ "$remaining" -lt "$poll" ] && poll="$remaining"
    sleep "$poll"
    poll="${XCODEBUILD_POLL_INTERVAL_S:-15}"
    case "$poll" in ''|*[!0-9]*) poll=15 ;; esac
    [ "$poll" -lt 1 ] && poll=1
  done
  stream_new_lines "$log" printed

  if [ "$timed_out" -eq 1 ]; then
    if [ "$grace_granted" -eq 1 ]; then
      echo "::error::xcodebuild did not exit within its "${finalize_grace}"s finalize grace after the test session ended - killing the process group (pid $runner)"
    else
      echo "::error::xcodebuild exceeded its "${budget}"s budget - killing the process group (pid $runner)"
    fi
    # TERM the whole group so nothing is orphaned, grace window, then KILL.
    kill -TERM -- "-$runner" 2>/dev/null || kill -TERM "$runner" 2>/dev/null || true
    grace=10
    while [ "$grace" -gt 0 ] && kill -0 "$runner" 2>/dev/null; do
      sleep 1
      grace=$(( grace - 1 ))
    done
    kill -KILL -- "-$runner" 2>/dev/null || kill -KILL "$runner" 2>/dev/null || true
    wait "$runner" 2>/dev/null
    ls -l "$log" || true
    echo "---- last 200 log lines of the timed-out invocation ----"
    tail -n 200 "$log" || true
    echo "--------------------------------------------------------"
    return 124
  fi

  wait "$runner"
}

# Bound a short-lived command with a wall-clock deadline. stdout+stderr are
# captured into BOUNDED_OUTPUT (caller's shell); the return value is the
# command's status, or 124 when the deadline killed it. BOUNDED_OUTPUT is NOT
# visible across a subshell boundary.
#
# The poll interval is 0.2s: bash's kill -0 keeps succeeding on a freshly
# finished background child until it is reaped, so every coarse poll adds a
# fixed floor to EVERY bounded call - and the state-machine suite (and real
# simulator recovery paths) make many of them. 0.2s keeps the floor at
# noise level while the deadline math stays identical.
BOUNDED_OUTPUT=""
bounded_run() {
  local budget="$1"
  shift
  local outfile="$LOG_DIR/bounded-$$.log"
  local runner status grace
  BOUNDED_OUTPUT=""
  set -m
  "$@" >"$outfile" 2>&1 3>&- &
  runner=$!
  set +m
  local deadline=$(( $(date +%s) + budget ))
  while kill -0 "$runner" 2>/dev/null; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "::warning::bounded command exceeded its "${budget}"s budget: $*"
      kill -TERM -- "-$runner" 2>/dev/null || kill -TERM "$runner" 2>/dev/null || true
      grace=3
      while [ "$grace" -gt 0 ] && kill -0 "$runner" 2>/dev/null; do
        sleep 1
        grace=$(( grace - 1 ))
      done
      kill -KILL -- "-$runner" 2>/dev/null || kill -KILL "$runner" 2>/dev/null || true
      wait "$runner" 2>/dev/null
      # Keep whatever the killed command already wrote (partial diagnostics).
      BOUNDED_OUTPUT="$(cat "$outfile" 2>/dev/null)"
      rm -f "$outfile"
      return 124
    fi
    sleep 0.2
  done
  status=0
  wait "$runner" || status=$?
  BOUNDED_OUTPUT="$(cat "$outfile" 2>/dev/null)"
  rm -f "$outfile"
  return "$status"
}

# Exact numeric-component OS version match. $1 = wanted version (the
# SIMULATOR_OS pin), $2 = actual runtime version ("26.0" style). Components
# are compared one at a time, so "26.1" never matches "26.10", a shorter
# form ("26") never silently matches "26.0", and malformed input (empty,
# non-numeric, dot-only, leading/trailing/double dots) never matches.
os_version_matches() {
  local wanted="${1:-}" actual="${2:-}" wc ac
  case "$wanted" in ''|.*|*.|*..*|*[!0-9.]*) return 1 ;; esac
  case "$actual" in ''|.*|*.|*..*|*[!0-9.]*) return 1 ;; esac
  while :; do
    wc="${wanted%%.*}"
    ac="${actual%%.*}"
    [ "$wc" = "$ac" ] || return 1
    if [ "$wanted" = "$wc" ] || [ "$actual" = "$ac" ]; then
      if [ "$wanted" = "$wc" ] && [ "$actual" = "$ac" ]; then
        return 0
      fi
      return 1
    fi
    wanted="${wanted#*.}"
    actual="${actual#*.}"
  done
}

# CoreSimulator runtime key -> dotted version, e.g.
# "com.apple.CoreSimulator.SimRuntime.iOS-26-0" -> "26.0". Non-iOS runtime
# keys and keys with an empty version fail.
simruntime_version() {
  case "${1:-}" in
    *.iOS-*)
      local v="${1##*.iOS-}"
      [ -n "$v" ] || return 1
      printf '%s\n' "$v" | tr '-' '.'
      ;;
    *) return 1 ;;
  esac
}

# Resolve the UDID of the device the destination names (newest iOS runtime
# wins). Numeric MAJOR.MINOR comparison so iOS-26-10 ranks above iOS-26-9.
# When SIMULATOR_OS is set, the lookup is OS-qualified: only a device with
# the pinned name on that exact runtime satisfies the lookup (exact numeric
# component match), and there is no silent fallback to another runtime - so
# the resolved UDID always belongs to the destination xcodebuild will use.
simulator_udid() {
  local json runtime udid runtime_version
  if ! command -v jq >/dev/null 2>&1; then
    echo "::warning::jq not found on runner - cannot resolve simulator UDID for the targeted erase/boot; degrading to xcodebuild-managed boot"
    return 1
  fi
  if ! bounded_run 60 xcrun simctl list devices available -j; then
    return 1
  fi
  json="$BOUNDED_OUTPUT"
  for runtime in $(printf '%s\n' "$json" | jq -r '.devices | keys[]' | grep 'SimRuntime\.iOS' | awk -F'iOS-' '{split($2, a, "-"); printf "%04d.%03d %s\n", a[1] + 0, a[2] + 0, $0}' | sort -rn | awk '{print $2}'); do
    if [ -n "${SIMULATOR_OS:-}" ]; then
      if ! runtime_version="$(simruntime_version "$runtime")" \
         || ! os_version_matches "$SIMULATOR_OS" "$runtime_version"; then
        continue
      fi
    fi
    udid=$(printf '%s\n' "$json" | jq -r --arg rt "$runtime" --arg n "$SIMULATOR_NAME" \
      '.devices[$rt][]? | select(.name == $n) | .udid' | head -n 1)
    if [ -n "$udid" ]; then
      # Hosted preparation may retain this already-read inventory for runtime
      # reporting. The local gate leaves this opt-in unset. Cache failures must
      # never affect device selection or cause another simulator probe.
      if [ -n "${SIMULATOR_INVENTORY_CACHE:-}" ]; then
        (printf '%s\n' "$json" > "$SIMULATOR_INVENTORY_CACHE") 2>/dev/null \
          || echo "::warning::simulator inventory cache unavailable - runtime reporting may be unknown" >&2
      fi
      printf '%s\n' "$udid"
      return 0
    fi
  done
  return 1
}

# Resolve the UDID of THIS run's own device: the run-owned pin when the
# caller provides one (the gate resolves or creates its device before any
# lane and passes it down; UDIDs are unique and never recycled), otherwise
# the same deterministic newest-runtime rule the destination uses.
resolve_own_udid() {
  if [ -n "${SIMULATOR_UDID:-}" ]; then
    printf '%s\n' "$SIMULATOR_UDID"
    return 0
  fi
  simulator_udid
}

# Shut down ONLY this run's own device, and only when exactly one device
# answers to the pinned identity. Shutting down every simulator on the host
# in one command is FORBIDDEN in automation (shared build host - see
# scripts/tests/test_simulator_safety.py), and so is guessing. A run-owned
# SIMULATOR_UDID pin is authoritative. Without a pin, the UDID is
# established from `simctl list devices available -j` by exact name - OS-
# scoped when SIMULATOR_OS pins the runtime, exactly like the destination
# resolution, with no silent fallback - and if the name maps to MORE THAN
# ONE device in that scope (or to none, or jq/the inventory is unavailable)
# the helper REFUSES to touch anything and returns 1 so the caller can fail
# closed instead of shutting down an ambiguous simulator that may belong to
# another project or developer.
shutdown_own_simulator() {
  local json qualified matches udid runtime runtime_version
  if [ -n "${SIMULATOR_UDID:-}" ]; then
    bounded_run 60 xcrun simctl shutdown "$SIMULATOR_UDID" || true
    return 0
  fi
  if [ -z "${SIMULATOR_NAME:-}" ]; then
    echo "::error::SIMULATOR_NAME is not set - cannot establish this run's own device; refusing to shut down any simulator"
    return 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "::error::jq not found - cannot establish this run's own simulator UDID; refusing to shut down any simulator"
    return 1
  fi
  if ! bounded_run 60 xcrun simctl list devices available -j; then
    echo "::error::simctl device inventory unavailable - cannot establish this run's own simulator UDID; refusing to shut down any simulator"
    return 1
  fi
  json="$BOUNDED_OUTPUT"
  qualified="$json"
  if [ -n "${SIMULATOR_OS:-}" ]; then
    for runtime in $(printf '%s\n' "$json" | jq -r '.devices | keys[]' 2>/dev/null | grep 'SimRuntime\.iOS'); do
      if runtime_version="$(simruntime_version "$runtime")" \
         && os_version_matches "$SIMULATOR_OS" "$runtime_version"; then
        continue
      fi
      qualified="$(printf '%s\n' "$qualified" | jq -c --arg rt "$runtime" 'del(.devices[$rt])' 2>/dev/null)" \
        || qualified="$json"
    done
  fi
  matches=$(printf '%s\n' "$qualified" | jq -r --arg n "$SIMULATOR_NAME" \
    '[.devices[][]? | select(.name == $n) | .udid] | unique | .[]' 2>/dev/null | grep -v '^$')
  if [ -z "$matches" ]; then
    echo "::error::no simulator named '$SIMULATOR_NAME' in scope - cannot establish this run's own device; refusing to shut down any simulator"
    return 1
  fi
  if [ "$(printf '%s\n' "$matches" | grep -c .)" -gt 1 ]; then
    echo "::error::simulator name '$SIMULATOR_NAME' is ambiguous (matches UDIDs: $(printf '%s\n' "$matches" | tr '\n' ' ')) - refusing to shut down a device this run may not own"
    return 1
  fi
  udid="$matches"
  bounded_run 60 xcrun simctl shutdown "$udid" || true
}

# Reset the simulator to a known-clean state. $1 = 1 erases the device before
# booting (used before a retry after a timed-out or infrastructure-failed
# attempt).
#
# Return value: when NO erase was requested the reset is best-effort and the
# function returns 0 - xcodebuild boots the destination itself, so callers
# degrade gracefully (every simctl call is deadline-bounded). When an erase
# WAS requested the caller is about to trust this device with a retry, so a
# failed erase, an unresolvable or AMBIGUOUS UDID, or a boot that never
# completes returns 1: the environment cannot be trusted and the caller must
# not run further classes on it.
reset_and_boot_simulator() {
  local erase="${1:-0}"
  local udid
  if ! shutdown_own_simulator; then
    if [ "$erase" -eq 1 ]; then
      echo "::error::could not establish this run's own simulator UDID for the erase - clean simulator recovery unavailable"
      return 1
    fi
    echo "::warning::own-device shutdown unavailable - continuing best-effort (xcodebuild boots the destination itself)"
  fi
  if [ "$erase" -eq 1 ]; then
    echo "::warning::erasing simulator before the retry"
    if ! udid=$(resolve_own_udid); then
      echo "::error::could not resolve simulator UDID for erase - clean simulator recovery unavailable"
      return 1
    fi
    if ! bounded_run 180 xcrun simctl erase "$udid"; then
      echo "::error::simulator erase failed - clean simulator recovery unavailable"
      return 1
    fi
  fi
  # GATE_SLEEP_SCALE: 1 (default) everywhere except the gate's stubbed
  # integration suite, which scales settling sleeps to 0 - deadlines are
  # wall-clock (`date`), so watchdog budgets never depend on this multiplier.
  # Read as base 10 like every other override that reaches $(( )).
  sleep $(( 3 * $(decimal_seconds "${GATE_SLEEP_SCALE:-}" 1) ))
  if ! udid=$(resolve_own_udid); then
    echo "::warning::could not resolve simulator UDID - letting xcodebuild boot the destination itself"
    [ "$erase" -eq 1 ] && return 1
    return 0
  fi
  bounded_run 60 xcrun simctl boot "$udid" || true
  # Wait for a complete boot before handing the device to xcodebuild; a
  # half-booted simulator wedges tests. bootstatus has no timeout flag on
  # Xcode 26 (usage: bootstatus <device> [-bcd]) - the outer bounded_run
  # supplies the deadline.
  if ! bounded_run 200 xcrun simctl bootstatus "$udid" -b; then
    if [ "$erase" -eq 1 ]; then
      echo "::error::simulator did not finish booting after erase - recovery cannot be trusted"
      return 1
    fi
    echo "::warning::simulator bootstatus did not confirm - letting xcodebuild boot the destination itself"
  fi
  return 0
}

# Simulator services no test uses, turned off before it boots
# (quiet_simulator): each was seen running beside a hosted run's tests
# (docs/CI.md has what they cost). Never one Conduit's code calls into: photos,
# contacts, health, calendar, speech, App Intents, calls, the App Store
# region, Apple's on-device model, Vision.
UNUSED_SIMULATOR_SERVICES="
com.apple.apsd
com.apple.chronod
com.apple.amsengagementd
com.apple.amsondevicestoraged
com.apple.appstored
com.apple.itunescloudd
com.apple.financed
com.apple.ap.adprivacyd
com.apple.ap.promotedcontentd
com.apple.siriinferenced
com.apple.intelligenceplatformd
com.apple.intelligencecontextd
com.apple.intelligenceflowd
com.apple.textunderstandingd
com.apple.suggestd
com.apple.parsecd
com.apple.cloudd
com.apple.bird
com.apple.icloudmailagent
com.apple.email.maild
com.apple.dataaccess.dataaccessd
com.apple.weatherd
com.apple.familycircled
com.apple.ScreenTimeAgent
com.apple.UsageTrackingAgent
com.apple.photoanalysisd
com.apple.healthappd
com.apple.activityawardsd
com.apple.activitysharingd
com.apple.fitnesscoachingd
com.apple.homed
com.apple.homeeventsd
com.apple.geoanalyticsd
com.apple.diagnosticextensionsd
"

# Turns those services off in a shut-down simulator ($1), before it boots:
# launchd reads the file as the simulator starts, and keeps it across reboots
# and erases. `simctl spawn ... launchctl disable` writes the same file, but
# hangs for minutes while a hosted simulator boots. Best effort: the tests
# also run beside them, slower.
quiet_simulator() {
  local store="${SIMULATOR_LAUNCHD_ROOT:-/private/var/tmp}/com.apple.CoreSimulator.SimDevice.$1/disabled.plist"
  # shellcheck disable=SC2086
  if python3 - "$store" $UNUSED_SIMULATOR_SERVICES <<'PY'
import os
import plistlib
import sys
store, services = sys.argv[1], sys.argv[2:]
off = {}
if os.path.exists(store):
    with open(store, "rb") as fh:
        off = plistlib.load(fh)
off.update(dict.fromkeys(services, True))
os.makedirs(os.path.dirname(store), mode=0o700, exist_ok=True)
with open(store + ".new", "wb") as fh:
    plistlib.dump(off, fh)
os.replace(store + ".new", store)
PY
  then
    echo "simulator services turned off before its boot: $(printf '%s' "$UNUSED_SIMULATOR_SERVICES" | grep -c .) (in $store)"
  else
    echo "::warning::could not turn off the simulator's unused services - the tests run beside them"
  fi
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Headless CI has no clipboard UI. App-level UIPasteboard access participates
# in the Mac<->simulator automatic clipboard sync, a recurring hang source on
# fresh runners. Must happen before the device's pasteboard daemon first starts.
disable_pasteboard_sync() {
  defaults write com.apple.iphonesimulator PasteboardAutomaticSync -bool false
}

# Deterministic destination string shared by build and lane jobs. Sets the
# global DESTINATION from SIMULATOR_NAME (and optional SIMULATOR_OS). The
# device is resolved once to its UDID so xcodebuild never has to disambiguate
# a name that can match several runtimes - and the arm64 slice is pinned too
# (SIMULATOR_ARCH override), because every Apple Silicon simulator device
# also registers an x86_64-under-Rosetta candidate, which alone triggers
# xcodebuild's "Using the first of multiple matching destinations" warning
# (run 34425462004: both candidates were the SAME UDID, differing only by
# arch). When the UDID cannot be resolved (no jq, wedged
# CoreSimulatorService) the name-based form is kept so behavior degrades to
# the historical lookup instead of failing.
build_destination() {
  DESTINATION="platform=iOS Simulator,name=$SIMULATOR_NAME"
  if [ -n "${SIMULATOR_OS:-}" ]; then
    DESTINATION="$DESTINATION,OS=$SIMULATOR_OS"
  fi
  local udid
  # The run-owned pin (when the caller provides one) is authoritative for
  # the destination too: xcodebuild must target exactly the device this run
  # owns, never a newest-runtime name match.
  if udid=$(resolve_own_udid) && [ -n "$udid" ]; then
    DESTINATION="platform=iOS Simulator,id=$udid,arch=${SIMULATOR_ARCH:-arm64}"
    echo "destination: '$SIMULATOR_NAME' resolved to UDID $udid (arch ${SIMULATOR_ARCH:-arm64})"
  else
    echo "::warning::could not resolve simulator UDID - falling back to the name-based destination"
  fi
}

# Bounded readiness gate for the pinned destination device. Fresh hosted
# runners occasionally reach the build step before CoreSimulator has settled
# its device pairs; xcodebuild then fails destination resolution ("Unable to
# find a device matching the provided destination specifier") with an EMPTY
# available-destinations list, and every downstream lane is skipped. Polling
# `simctl list devices available` observes (and gives CoreSimulator a nudge
# to finish) that settlement. Happy path: the first probe resolves in
# seconds. If the device never appears, this fails fast with the full
# device/runtime inventory instead of a misleading xcodebuild destination
# error. It is strictly a gate: the pinned name is never substituted with
# another device.
wait_for_destination_device() {
  # A non-numeric or leading-zero override must not defeat (or abort) the
  # deadline arithmetic below.
  local budget
  budget=$(decimal_seconds "${DESTINATION_SETTLE_TIMEOUT_S:-}" 180)
  # Wall-clock deadline, not a sleep counter: each simulator_udid probe can
  # itself block up to its own 60s bound on a wedged CoreSimulatorService,
  # and the budget must cap total wall time, not just idle time.
  local started=$(( $(date +%s) ))
  local deadline=$(( started + budget ))
  local udid now waited
  if ! command -v jq >/dev/null 2>&1; then
    echo "::warning::jq not found on runner - skipping destination pre-verification"
    return 0
  fi
  while :; do
    if udid=$(resolve_own_udid) && [ -n "$udid" ]; then
      waited=$(( $(date +%s) - started ))
      if [ "$waited" -gt 0 ]; then
        echo "destination device '$SIMULATOR_NAME' became visible after ${waited}s"
      fi
      return 0
    fi
    now=$(date +%s)
    if [ "$now" -ge "$deadline" ]; then
      echo "::error::destination device '$SIMULATOR_NAME' not available within ${budget}s - destination resolution would fail"
      # Print the inventory even when the bounded probe itself timed out: the
      # partial output is exactly the wedged-state evidence needed here.
      bounded_run 60 xcrun simctl list devices available || true
      printf '%s\n' "$BOUNDED_OUTPUT"
      bounded_run 60 xcrun simctl list runtimes available || true
      printf '%s\n' "$BOUNDED_OUTPUT"
      return 1
    fi
    echo "... waiting for simulator device '$SIMULATOR_NAME' ($(( deadline - now ))s/${budget}s left)"
    sleep 10
  done
}
