"""Tests for scripts/run-android-conformance.sh's emulator readiness gate.

A fake adb on PATH stands in for the emulator: it answers the gate's
get-state and getprop probes from environment variables -- and can block
inside a probe, the stuck-transport case the gate's bound exists for -- then
answers the install, instrumentation, and report-pull calls the script makes
after the gate, so the whole script runs here without an emulator, an APK,
or a network. The gate's bound and poll interval are overridable
(BOOT_WAIT_LIMIT_S, BOOT_POLL_INTERVAL_S) the way publish-maven-central.sh's
polling knobs are, so every test finishes in seconds.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
HARNESS = os.path.join(SCRIPTS_DIR, "run-android-conformance.sh")

FAKE_ADB = """#!/usr/bin/env bash
# Stub adb for the readiness-gate tests. Logs every call, then answers the
# gate probes and the post-gate commands from the environment:
#   FAKE_ADB_STATE          printed by get-state (default: device)
#   FAKE_ADB_BOOT           printed by the getprop probe (default: 1)
#   FAKE_ADB_STATE_OFFLINE  printed by get-state while the call count is at
#                           or below FAKE_ADB_READY_AFTER (default: offline)
#   FAKE_ADB_READY_AFTER    number of get-state calls that stay offline
#   FAKE_ADB_BLOCK_GETPROP  block inside the getprop probe for this many
#                           seconds; exec so the gate's kill reaches it
#   FAKE_ADB_IGNORE_TERM     also ignore SIGTERM in the blocked probe (the
#                           disposition is inherited across the exec), so
#                           only the force-kill ends it
echo "adb $*" >>"$FAKE_ADB_CALLS"
case "$1" in
  get-state)
    calls=$(grep -c 'get-state' "$FAKE_ADB_CALLS" 2>/dev/null || true)
    if [ -n "${FAKE_ADB_READY_AFTER:-}" ] && [ "${calls:-0}" -le "${FAKE_ADB_READY_AFTER:-0}" ]; then
      echo "${FAKE_ADB_STATE_OFFLINE:-offline}"
    else
      echo "${FAKE_ADB_STATE:-device}"
    fi
    ;;
  shell)
    if [ "$2" = "getprop" ]; then
      if [ -n "${FAKE_ADB_BLOCK_GETPROP:-}" ]; then
        if [ -n "${FAKE_ADB_IGNORE_TERM:-}" ]; then
          trap '' TERM
        fi
        exec sleep "$FAKE_ADB_BLOCK_GETPROP"
      fi
      echo "${FAKE_ADB_BOOT:-1}"
    else
      echo "OK (1 test)"
    fi
    ;;
  exec-out)
    echo '{"results": []}'
    ;;
  *)
    exit 0
    ;;
esac
"""


class ReadinessGateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="slimbridge-gate-test.")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = os.path.join(self.tmp, "bin")
        os.mkdir(bin_dir)
        self.fake_adb = os.path.join(bin_dir, "adb")
        with open(self.fake_adb, "w", encoding="utf-8") as handle:
            handle.write(FAKE_ADB)
        os.chmod(self.fake_adb, os.stat(self.fake_adb).st_mode
                 | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        self.calls = os.path.join(self.tmp, "adb-calls.log")
        with open(self.calls, "w", encoding="utf-8"):
            pass
        self.report = os.path.join(self.tmp, "conformance-report.json")

    def run_harness(self, env_overrides=None, timeout=60):
        env = os.environ.copy()
        env.update({
            "PATH": os.path.join(self.tmp, "bin") + os.pathsep + env.get("PATH", ""),
            "FAKE_ADB_CALLS": self.calls,
            "REPORT": self.report,
            "TEST_PACKAGE": "net.projectflora.slimbridge.test",
        })
        env.update(env_overrides or {})
        return subprocess.run(
            ["bash", HARNESS], capture_output=True, text=True, env=env,
            cwd=self.tmp, timeout=timeout)

    def gate_calls(self):
        with open(self.calls, encoding="utf-8") as handle:
            return [line for line in handle.read().splitlines()
                    if line.startswith("adb ")]

    def test_the_gate_passes_when_the_device_is_ready(self):
        # The ready device goes straight through the gate: the script then
        # installs, instruments, and pulls the report as before.
        result = self.run_harness()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        output = result.stdout + result.stderr
        self.assertNotIn("::error::", output)
        calls = self.gate_calls()
        self.assertEqual(calls[0], "adb get-state")
        self.assertIn("adb shell getprop sys.boot_completed", calls)
        self.assertTrue(any(call.startswith("adb install ") for call in calls))
        self.assertTrue(os.path.exists(self.report))

    def test_a_stuck_probe_cannot_hold_the_gate_past_its_bound(self):
        # Orca Bot's case: the getprop probe never answers (here it blocks
        # for 45 s). The gate must kill the probe at the bound and print the
        # readiness error -- not hang to the job's 60-minute timeout, and
        # not accept a late answer. With the bound unenforced inside the
        # probe this test cannot finish: the subprocess timeout fires.
        started = time.monotonic()
        result = self.run_harness(
            {"FAKE_ADB_BLOCK_GETPROP": "45", "BOOT_WAIT_LIMIT_S": "3",
             "BOOT_POLL_INTERVAL_S": "1"},
            timeout=30)
        elapsed = time.monotonic() - started
        self.assertNotEqual(result.returncode, 0)
        output = result.stdout + result.stderr
        self.assertIn("::error::", output)
        self.assertIn("within 3 s", output)
        # The error reports the last probe results: get-state answered,
        # the killed getprop probe left boot_completed unset.
        self.assertIn("last state: device", output)
        self.assertIn("boot_completed: unset", output)
        # The bound is 3 s plus the poll interval and probe granularity:
        # far below the 45 s the blocked probe would have needed.
        self.assertLess(elapsed, 20)

    def test_a_probe_that_ignores_sigterm_is_forced_and_the_gate_still_ends(self):
        # The escalation path: the blocked probe also ignores SIGTERM, so
        # the grace period expires, the gate force-kills it, and the run
        # still ends with the readiness error instead of hanging on the
        # probe. Without the escalation the wait below the kill would block
        # for the probe's full 45 s and the subprocess timeout would fire.
        started = time.monotonic()
        result = self.run_harness(
            {"FAKE_ADB_BLOCK_GETPROP": "45", "FAKE_ADB_IGNORE_TERM": "1",
             "BOOT_WAIT_LIMIT_S": "3", "BOOT_POLL_INTERVAL_S": "1"},
            timeout=40)
        elapsed = time.monotonic() - started
        self.assertNotEqual(result.returncode, 0)
        output = result.stdout + result.stderr
        self.assertIn("::error::", output)
        self.assertIn("within 3 s", output)
        # Bound (3 s) + grace (5 s) + poll granularity, far below 45 s.
        self.assertLess(elapsed, 30)

    def test_the_gate_waits_until_the_device_reports_ready(self):
        # The first two get-state calls answer "offline" (the settling
        # device of #277); the gate polls until the third says "device"
        # and then passes the run through.
        result = self.run_harness(
            {"FAKE_ADB_READY_AFTER": "2", "BOOT_WAIT_LIMIT_S": "30",
             "BOOT_POLL_INTERVAL_S": "0"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        output = result.stdout + result.stderr
        self.assertNotIn("::error::", output)
        get_state_calls = [call for call in self.gate_calls()
                           if call == "adb get-state"]
        self.assertGreaterEqual(len(get_state_calls), 3)


if __name__ == "__main__":
    unittest.main()