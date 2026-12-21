#!/usr/bin/env python3
"""Tests for scripts/profile_codeql_swift_job.py (issue #161).

The fixtures use the line format `gh run view --job {id} --log` writes:
job name, step name, ISO 8601 timestamp with a seven-digit fractional
part, and message, with the timestamp and message separated by a space.
"""

import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout

import profile_codeql_swift_job as profiler


def line(ts, msg):
    """One gh log line at the given second-fraction timestamp."""
    return f"Analyze (swift)\tUNKNOWN STEP\t{ts} {msg}"


# A CodeQL Swift job: checkout, init, traced xcodebuild build, analyze.
CODEQL_LOG = "\n".join([
    line("2026-12-15T11:27:37.9206630Z", "Current runner version: '2.338.2'"),
    line("2026-12-15T11:27:37.9224020Z", "##[group]Runner Image Provisioner"),
    line("2026-12-15T11:27:37.9227990Z", "##[endgroup]"),
    line("2026-12-15T11:27:37.9229000Z", "##[group]Operating System"),
    line("2026-12-15T11:27:37.9229390Z", "macOS"),
    line("2026-12-15T11:27:37.9229740Z", "26.7.3"),
    line("2026-12-15T11:27:37.9230430Z", "##[endgroup]"),
    line("2026-12-15T11:27:37.9230820Z", "##[group]Runner Image"),
    line("2026-12-15T11:27:37.9231300Z", "Image: macos-26-arm64"),
    line("2026-12-15T11:27:37.9232010Z", "Version: 20261207.0551.1"),
    line("2026-12-15T11:27:37.9234980Z", "##[endgroup]"),
    line("2026-12-15T11:27:39.8342490Z", "##[group]Run actions/checkout@aaa"),
    line("2026-12-15T11:27:41.7975710Z", "##[endgroup]"),
    line("2026-12-15T11:27:41.7975710Z", "##[group]Run github/codeql-action/init@bbb"),
    line("2026-12-15T11:28:07.2211580Z", "##[endgroup]"),
    line("2026-12-15T11:28:07.2211580Z", "##[group]Run xcodebuild build -project ExampleApp.xcodeproj"),
    line("2026-12-15T11:28:07.2433350Z", "##[endgroup]"),
    line("2026-12-15T11:30:11.7934810Z", "Command line invocation:"),
    line("2026-12-15T11:30:11.7944830Z", "    /Applications/Xcode_26.6.app/Contents/Developer/usr/bin/xcodebuild build"),
    line("2026-12-15T11:30:28.1679820Z", "Resolve Package Graph"),
    line("2026-12-15T11:38:44.7576190Z", "Resolved source packages:"),
    line("2026-12-15T11:39:14.3520410Z", "CompileSwiftSources normal x86_64 com.apple.xcode.tools.swift.compiler (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:39:14.3529999Z", "    cd /Users/runner/work"),
    line("2026-12-15T11:39:14.3945010Z", "EmitSwiftModule normal x86_64 (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:42:36.3445690Z", "CompileSwift normal x86_64 /path/Bridge.swift (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:42:50.8017750Z", "CompileSwiftSources normal arm64 com.apple.xcode.tools.swift.compiler (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:43:10.3200660Z", "CompileSwift normal arm64 /path/Shim.swift (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:43:10.7592680Z", "Ld /path/SlimBridge.o normal arm64 (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T11:44:52.0938060Z", "** BUILD SUCCEEDED **"),
    line("2026-12-15T11:44:52.6143060Z", "##[group]Run github/codeql-action/analyze@ccc"),
    line("2026-12-15T11:45:30.3795280Z", "Finished writing database (relations: 12.88 MiB)."),
    line("2026-12-15T11:46:09.0918090Z", "Exported results to SARIF (98ms)."),
    line("2026-12-15T11:46:15.0353330Z", "Analysis upload status is complete."),
    line("2026-12-15T11:46:22.5052230Z", "Cleaning up orphan processes"),
]) + "\n"

# The same build without CodeQL: no init or analyze steps.
PLAIN_LOG = "\n".join([
    line("2026-12-15T12:00:00.0000000Z", "Current runner version: '2.338.2'"),
    line("2026-12-15T12:00:01.0000000Z", "##[group]Run actions/checkout@aaa"),
    line("2026-12-15T12:00:03.0000000Z", "##[endgroup]"),
    line("2026-12-15T12:00:03.0000000Z", "##[group]Run xcodebuild build -project ExampleApp.xcodeproj"),
    line("2026-12-15T12:00:33.0000000Z", "Command line invocation:"),
    line("2026-12-15T12:00:33.0000000Z", "    /Applications/Xcode_26.6.app/Contents/Developer/usr/bin/xcodebuild build"),
    line("2026-12-15T12:00:35.0000000Z", "Resolve Package Graph"),
    line("2026-12-15T12:00:37.0000000Z", "Resolved source packages:"),
    line("2026-12-15T12:00:40.0000000Z", "CompileSwiftSources normal arm64 com.apple.xcode.tools.swift.compiler (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T12:01:10.0000000Z", "CompileSwift normal arm64 /path/Bridge.swift (in target 'SlimBridge' from project 'SlimBridge')"),
    line("2026-12-15T12:02:00.0000000Z", "** BUILD SUCCEEDED **"),
    line("2026-12-15T12:02:01.0000000Z", "done"),
]) + "\n"


class ParseLogTest(unittest.TestCase):
    def test_parses_timestamps_with_seven_digit_fraction(self):
        events = profiler.parse_log(line("2026-12-15T11:27:37.9206630Z", "hello"))
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].msg, "hello")
        self.assertEqual(events[0].ts.microsecond, 920663)

    def test_skips_lines_without_the_gh_format(self):
        events = profiler.parse_log("not a log line\n\n" + line("2026-12-15T11:27:37.0000000Z", "hello"))
        self.assertEqual([event.msg for event in events], ["hello"])

    def test_strips_byte_order_mark(self):
        # gh puts the BOM in front of the timestamp of the first line.
        bom_line = "Analyze (swift)\tUNKNOWN STEP\t\ufeff2026-12-15T11:27:37.0000000Z hello"
        events = profiler.parse_log(bom_line)
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].msg, "hello")

    def test_empty_log_raises(self):
        with self.assertRaises(ValueError):
            profiler.phase_table(profiler.parse_log("nothing here\n"))


class PhaseTableTest(unittest.TestCase):
    def setUp(self):
        self.result = profiler.phase_table(profiler.parse_log(CODEQL_LOG))
        self.phases = {phase["name"]: phase for phase in self.result["phases"]}

    def test_all_codeql_phases_present(self):
        for name in ("checkout", "codeql-init", "xcodebuild-startup",
                     "package-resolution", "build-description", "compilation",
                     "finalize-extraction", "query-evaluation", "upload", "cleanup"):
            self.assertIn(name, self.phases, name)

    def test_durations(self):
        # 11:27:37.9206630 .. 11:27:41.7975710 (checkout ends when init starts)
        self.assertAlmostEqual(self.phases["checkout"]["seconds"], 3.8769, places=3)
        # 11:28:07.2211580 .. 11:30:11.7934810 (the xcodebuild startup gap)
        self.assertAlmostEqual(self.phases["xcodebuild-startup"]["seconds"], 124.5723, places=3)
        # 11:30:28.1679820 .. 11:38:44.7576190 (the resolution gap)
        self.assertAlmostEqual(self.phases["package-resolution"]["seconds"], 496.5896, places=3)
        # 11:39:14.3520410 .. 11:44:52.0938060
        self.assertAlmostEqual(self.phases["compilation"]["seconds"], 337.7418, places=3)
        # 11:44:52.6143060 .. 11:45:30.3795280
        self.assertAlmostEqual(self.phases["finalize-extraction"]["seconds"], 37.7652, places=3)

    def test_queue_and_bootstrap_from_metadata(self):
        result = profiler.phase_table(
            profiler.parse_log(CODEQL_LOG),
            run_created_at=profiler.parse_iso("2026-12-15T11:27:34Z"),
            job_started_at=profiler.parse_iso("2026-12-15T11:27:37Z"),
        )
        phases = {phase["name"]: phase for phase in result["phases"]}
        self.assertEqual(phases["queue"]["seconds"], 3.0)
        # 11:27:37.0000000 .. 11:27:37.9206630
        self.assertAlmostEqual(phases["runner-bootstrap"]["seconds"], 0.920663, places=3)

    def test_meta_extraction(self):
        meta = self.result["meta"]
        self.assertEqual(meta["runner_image"], "macos-26-arm64")
        self.assertEqual(meta["runner_image_version"], "20261207.0551.1")
        self.assertEqual(meta["os"], "macOS")
        self.assertEqual(meta["xcode"], "26.6")

    def test_job_window(self):
        self.assertAlmostEqual(self.result["job_seconds"], 1124.5846, places=3)


class PlainJobTest(unittest.TestCase):
    def setUp(self):
        self.result = profiler.phase_table(profiler.parse_log(PLAIN_LOG))
        self.phases = {phase["name"]: phase for phase in self.result["phases"]}

    def test_build_phases_present(self):
        for name in ("checkout", "xcodebuild-startup", "package-resolution",
                     "build-description", "compilation"):
            self.assertIn(name, self.phases, name)

    def test_codeql_phases_absent(self):
        for name in ("codeql-init", "finalize-extraction", "query-evaluation",
                     "upload", "cleanup"):
            self.assertNotIn(name, self.phases, name)

    def test_durations(self):
        self.assertAlmostEqual(self.phases["xcodebuild-startup"]["seconds"], 30.0, places=3)
        self.assertAlmostEqual(self.phases["package-resolution"]["seconds"], 2.0, places=3)
        self.assertAlmostEqual(self.phases["compilation"]["seconds"], 80.0, places=3)


class CompilationBreakdownTest(unittest.TestCase):
    def test_one_block_per_target_and_arch(self):
        result = profiler.phase_table(profiler.parse_log(CODEQL_LOG))
        blocks = result["compilation"]
        self.assertEqual([(b["target"], b["arch"]) for b in blocks],
                         [("SlimBridge", "x86_64"), ("SlimBridge", "arm64")])
        # 11:39:14.3520410 .. 11:42:36.3445690
        self.assertAlmostEqual(blocks[0]["seconds"], 201.9925, places=3)
        # 11:42:50.8017750 .. 11:43:10.3200660
        self.assertAlmostEqual(blocks[1]["seconds"], 19.5183, places=3)

    def test_no_compilation_lines(self):
        log = line("2026-12-15T12:00:00.0000000Z", "hello") + "\n"
        self.assertEqual(profiler.compilation_breakdown(profiler.parse_log(log), None, None), [])


class MainTest(unittest.TestCase):
    def test_table_output(self):
        with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as log:
            log.write(CODEQL_LOG)
            path = log.name
        try:
            out = io.StringIO()
            with redirect_stdout(out):
                code = profiler.main([path])
            self.assertEqual(code, 0)
            text = out.getvalue()
            self.assertIn("package-resolution", text)
            self.assertIn("macos-26-arm64", text)
            self.assertIn("Xcode 26.6", text)
        finally:
            os.unlink(path)

    def test_json_output(self):
        with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as log:
            log.write(PLAIN_LOG)
            path = log.name
        try:
            out = io.StringIO()
            with redirect_stdout(out):
                code = profiler.main([path, "--json"])
            self.assertEqual(code, 0)
            data = json.loads(out.getvalue())
            self.assertEqual(data["meta"]["xcode"], "26.6")
            names = [phase["name"] for phase in data["phases"]]
            self.assertIn("compilation", names)
            self.assertNotIn("upload", names)
        finally:
            os.unlink(path)


class PreResolveStepTest(unittest.TestCase):
    """The codeql-pre-resolve variant runs `xcodebuild -resolvePackageDependencies`
    before the build step; the parser must measure the build step, not it."""

    def setUp(self):
        log = "\n".join([
            line("2026-12-15T17:00:47.0000000Z", "Current runner version: '2.338.2'"),
            line("2026-12-15T17:00:48.0000000Z", "##[group]Run xcodebuild -resolvePackageDependencies -project ExampleApp.xcodeproj"),
            line("2026-12-15T17:00:49.0000000Z", "Command line invocation:"),
            line("2026-12-15T17:00:50.0000000Z", "Resolve Package Graph"),
            line("2026-12-15T17:00:52.0000000Z", "Resolved source packages:"),
            line("2026-12-15T17:01:10.0000000Z", "##[endgroup]"),
            line("2026-12-15T17:01:10.0000000Z", "##[group]Run github/codeql-action/init@bbb"),
            line("2026-12-15T17:01:40.0000000Z", "##[endgroup]"),
            line("2026-12-15T17:01:40.0000000Z", "##[group]Run xcodebuild build -project ExampleApp.xcodeproj"),
            line("2026-12-15T17:03:40.0000000Z", "Command line invocation:"),
            line("2026-12-15T17:03:45.0000000Z", "Resolve Package Graph"),
            line("2026-12-15T17:03:50.0000000Z", "Resolved source packages:"),
            line("2026-12-15T17:04:00.0000000Z", "CompileSwiftSources normal arm64 com.apple.xcode.tools.swift.compiler (in target 'SlimBridge' from project 'SlimBridge')"),
            line("2026-12-15T17:08:00.0000000Z", "** BUILD SUCCEEDED **"),
            line("2026-12-15T17:08:00.0000000Z", "##[group]Run github/codeql-action/analyze@ccc"),
            line("2026-12-15T17:08:40.0000000Z", "Finished writing database (relations: 1 MiB)."),
            line("2026-12-15T17:09:00.0000000Z", "Exported results to SARIF (1ms)."),
            line("2026-12-15T17:09:05.0000000Z", "Analysis upload status is complete."),
        ]) + "\n"
        self.phases = {p["name"]: p["seconds"]
                       for p in profiler.phase_table(profiler.parse_log(log))["phases"]}

    def test_build_step_markers_win_over_the_resolve_step(self):
        # The build step starts at 17:01:40 and xcodebuild prints its first
        # line at 17:03:40: startup is 120s, not the resolve step's 1s.
        self.assertAlmostEqual(self.phases["xcodebuild-startup"], 120.0, places=3)
        # The traced build resolves from 17:03:45 to 17:03:50: 5s, not the
        # pre-resolve step's 2s.
        self.assertAlmostEqual(self.phases["package-resolution"], 5.0, places=3)
        self.assertAlmostEqual(self.phases["compilation"], 240.0, places=3)


if __name__ == "__main__":
    unittest.main()
