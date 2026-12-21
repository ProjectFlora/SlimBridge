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
and no baseline. It posts nothing itself; the workflow step calls it and
appends its stdout to the job summary. Since #206, Codecov's comment is the
standard PR coverage report, so the table stays a fallback for fork PRs and
Codecov outages.

  diff_coverage.py --lcov js/coverage/lcov.info --base origin/main [--head HEAD]

`--base` and `--head` are git revisions; the changed lines are the new side
of `git diff --unified=0 BASE...HEAD`.
"""

import argparse
import json
import os
import posixpath
import re
import subprocess
import sys
from pathlib import Path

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
    in_hunk = False
    for line in diff.splitlines():
        if line.startswith("diff --git "):
            # A new file section: the next +++ line is a header again.
            in_hunk = False
            continue
        # Only a line before any hunk of the file is a header: an added
        # source line like `++ counter;` produces the patch line
        # `+++ counter;`, which must stay content, not replace the path.
        if line.startswith("+++ ") and not in_hunk:
            target = decode_git_path(line[4:].split("\t", 1)[0])
            # /dev/null means the file was added or deleted; b/... paths are
            # repo-relative. A deleted file has no new side, so it is skipped.
            path = None if target == "/dev/null" else target[2:]
            if path:
                result.setdefault(path, set())
        elif line.startswith("@@") and path is not None:
            in_hunk = True
            match = HUNK_RE.match(line)
            if match:
                start = int(match.group(1))
                count = int(match.group(2) or 1)
                result[path].update(range(start, start + count))
    return result


def lcov_coverage(lcov_path: str) -> dict[str, dict[int, int]]:
    """Per file: line number -> hit count, for every instrumented line.

    The SF: keys are normalized to the repo-relative form the diff uses (see
    `_normalize_lcov_path`), so the lookup in `main` is an exact match.
    """
    coverage: dict[str, dict[int, int]] = {}
    path = None
    with open(lcov_path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line.startswith("SF:"):
                path = _normalize_lcov_path(line[3:])
                coverage.setdefault(path, {})
            elif line.startswith("DA:") and path is not None:
                number, _, hits = line[3:].partition(",")
                coverage[path][int(number)] = int(hits)
            elif line == "end_of_record":
                path = None
    return coverage


CLASSIFIER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "code_lines.mjs")


def executable_lines_batch(contents: dict[str, str]) -> dict[str, set[int] | None]:
    """Executable line numbers per file, classified in one node run.

    Runs scripts/code_lines.mjs — the TypeScript tokenizer classifier built
    on js/'s @babel/parser devDependency — once for every file: a line is
    executable when a real token sits on it, so comment text, template text,
    and regex contents (the /* inside /[/*]/ is literal text, never a
    comment) cannot change the classification. A file the parser rejects
    gets None: the caller then scores every DA line of it instead of
    dropping it. The toolchain is a hard requirement: node must be on PATH
    and js/node_modules must hold @babel/parser (`cd js && npm ci`).
    """
    if not contents:
        return {}
    request = json.dumps(
        {"files": [{"path": path, "text": text} for path, text in contents.items()]}
    ).encode("utf-8")
    try:
        proc = subprocess.run(
            ["node", CLASSIFIER], input=request, capture_output=True, check=True
        )
    except FileNotFoundError as exc:
        raise SystemExit(
            "the changed-line classifier needs node on PATH; "
            "see the js coverage job in .github/workflows/ci-js.yml"
        ) from exc
    except subprocess.CalledProcessError as exc:
        raise SystemExit(
            "the changed-line classifier failed"
            + (f": {exc.stderr.decode('utf-8', 'replace').strip()}" if exc.stderr else "")
        ) from exc
    result = json.loads(proc.stdout.decode("utf-8"))
    return {
        path: None if lines is None else set(lines)
        for path, lines in result["files"].items()
    }


def _read_at_rev(path: str, rev: str) -> str | None:
    """The content of PATH at REV, or None when it cannot be read."""
    try:
        return subprocess.run(
            ["git", "show", f"{rev}:{path}"],
            check=True,
            capture_output=True,
        ).stdout.decode("utf-8", "replace")
    except (subprocess.CalledProcessError, OSError):
        return None


def executable_lines(path: str, rev: str) -> set[int] | None:
    """Line numbers of PATH at REV that can carry an instruction.

    This repository differs from NativeOIDC here: its LCOV comes from
    `cargo llvm-cov`, which records a line only where the compiled code has
    an instruction, while c8's V8 coverage marks every line of a loaded file
    — comments and blank lines included (verified on this repository:
    src/bridge.ts carries 1300 DA entries for 1300 lines, 469 of them
    comments or blanks, and 467 of those are marked covered). Scoring the DA
    entries as-is would count a comment-only change as covered code, so the
    run reads the source at REV and scores only the lines a real token sits
    on — the classification runs through scripts/code_lines.mjs, the
    TypeScript parser classifier (see `executable_lines_batch`). Returns
    None when the file cannot be read at REV or the parser rejects it, so
    scoring falls back to every DA line instead of dropping the file. REV
    must be the revision the LCOV was generated from.
    """
    content = _read_at_rev(path, rev)
    if content is None:
        return None
    return executable_lines_batch({path: content}).get(path)


def _normalize_lcov_path(key: str) -> str:
    """Normalize one LCOV SF: path to the repo-relative form the diff uses.

    c8 runs in js/ and keys its records relative to it (`src/protocol.ts`),
    or absolutely when it writes absolute paths; the diff reports
    repo-relative paths (`js/src/protocol.ts`) with Git's `/` separators.
    The script runs from the repository root, so a relative key is prefixed
    with js/ and an absolute key is made relative to the working directory,
    with native separators (Windows `\\`) converted to `/`. Matching is
    then exact: a same-suffix file outside js/ (docs/src/protocol.ts) must
    not score against the js record.
    """
    if os.path.isabs(key):
        relative = Path(os.path.relpath(key, os.getcwd())).as_posix()
        return posixpath.normpath(relative)
    return posixpath.normpath("js/" + key)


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

    # Read every file the run may score once and classify them in a single
    # node run: a file without a changed instrumented line never reaches the
    # table, so it is not read at all.
    contents = {}
    for path in sorted(changes):
        if changes[path] and path in coverage:
            content = _read_at_rev(path, args.head)
            if content is not None:
                contents[path] = content
    classified = executable_lines_batch(contents)

    rows = []
    uncovered_files = []
    total_changed = total_instrumented = total_covered = 0
    for path in sorted(changes):
        lines = changes[path]
        hits = coverage.get(path)
        if hits is None or not lines:
            uncovered_files.append(path)
            continue
        executable = classified.get(path)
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
