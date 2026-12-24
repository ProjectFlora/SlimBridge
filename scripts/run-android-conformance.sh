#!/usr/bin/env bash
# Runs the Android conformance instrumentation on the emulator and pulls the
# report the test writes, for the ci-conformance workflow's android job. It
# lives in one file because the emulator action runs a multi-line `script`
# one line per shell invocation: a variable captured on one line is gone by
# the next, and a multi-line block loses its braces.
#
# The report is pulled before the success gate, so a failed run still leaves
# the record for the validate and upload steps that follow (conformance/
# README.md, "How the harness reads results"). Run from the android/
# directory, with REPORT and TEST_PACKAGE set (the workflow's job env).
set -eu

# bounded_output BOUND_S COMMAND...: runs the command in the background and
# waits at most BOUND_S seconds for it, killing it when the bound elapses.
# Prints the command's stdout; returns 124 when the bound elapsed, else 0.
# The gate's probes are tolerant either way: their output decides, not their
# exit status. The exec keeps the background job the command itself, so the
# kill reaches a stuck adb client directly instead of a shell around it.
bounded_output() {
  local bound_s=$1; shift
  local out_file pid waited_s=0
  out_file=$(mktemp "${TMPDIR:-/tmp}/slimbridge-gate.XXXXXX") || return 1
  ( exec "$@" ) >"$out_file" 2>/dev/null &
  pid=$!
  while [ "$waited_s" -lt "$bound_s" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited_s=$((waited_s + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    # A probe that ignores SIGTERM must not hold the wait below, or the
    # hang this bound exists for comes back: force it after a grace period.
    grace_s=5
    while kill -0 "$pid" 2>/dev/null && [ "$grace_s" -gt 0 ]; do
      sleep 1
      grace_s=$((grace_s - 1))
    done
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$out_file"
    return 124
  fi
  wait "$pid" 2>/dev/null || true
  cat "$out_file"
  rm -f "$out_file"
  return 0
}

# The emulator action's boot wait polls sys.boot_completed and tolerates
# "adb: device offline" along the way (#277), so the device can still be
# offline or settling when this script starts, and `set -eu` would turn a
# transient failure of the install below into a hard job failure. Wait until
# the device reports state "device" and boot completion, within a bound:
# after the action's own wait this normally passes on the first poll.
#
# Every probe is bounded by the time left of the bound, and readiness only
# counts within the bound (Orca Bot review of PR #280): an adb client stuck
# on an unhealthy transport must not hold the loop past the bound -- the job
# would then end only at its 60-minute timeout, without the error below --
# and a probe that answers after the deadline must not slip through it.
# The knobs are overridable so scripts/test_run_android_conformance.py can
# exercise the gate in seconds, like publish-maven-central.sh's poll knobs.
BOOT_WAIT_LIMIT_S="${BOOT_WAIT_LIMIT_S:-120}"
BOOT_POLL_INTERVAL_S="${BOOT_POLL_INTERVAL_S:-2}"

start_s=$SECONDS
while true; do
  elapsed_s=$((SECONDS - start_s))
  if [ "$elapsed_s" -ge "$BOOT_WAIT_LIMIT_S" ]; then
    echo "::error::The emulator did not reach state 'device' with sys.boot_completed=1 within ${BOOT_WAIT_LIMIT_S} s (last state: ${state:-none}, boot_completed: ${boot:-unset})"
    exit 1
  fi
  remaining_s=$((BOOT_WAIT_LIMIT_S - elapsed_s))
  state=$(bounded_output "$remaining_s" adb get-state || true)
  remaining_s=$((BOOT_WAIT_LIMIT_S - (SECONDS - start_s)))
  boot=$(bounded_output "$remaining_s" adb shell getprop sys.boot_completed | tr -d '\r' || true)
  # Ready and still within the bound. A probe that answers at or after the
  # deadline falls through to the top of the loop, which fails with the
  # readiness error instead of accepting the late answer.
  if [ "$state" = "device" ] && [ "$boot" = "1" ] && [ $((SECONDS - start_s)) -lt "$BOOT_WAIT_LIMIT_S" ]; then
    break
  fi
  sleep "$BOOT_POLL_INTERVAL_S"
done

adb uninstall "$TEST_PACKAGE" >/dev/null 2>&1 || true
adb install -r -t slimbridge/build/outputs/apk/androidTest/debug/slimbridge-debug-androidTest.apk

# am instrument exits 0 even when a test fails, so the run's output is the
# gate: it reports "OK (1 test)" only when the test passed. A failed case, a
# missing case (the test's one-result-per-case check), or a crash all leave
# it out and fail the job here.
instrument_output=$(adb shell am instrument -w -e class net.projectflora.slimbridge.ConformanceTests "$TEST_PACKAGE/androidx.test.runner.AndroidJUnitRunner" 2>&1) || true
echo "$instrument_output"

adb exec-out run-as "$TEST_PACKAGE" cat files/conformance-report.json > "$REPORT" || true
adb uninstall "$TEST_PACKAGE" >/dev/null 2>&1 || true

if ! echo "$instrument_output" | grep -q "OK ("; then
  echo "::error::The conformance instrumentation did not report success (see the output above)"
  exit 1
fi
