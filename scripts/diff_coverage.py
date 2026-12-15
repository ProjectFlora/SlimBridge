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


def _skip_string(text: str, start: int) -> int:
    """Index just past the string literal opening at START, quote included.

    A string cannot span lines, so an unterminated one consumes the rest of
    the line. A backslash escapes the next character, so `"\\"` does not end
    at its quote.
    """
    quote = text[start]
    i = start + 1
    n = len(text)
    while i < n:
        if text[i] == "\\":
            i += 2
            continue
        if text[i] == quote:
            return i + 1
        i += 1
    return n


def _skip_regex(text: str, start: int) -> int:
    """Index just past the regex literal starting at START, or -1.

    A `/` inside a character class does not end the literal, and a backslash
    escapes the next character. Flags after the closing `/` are consumed.
    Returns -1 when the line holds no closing `/`, so the caller reads the
    slash as division instead.
    """
    i = start + 1
    n = len(text)
    in_class = False
    while i < n:
        ch = text[i]
        if ch == "\\":
            i += 2
            continue
        if ch == "[":
            in_class = True
        elif ch == "]":
            in_class = False
        elif ch == "/" and not in_class:
            i += 1
            while i < n and text[i].isalpha():
                i += 1
            return i
        i += 1
    return -1


_REGEX_KEYWORDS = frozenset(
    {
        "return",
        "typeof",
        "instanceof",
        "in",
        "of",
        "new",
        "delete",
        "void",
        "throw",
        "case",
        "do",
        "else",
        "yield",
        "await",
    }
)

# Keywords whose parenthesized list is a control condition: a `/` after
# the closing paren opens a regex (`if (x) /re/.test(s);`), while after an
# ordinary call's paren it is division (`f(x) / 2`).
_CONTROL_KEYWORDS = frozenset({"if", "while", "for", "switch", "catch", "with"})


# Keywords whose block brace opens a statement block: a `/` after the
# closing brace can open a regex (`else {} /re/`), while after an
# expression brace it is division.
_BLOCK_KEYWORDS = frozenset({"else", "do", "try", "finally"})


def _regex_allowed(
    prev: str, prev_word: str, member: bool, cond_paren: bool, block_brace: bool
) -> bool:
    """Whether a `/` after the previous token opens a regex.

    The division/regex decision needs no full parser. A `/` follows an
    expression — and is division — after a value (identifier, number, `)`,
    `]`, or a closing quote, backtick, or slash), unless the value is
    a keyword that introduces a regex (`return /[/*]/;` keeps the `/*`
    inside its character class from reading as a block opener). A word
    after a dot is a member name, never a keyword: `obj.return / 2` is
    division even though the name is `return`. A `)` is a regex opener
    only when it closes a control condition (`if (x) /re/.test(s);`,
    tracked by the paren stack), and a `}` only when it closes a
    statement block (`if (x) {} /re/.test(s);`, tracked by the brace
    stack); after an ordinary call's paren or an expression brace they
    are division. After operators and punctuation it opens a regex.
    prev and prev_word carry across lines and through comments, so a line
    starting with `/ divisor` after a dividend — even with a comment
    between — reads as division instead of swallowing the real `/*` as a
    regex terminator.
    """
    if member:
        return False
    if prev == ")":
        return cond_paren
    if prev == "}":
        return block_brace
    if prev_word:
        return prev_word in _REGEX_KEYWORDS
    if not prev:
        return True
    return prev not in ")]'\"`/"


def _scan_line(text: str, state: tuple) -> tuple[bool, tuple]:
    """Scan one stripped line through JS/TS token syntax.

    Returns (holds code outside any comment or literal, the scanner state
    for the next line). The state is (stack, prev, prev_word, member,
    parens, cond_paren, braces, block_brace): stack is a list of open
    contexts, innermost last — ("block",) inside a /* ... */ comment,
    ("tpl",) inside template text, ("code", depth) code inside a ${}
    expression, with depth counting the expression's braces; prev and
    prev_word are the last significant character and word of the scan,
    carried across lines and through comments so a `/` later still knows
    what it follows; member says whether prev_word is a member name
    (`obj.if` — a keyword used as a property, never a control keyword
    there); parens records the open parentheses as "cond" (a control
    condition) or "expr", and cond_paren says whether the last `)` closed
    a control condition; braces records the open braces the same way —
    "block" for a statement block (after a control condition's `)`, after
    `else`/`do`/`try`/`finally`, or at statement position), "expr" for an
    expression brace — and block_brace says whether the last `}` closed a
    statement block. Comment syntax inside a string, template, or regex
    literal is literal text and does not change the state: in
    `const url = "https://example.org"; /* note` the // stays inside the
    string and the block really opens, while `const marker = "/*";` opens
    nothing. Code after a closing delimiter — `/* note */ const x = 1;` or
    a multiline comment ending before code — still counts as code, and a
    block that opens after code (`const value = 1; /* explanation`) keeps
    the line code while leaving the scanner inside the block.
    """
    stack, prev, prev_word, member, parens, cond_paren, braces, block_brace = state
    stack = list(stack)
    parens = list(parens)
    braces = list(braces)
    code = False
    i = 0
    n = len(text)
    while i < n:
        kind = stack[-1][0] if stack else "code"
        if kind == "block":
            end = text.find("*/", i)
            if end == -1:
                return code, (stack, prev, prev_word, member, parens, cond_paren, braces, block_brace)
            stack = stack[:-1]
            i = end + 2
            continue
        if kind == "tpl":
            # Template text: escapes, the closing backtick, and ${ which
            # opens a code expression; nothing here is a comment or code.
            while i < n:
                ch = text[i]
                if ch == "\\":
                    i += 2
                    continue
                if ch == "`":
                    stack = stack[:-1]
                    i += 1
                    prev = ch
                    prev_word = ""
                    member = False
                    break
                if text.startswith("${", i):
                    stack.append(("code", 0))
                    i += 2
                    prev = ""
                    prev_word = ""
                    member = False
                    break
                i += 1
            else:
                return code, (stack, prev, prev_word, member, parens, cond_paren, braces, block_brace)
            continue
        # Code context.
        ch = text[i]
        if ch in "\"'":
            i = _skip_string(text, i)
            code = True
            prev = ch
            prev_word = ""
            member = False
            continue
        if ch == "`":
            stack.append(("tpl",))
            i += 1
            code = True
            prev = ch
            prev_word = ""
            member = False
            continue
        if text.startswith("//", i):
            return code, (stack, prev, prev_word, member, parens, cond_paren, braces, block_brace)
        if text.startswith("/*", i):
            stack.append(("block",))
            i += 2
            continue
        if ch.isalnum() or ch in "_$":
            j = i
            while j < n and (text[j].isalnum() or text[j] in "_$"):
                j += 1
            word = text[i:j]
            code = True
            # A word right after a dot (also the dot of `?.`) is a member
            # name: `obj.if` is a property call, never a control keyword.
            member = prev == "."
            prev = word[-1]
            prev_word = word
            i = j
            continue
        if ch == "/" and _regex_allowed(
            prev, prev_word, member, cond_paren, block_brace
        ):
            end = _skip_regex(text, i)
            if end != -1:
                i = end
                code = True
                prev = ch
                prev_word = ""
                member = False
                continue
            # No closing slash on this line: read the slash as division.
        if ch == "(":
            parens.append(
                "cond" if prev_word in _CONTROL_KEYWORDS and not member else "expr"
            )
        elif ch == ")":
            cond_paren = (parens.pop() if parens else "expr") == "cond"
        elif ch == "{":
            # A statement block opens after a control condition's `)`, after
            # else/do/try/finally, or at statement position (nothing
            # significant yet, or after `;` / another closing brace);
            # everywhere else the brace belongs to an expression (object
            # literal, argument, destructuring pattern).
            braces.append(
                "block"
                if (prev == ")" and cond_paren)
                or prev_word in _BLOCK_KEYWORDS
                or prev in "{;}"
                or not prev
                else "expr"
            )
        elif ch == "}":
            # A `}` that closes a ${} interpolation frame (the code frame
            # sits at depth zero) belongs to the template, not to the
            # brace stack: it must not pop the brace of the block enclosing
            # the template, or the block's real closing brace reads as an
            # expression close.
            closes_interp = bool(stack) and stack[-1][0] == "code" and stack[-1][1] == 0
            if not closes_interp:
                block_brace = (braces.pop() if braces else "expr") == "block"
        if not ch.isspace():
            code = True
            prev = ch
            prev_word = ""
            member = False
        top = stack[-1] if stack else None
        if ch == "}" and top is not None and top[0] == "code":
            if top[1] == 0:
                stack = stack[:-1]  # closes the ${} expression
            else:
                stack[-1] = ("code", top[1] - 1)
        elif ch == "{" and top is not None and top[0] == "code":
            stack[-1] = ("code", top[1] + 1)
        i += 1
    return code, (stack, prev, prev_word, member, parens, cond_paren, braces, block_brace)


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
    state: tuple = ([], "", "", False, [], False, [], False)
    for number, line in enumerate(content.splitlines(), 1):
        text = line.strip()
        if not text:
            continue
        code, state = _scan_line(text, state)
        if code:
            lines.add(number)
    return lines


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

    rows = []
    uncovered_files = []
    total_changed = total_instrumented = total_covered = 0
    for path in sorted(changes):
        lines = changes[path]
        hits = coverage.get(path)
        if hits is None or not lines:
            uncovered_files.append(path)
            continue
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