#!/usr/bin/env python3
"""Changed-line coverage from an LCOV report and a git diff (#151).

Reads the LCOV report the js coverage job produces (`npm run test:coverage`
writes `js/coverage/lcov.info` with c8) and the lines a pull request adds or
changes (`git diff` against the merge base), and prints a Markdown table: for
every changed file that the JS test run instruments, how many of its changed
lines are executable and how many of those are covered. Files the test run
does not instrument (docs, workflows, the native adapters) are listed
separately, not scored. Because c8 marks every line of a loaded file, the
run also reads each changed source file and scores only the lines that can
carry an instruction — see `executable_lines`.

This is the SlimBridge port of the changed-line summary decided in
ProjectFlora/NativeOIDC#414: the script alternative, with no external service
and no baseline. It posts nothing itself; the workflow step calls it and posts
its stdout, and appends it to the job summary.

  diff_coverage.py --lcov js/coverage/lcov.info --base origin/main [--head HEAD]

`--base` and `--head` are git revisions; the changed lines are the new side
of `git diff --unified=0 BASE...HEAD`.
"""

import argparse
import re
import subprocess
import sys

HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")


def decode_git_path(target: str) -> str:
    """Undo Git's C-style quoting of a diff header path.

    With core.quotePath on (the default), Git wraps a path holding
    non-ASCII characters in double quotes and escapes its bytes, e.g.
    "b/js/src/caf\\303\\251.ts" for js/src/café.ts. Decoding the escapes
    back to bytes and re-decoding UTF-8 makes the key match the raw path
    in the LCOV record. An unquoted path is returned unchanged.
    """
    if len(target) < 2 or not target.startswith('"') or not target.endswith('"'):
        return target
    simple = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\"}
    raw = bytearray()
    body = target[1:-1]
    i = 0
    n = len(body)
    while i < n:
        char = body[i]
        if char != "\\" or i + 1 >= n:
            raw.extend(char.encode("utf-8"))
            i += 1
            continue
        escape = body[i + 1]
        if escape in simple:
            raw.extend(simple[escape].encode("utf-8"))
            i += 2
            continue
        if escape in "01234567":
            octal = body[i + 1 : i + 4]
            if len(octal) == 3 and all(c in "01234567" for c in octal):
                raw.append(int(octal, 8))
                i += 4
                continue
        # An escape this decoder does not know: keep the text as it stands
        # rather than guess; the path then fails to match and is listed as
        # not scored instead of scoring the wrong file.
        raw.extend(char.encode("utf-8"))
        i += 1
    return raw.decode("utf-8", "replace")


def changed_lines(base: str, head: str) -> dict[str, set[int]]:
    """New-side line numbers added or changed by BASE...HEAD, per path."""
    diff = subprocess.run(
        ["git", "diff", "--unified=0", f"{base}...{head}"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    result: dict[str, set[int]] = {}
    path = None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            target = decode_git_path(line[4:].split("\t", 1)[0])
            # /dev/null means the file was added or deleted; b/... paths are
            # repo-relative. A deleted file has no new side, so it is skipped.
            path = None if target == "/dev/null" else target[2:]
            if path:
                result.setdefault(path, set())
        elif line.startswith("@@") and path is not None:
            match = HUNK_RE.match(line)
            if match:
                start = int(match.group(1))
                count = int(match.group(2) or 1)
                result[path].update(range(start, start + count))
    return result


def lcov_coverage(lcov_path: str) -> dict[str, dict[int, int]]:
    """Per file: line number -> hit count, for every instrumented line."""
    coverage: dict[str, dict[int, int]] = {}
    path = None
    with open(lcov_path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line.startswith("SF:"):
                path = line[3:]
                coverage.setdefault(path, {})
            elif line.startswith("DA:") and path is not None:
                number, _, hits = line[3:].partition(",")
                coverage[path][int(number)] = int(hits)
            elif line == "end_of_record":
                path = None
    return coverage


def _scan_line(text: str, in_block: bool) -> tuple[bool, bool]:
    """Scan one stripped line through comment syntax.

    Returns (holds code outside any comment, ends inside a block comment).
    `//` runs to the end of the line and `/* ... */` blocks are tracked
    across lines, so code after a closing delimiter — `/* note */ const x = 1;`
    or a multiline comment ending before code — still counts as code, and a
    block that opens after code (`const value = 1; /* explanation`) keeps the
    line code while leaving the scanner inside the block, so its continuation
    lines are not scored as code. Comment syntax inside a string or template
    literal is not distinguished from real comment syntax; such a misread can
    only drop lines from the denominator (undercount), and a line holding code
    before the misread token still counts as code.
    """
    i = 0
    n = len(text)
    code = False
    while i < n:
        if in_block:
            end = text.find("*/", i)
            if end == -1:
                return code, True
            i = end + 2
            in_block = False
            continue
        opener = text.find("/*", i)
        line_comment = text.find("//", i)
        if line_comment != -1 and (opener == -1 or line_comment < opener):
            # A `//` before any `/*`: the text before it can still be code,
            # and the rest of the line is a line comment, so stop here.
            return code or bool(text[i:line_comment].strip()), False
        if opener == -1:
            # No comment syntax left: the rest of the line is code.
            return True, False
        if text[i:opener].strip():
            # Code before the block opener: the line is code, but the block
            # may still open and run past the end of this line, so keep
            # scanning instead of returning here.
            code = True
        i = opener + 2
        in_block = True
    return code, in_block


def executable_lines(path: str, rev: str) -> set[int] | None:
    """Line numbers of PATH at REV that are neither blank nor comment-only.

    This repository differs from NativeOIDC here: its LCOV comes from
    `cargo llvm-cov`, which records a line only where the compiled code has
    an instruction, while c8's V8 coverage marks every line of a loaded file
    — comments and blank lines included (verified on this repository:
    src/bridge.ts carries 1300 DA entries for 1300 lines, 469 of them
    comments or blanks, and 467 of those are marked covered). Scoring the DA
    entries as-is would count a comment-only change as covered code, so the
    run reads the source at REV and scores only lines that can carry an
    instruction — see `_scan_line` for what counts as code on a line. Returns
    None when the file cannot be read at REV, so scoring falls back to every
    DA line instead of dropping the file. REV must be the revision the LCOV
    was generated from.
    """
    try:
        content = subprocess.run(
            ["git", "show", f"{rev}:{path}"],
            check=True,
            capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (subprocess.CalledProcessError, OSError):
        return None
    lines = set()
    in_block = False
    for number, line in enumerate(content.splitlines(), 1):
        text = line.strip()
        if not text:
            continue
        code, in_block = _scan_line(text, in_block)
        if code:
            lines.add(number)
    return lines


def resolve(path: str, coverage: dict[str, dict[int, int]]) -> str | None:
    """Match a diff path against the LCOV's file keys, whatever form they use.

    The c8 report keys files relative to js/ (`src/protocol.ts`) while the
    diff reports repo-relative paths (`js/src/protocol.ts`); the suffix match
    bridges the two.
    """
    if path in coverage:
        return path
    for key in coverage:
        if key.endswith(path) or path.endswith(key):
            return key
    return None


def percent(covered: int, instrumented: int) -> str:
    return f"{100.0 * covered / instrumented:.1f}%" if instrumented else "n/a"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--lcov", required=True, help="path to lcov.info")
    parser.add_argument("--base", required=True, help="base revision, e.g. origin/main")
    parser.add_argument("--head", default="HEAD", help="head revision (default HEAD)")
    args = parser.parse_args()

    changes = changed_lines(args.base, args.head)
    coverage = lcov_coverage(args.lcov)

    rows = []
    uncovered_files = []
    total_changed = total_instrumented = total_covered = 0
    for path in sorted(changes):
        lines = changes[path]
        key = resolve(path, coverage)
        if key is None or not lines:
            uncovered_files.append(path)
            continue
        hits = coverage[key]
        executable = executable_lines(path, args.head)
        instrumented = sorted(
            number
            for number in lines
            if number in hits and (executable is None or number in executable)
        )
        covered = sum(1 for number in instrumented if hits[number] > 0)
        if not instrumented:
            uncovered_files.append(path)
            continue
        total_changed += len(lines)
        total_instrumented += len(instrumented)
        total_covered += covered
        rows.append(
            f"| `{path}` | {len(lines)} | {len(instrumented)} | {covered} "
            f"| {percent(covered, len(instrumented))} |"
        )

    print("### Changed-line coverage (LCOV x git diff)")
    print()
    print(f"Base `{args.base}` to `{args.head}`, from `{args.lcov}`.")
    print()
    if rows:
        print("| File | Changed lines | Instrumented | Covered | Diff coverage |")
        print("| --- | --- | --- | --- | --- |")
        print(*rows, sep="\n")
        print(
            f"| **TOTAL** | {total_changed} | {total_instrumented} | {total_covered} "
            f"| {percent(total_covered, total_instrumented)} |"
        )
    else:
        print("No changed file in this diff has instrumented lines.")
    if uncovered_files:
        print()
        print(
            "Changed files without coverage data (not scored): "
            + ", ".join(f"`{path}`" for path in uncovered_files)
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())