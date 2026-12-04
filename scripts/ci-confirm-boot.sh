#!/usr/bin/env bash
# Gives a simulator boot that ci-prepare-smoke.sh couldn't confirm one more
# chance before any test launches the app, after the build has given it time.
#
#   bash scripts/ci-confirm-boot.sh [preparation.json]
#
# The 2026-12-03 Nightly (UI shard 1): `simctl bootstatus -b` outran its
# 200 s budget, the device went to xcodebuild unconfirmed, and the shard's
# first test failed in 178 s with "Failed to launch ... Timed out while
# launching application via Xcode" while the next 16 tests on the same device
# passed. No test had run yet, so this is not a retry of one: it waits for
# the boot again (200 s), and when that doesn't confirm either, shuts the
# device down and boots it once more (another 200 s readiness budget). A
# device that still won't confirm is left to xcodebuild, as before, with a
# warning. A confirmed boot (the usual case) returns at once.
#
# No preparation.json (its reporting failed) or no UDID in it (the name
# fallback) means the boot state is unknown: nothing is called, as before.
#
# Exit 0 always: like the preparation, readiness is best-effort and the tests
# report whatever goes wrong next.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOG_DIR="${LOG_DIR:-ci-lane/destination}"
preparation="${1:-$LOG_DIR/preparation.json}"
[ -f "$preparation" ] || exit 0
read -r confirmed udid < <(python3 - "$preparation" <<'PY' 2>/dev/null
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    doc = {}
print("true" if doc.get("boot_confirmed", True) else "false", doc.get("udid") or "-")
PY
)
[ "${confirmed:-true}" = false ] || exit 0
if [ -z "${udid:-}" ] || [ "$udid" = "-" ]; then
  exit 0
fi
mkdir -p "$LOG_DIR"
export LOG_DIR
# shellcheck source=ci-lib.sh
source "$SCRIPT_DIR/ci-lib.sh"

record() {
  python3 - "$preparation" "$1" <<'PY' 2>/dev/null || true
import json, sys
path, outcome = sys.argv[1:3]
doc = json.load(open(path))
doc["after_build"] = outcome
with open(path, "w") as fh:
    json.dump(doc, fh, indent=2)
    fh.write("\n")
PY
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '\nBoot after the build: %s.\n' "$1" >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
}

started=$(date +%s)
if bounded_run 200 xcrun simctl bootstatus "$udid" -b; then
  echo "::notice title=Simulator boot confirmed after the build::the preparation's bootstatus didn't confirm in its budget; it did $(( $(date +%s) - started ))s after the build"
  record "confirmed on a second wait"
  exit 0
fi
echo "::warning title=Simulator boot unconfirmed::bootstatus didn't confirm after the build either; rebooting ${udid} before the tests"
printf '%s\n' "$BOUNDED_OUTPUT" | tail -n 25
bounded_run 60 xcrun simctl shutdown "$udid" || true
sleep $(( 3 * $(decimal_seconds "${GATE_SLEEP_SCALE:-}" 1) ))
bounded_run 60 xcrun simctl boot "$udid" || true
if bounded_run 200 xcrun simctl bootstatus "$udid" -b; then
  echo "::notice title=Simulator rebooted::boot confirmed after a reboot, $(( $(date +%s) - started ))s after the build"
  record "confirmed after a reboot"
else
  echo "::warning title=Simulator boot unconfirmed::the reboot didn't confirm either - letting xcodebuild boot the destination itself"
  printf '%s\n' "$BOUNDED_OUTPUT" | tail -n 25
  record "unconfirmed after a reboot"
fi
exit 0
