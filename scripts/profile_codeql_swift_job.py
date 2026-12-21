#!/usr/bin/env python3
"""Separate the phases of a Swift CI job log into durations (issue #161).

Reads the log of one GitHub Actions job in the format `gh run view --job
{id} --log` writes (job, step, ISO 8601 timestamp, and message, with the
timestamp and message separated by a space) and prints how long each phase
of the job took:

- queue: run creation to job start, when the run and job timestamps are
  given with --run-created-at and --job-started-at (includes runner
  provisioning, so it is an approximation of the queued time)
- runner-bootstrap: job start to the first log line
- checkout: first log line to the end of the checkout step
- codeql-init: CodeQL init step to the build step
- xcodebuild-startup: build step start to xcodebuild's first output
- package-resolution: "Resolve Package Graph" to "Resolved source packages"
- build-description: resolution to the first CompileSwiftSources line
- compilation: first CompileSwiftSources line to BUILD SUCCEEDED/FAILED,
  plus an approximate per-target/architecture breakdown
- finalize-extraction: CodeQL analyze step to "Finished writing database"
  (the TRAP import that turns the traced build into the database)
- query-evaluation: database written to SARIF export
- upload: SARIF export to "Analysis upload status is complete."
- cleanup: upload to the last log line

Phases whose markers are absent (a plain build without CodeQL, for example)
are left out of the report. The per-target compilation breakdown is a
heuristic: task lines that are not compilation lines close the open blocks,
and a block ends at its last compilation line.

Usage:
    gh run view --repo {owner}/{repo} --job {job-id} --log > job.log
    python3 scripts/profile_codeql_swift_job.py job.log \
        --run-created-at 2026-12-15T11:27:34Z \
        --job-started-at 2026-12-15T11:27:37Z

`--json` prints the same data as JSON instead of a table.
"""

import argparse
import json
import re
import sys
from datetime import datetime, timezone

# One log line: job, step, timestamp, message. The timestamp and the
# message are separated by a space, and the first line of a log written by
# gh may carry a UTF-8 BOM in front of the timestamp.
LINE_RE = re.compile(
    r"^[^\t]*\t[^\t]*\t\ufeff?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})\.(\d+)Z (.*)$"
)

# Phase boundaries, matched against the message of a log line. The build
# group requires "xcodebuild build" so that a preceding
# "xcodebuild -resolvePackageDependencies" step (the codeql-pre-resolve
# variant) is not mistaken for the build step.
INIT_GROUP = re.compile(r"^##\[group\]Run github/codeql-action/init")
CHECKOUT_GROUP = re.compile(r"^##\[group\]Run actions/checkout")
ENDGROUP = re.compile(r"^##\[endgroup\]")
BUILD_GROUP = re.compile(r"^##\[group\]Run xcodebuild build")
ANALYZE_GROUP = re.compile(r"^##\[group\]Run github/codeql-action/analyze")
COMMAND_LINE = re.compile(r"^Command line invocation:")
RESOLVE_START = re.compile(r"^Resolve Package Graph\s*$")
RESOLVE_END = re.compile(r"^Resolved source packages:")
COMPILE_START = re.compile(r"^CompileSwiftSources")
BUILD_SUCCEEDED = re.compile(r"\*\* BUILD SUCCEEDED \*\*")
BUILD_FAILED = re.compile(r"BUILD FAILED")
DATABASE_WRITTEN = re.compile(r"^Finished writing database")
SARIF_EXPORTED = re.compile(r"^Exported results to SARIF")
UPLOAD_COMPLETE = re.compile(r"^Analysis upload status is complete\.")

# Compilation lines of the per-target breakdown.
COMPILE_SOURCES_RE = re.compile(
    r"^CompileSwiftSources normal (\S+) com\.apple\.xcode\.tools\.swift\.compiler "
    r"\(in target '([^']+)'"
)
COMPILE_RE = re.compile(r"^CompileSwift normal (\S+) .*\(in target '([^']+)'")

# Lines inside a compilation block that do not close it: compilation and
# module-emission task lines, shell echoes, blank lines, and compiler notes
# and warnings.
BLOCK_OPEN_RE = re.compile(r"^(CompileSwift|EmitSwiftModule|    |$|note:|warning:|\d{4}-)")

RUNNER_IMAGE_RE = re.compile(r"^Image: (\S+)$")
RUNNER_IMAGE_VERSION_RE = re.compile(r"^Version: (\S+)$")
OS_RE = re.compile(r"^macOS$")
XCODE_RE = re.compile(r"Xcode_(\d+(?:\.\d+)?)\.app")


class Event:
    """One parsed log line."""

    __slots__ = ("ts", "msg")

    def __init__(self, ts, msg):
        self.ts = ts
        self.msg = msg


def parse_timestamp(date, frac):
    """Build an aware UTC datetime from log timestamp parts.

    The fractional part of a gh log timestamp can have more digits than
    datetime supports, so only the first six are kept.
    """
    micro = int((frac + "000000")[:6])
    return datetime.strptime(date, "%Y-%m-%dT%H:%M:%S").replace(
        microsecond=micro, tzinfo=timezone.utc
    )


def parse_log(text):
    """Parse gh log output into a list of Events, skipping other lines."""
    events = []
    for line in text.splitlines():
        match = LINE_RE.match(line.lstrip("\ufeff"))
        if match:
            events.append(Event(parse_timestamp(match.group(1), match.group(2)), match.group(3)))
    return events


def find(events, pattern, after=0):
    """Index of the first event at or after `after` whose message matches."""
    for index in range(after, len(events)):
        if pattern.search(events[index].msg):
            return index
    return None


def span(events, start, end):
    """Duration in seconds between two event indexes, or None."""
    if start is None or end is None or end < start:
        return None
    return (events[end].ts - events[start].ts).total_seconds()


def phase_table(events, run_created_at=None, job_started_at=None):
    """Compute the phase durations of one job log.

    Returns a dict with the job window, the runner and Xcode metadata, an
    ordered list of phases (name, start, end, seconds; start and end are
    ISO strings or None), and the per-target compilation breakdown.
    """
    if not events:
        raise ValueError("no parsable log lines found")

    init = find(events, INIT_GROUP)
    build = find(events, BUILD_GROUP)
    analyze = find(events, ANALYZE_GROUP)
    command_line = find(events, COMMAND_LINE, after=build or 0)
    resolve_start = find(events, RESOLVE_START, after=build or 0)
    resolve_end = find(events, RESOLVE_END, after=resolve_start or (build or 0))
    compile_start = find(events, COMPILE_START, after=build or 0)
    build_end = find(events, BUILD_SUCCEEDED, after=compile_start or 0)
    build_failed = find(events, BUILD_FAILED, after=compile_start or 0)
    if build_end is None:
        build_end = build_failed
    database_written = find(events, DATABASE_WRITTEN, after=analyze or 0)
    sarif_exported = find(events, SARIF_EXPORTED, after=database_written or (analyze or 0))
    upload_complete = find(events, UPLOAD_COMPLETE, after=sarif_exported or 0)

    # Boundary definitions per phase: (phase name, start index, end index).
    # A phase whose boundaries are missing is left out.
    last = len(events) - 1
    boundaries = []
    if run_created_at and job_started_at:
        boundaries.append(("queue", run_created_at, job_started_at))
    if job_started_at:
        boundaries.append(("runner-bootstrap", job_started_at, events[0].ts))
    # Checkout ends at the checkout step's own endgroup, so that other
    # steps before the build (the codeql-pre-resolve variant) do not
    # inflate it. Fall back to the next step group without a checkout step.
    checkout_group = find(events, CHECKOUT_GROUP)
    if checkout_group is not None:
        checkout_end = find(events, ENDGROUP, after=checkout_group)
    else:
        checkout_end = init if init is not None else build
    boundaries.append(("checkout", events[0].ts, events[checkout_end].ts if checkout_end is not None else None))
    if init is not None and build is not None:
        boundaries.append(("codeql-init", events[init].ts, events[build].ts))
    if build is not None:
        boundaries.append(("xcodebuild-startup", events[build].ts,
                           events[command_line].ts if command_line is not None else None))
    if resolve_start is not None:
        boundaries.append(("package-resolution", events[resolve_start].ts,
                           events[resolve_end].ts if resolve_end is not None else None))
    if resolve_end is not None:
        boundaries.append(("build-description", events[resolve_end].ts,
                           events[compile_start].ts if compile_start is not None else None))
    if compile_start is not None:
        boundaries.append(("compilation", events[compile_start].ts,
                           events[build_end].ts if build_end is not None else None))
    if analyze is not None:
        boundaries.append(("finalize-extraction", events[analyze].ts,
                           events[database_written].ts if database_written is not None else None))
    if database_written is not None:
        boundaries.append(("query-evaluation", events[database_written].ts,
                           events[sarif_exported].ts if sarif_exported is not None else None))
    if sarif_exported is not None:
        boundaries.append(("upload", events[sarif_exported].ts,
                           events[upload_complete].ts if upload_complete is not None else None))
    if upload_complete is not None:
        boundaries.append(("cleanup", events[upload_complete].ts, events[last].ts))

    phases = []
    for name, start, end in boundaries:
        seconds = None if end is None else (end - start).total_seconds()
        phases.append({
            "name": name,
            "start": start.isoformat().replace("+00:00", "Z"),
            "end": None if end is None else end.isoformat().replace("+00:00", "Z"),
            "seconds": seconds,
        })

    return {
        "job_start": events[0].ts.isoformat().replace("+00:00", "Z"),
        "job_end": events[last].ts.isoformat().replace("+00:00", "Z"),
        "job_seconds": (events[last].ts - events[0].ts).total_seconds(),
        "meta": extract_meta(events),
        "phases": phases,
        "compilation": compilation_breakdown(events, compile_start, build_end),
    }


def extract_meta(events):
    """Pull the runner image, OS, and Xcode version out of the log header."""
    meta = {"runner_image": None, "runner_image_version": None, "os": None, "xcode": None}
    in_runner_image = False
    in_os = False
    for event in events:
        msg = event.msg
        if msg == "##[group]Runner Image":
            in_runner_image = True
            continue
        if msg == "##[group]Operating System":
            in_os = True
            continue
        if msg == "##[endgroup]":
            in_runner_image = False
            in_os = False
            continue
        if in_runner_image:
            match = RUNNER_IMAGE_RE.match(msg)
            if match:
                meta["runner_image"] = match.group(1)
                continue
            match = RUNNER_IMAGE_VERSION_RE.match(msg)
            if match and meta["runner_image_version"] is None:
                meta["runner_image_version"] = match.group(1)
        elif in_os and meta["os"] is None and OS_RE.match(msg):
            meta["os"] = "macOS"
        if meta["xcode"] is None:
            match = XCODE_RE.search(msg)
            if match:
                meta["xcode"] = match.group(1)
    return meta


def compilation_breakdown(events, compile_start, build_end):
    """Approximate per-target/architecture compilation spans.

    A CompileSwiftSources line opens a block; CompileSwift and
    EmitSwiftModule lines extend the open block of their target and
    architecture; any other task line closes the open blocks. A block ends
    at its last compilation line, so the span covers the batch, not each
    file.
    """
    if compile_start is None:
        return []
    end = build_end if build_end is not None else len(events) - 1
    blocks = []
    open_block = None
    for index in range(compile_start, end + 1):
        msg = events[index].msg
        sources = COMPILE_SOURCES_RE.match(msg)
        if sources:
            open_block = {
                "target": sources.group(2),
                "arch": sources.group(1),
                "start": events[index].ts,
                "last": events[index].ts,
            }
            blocks.append(open_block)
            continue
        compiled = COMPILE_RE.match(msg)
        if compiled and open_block is not None:
            if (compiled.group(2), compiled.group(1)) == (open_block["target"], open_block["arch"]):
                open_block["last"] = events[index].ts
            continue
        if not BLOCK_OPEN_RE.match(msg):
            open_block = None
    return [{
        "target": block["target"],
        "arch": block["arch"],
        "start": block["start"].isoformat().replace("+00:00", "Z"),
        "end": block["last"].isoformat().replace("+00:00", "Z"),
        "seconds": (block["last"] - block["start"]).total_seconds(),
    } for block in blocks]


def format_seconds(seconds):
    return "n/a" if seconds is None else f"{seconds:.1f}s"


def format_table(result):
    lines = [
        f"job window: {result['job_start']} .. {result['job_end']} "
        f"({format_seconds(result['job_seconds'])})",
        f"runner: {result['meta']['runner_image']} "
        f"{result['meta']['runner_image_version'] or ''} "
        f"({result['meta']['os'] or 'OS unknown'}), "
        f"Xcode {result['meta']['xcode'] or 'unknown'}",
        "",
        f"{'phase':<22}{'seconds':>10}",
        f"{'-' * 22}{'-' * 10}",
    ]
    for phase in result["phases"]:
        lines.append(f"{phase['name']:<22}{format_seconds(phase['seconds']):>10}")
    if result["compilation"]:
        lines += ["", "compilation breakdown (approximate):",
                  f"{'target':<24}{'arch':<10}{'seconds':>10}"]
        for block in result["compilation"]:
            lines.append(f"{block['target']:<24}{block['arch']:<10}"
                         f"{format_seconds(block['seconds']):>10}")
    return "\n".join(lines)


def parse_iso(value):
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("log", help="log file written by `gh run view --job {id} --log`")
    parser.add_argument("--run-created-at", help="run creation timestamp (UTC, e.g. 2026-12-15T11:27:34Z)")
    parser.add_argument("--job-started-at", help="job start timestamp (UTC, e.g. 2026-12-15T11:27:37Z)")
    parser.add_argument("--json", action="store_true", help="print JSON instead of a table")
    args = parser.parse_args(argv)

    run_created_at = parse_iso(args.run_created_at) if args.run_created_at else None
    job_started_at = parse_iso(args.job_started_at) if args.job_started_at else None

    with open(args.log, encoding="utf-8") as log_file:
        events = parse_log(log_file.read())
    try:
        result = phase_table(events, run_created_at, job_started_at)
    except ValueError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    if args.json:
        print(json.dumps(result, indent=2))
    else:
        print(format_table(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
