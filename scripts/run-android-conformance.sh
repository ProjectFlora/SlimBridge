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

# The emulator action's boot wait polls sys.boot_completed and tolerates
# "adb: device offline" along the way (#277), so the device can still be
# offline or settling when this script starts, and `set -eu` would turn a
# transient failure of the install below into a hard job failure. Wait until
# the device reports state "device" and boot completion, within a bound:
# after the action's own wait this normally passes on the first poll.
BOOT_WAIT_LIMIT_S=120
while true; do
  state=$(adb get-state 2>/dev/null || true)
  boot=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)
  if [ "$state" = "device" ] && [ "$boot" = "1" ]; then
    break
  fi
  if [ "$SECONDS" -ge "$BOOT_WAIT_LIMIT_S" ]; then
    echo "::error::The emulator did not reach state 'device' with sys.boot_completed=1 within ${BOOT_WAIT_LIMIT_S} s (last state: ${state:-none}, boot_completed: ${boot:-unset})"
    exit 1
  fi
  sleep 2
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
