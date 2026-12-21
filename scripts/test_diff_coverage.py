"""Tests for scripts/diff_coverage.py.

The diff parsing runs against real throwaway git repositories, so the hunks
are real `git diff --unified=0` output; the LCOV parsing uses fixture files
in the shape c8 writes for the js test suite (paths relative to js/). The
end-to-end test drives main() and checks the Markdown table a reviewer sees.

The tests that reach line classification need the TypeScript toolchain the
classifier runs on — node on PATH and @babel/parser in js/node_modules
(`cd js && npm ci`); without it they are skipped with a notice.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

import diff_coverage


def _classifier_available():
    """Whether the node + @babel/parser toolchain the classifier needs exists."""
    if not shutil.which("node"):
        return False
    js_dir = os.path.join(os.path.dirname(SCRIPTS_DIR), "js")
    probe = subprocess.run(
        ["node", "-e", "require.resolve('@babel/parser')"],
        cwd=js_dir,
        capture_output=True,
    )
    return probe.returncode == 0


TOOLCHAIN_REQUIRED = unittest.skipUnless(
    _classifier_available(),
    "needs node and js/node_modules with @babel/parser: run cd js && npm ci",
)


class RepoTestCase(unittest.TestCase):
    """A throwaway git repository with a base commit to diff against."""

    def setUp(self):
        self.repo = tempfile.mkdtemp(prefix="diff-coverage-test-")
        self.addCleanup(shutil.rmtree, self.repo, True)
        self.cwd = os.getcwd()
        os.chdir(self.repo)
        self.addCleanup(os.chdir, self.cwd)
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args):
        return subprocess.run(["git", *args], check=True, capture_output=True, text=True)

    def write(self, path, text):
        full = os.path.join(self.repo, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as handle:
            handle.write(text)

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def head_sha(self):
        return self.git("rev-parse", "HEAD").stdout.strip()


class ChangedLinesTest(RepoTestCase):
    def test_added_modified_and_deleted_files(self):
        self.write("js/src/a.ts", "one\ntwo\nthree\n")
        self.write("js/src/c.ts", "gone\n")
        self.commit("base")
        base = self.head_sha()

        self.write("js/src/a.ts", "ONE modified\ntwo\nthree\nfour\nfive\n")
        self.write("js/src/d.ts", "new file line\n")
        os.remove(os.path.join(self.repo, "js/src/c.ts"))
        self.commit("change")

        changes = diff_coverage.changed_lines(base, "HEAD")
        # Line 1 modified, lines 4-5 added; the deleted file has no new side.
        self.assertEqual(changes["js/src/a.ts"], {1, 4, 5})
        self.assertEqual(changes["js/src/d.ts"], {1})
        self.assertNotIn("js/src/c.ts", changes)

    def test_empty_diff_has_no_files(self):
        self.write("js/src/a.ts", "one\n")
        self.commit("base")
        base = self.head_sha()
        self.assertEqual(diff_coverage.changed_lines(base, "HEAD"), {})

    def test_non_ascii_paths_are_decoded_from_git_quoting(self):
        # Git C-quotes a path with non-ASCII characters in the diff header
        # ("b/js/src/caf\\303\\251.ts"); the key must decode to the raw path.
        self.write("js/src/café.ts", "one\n")
        self.commit("base")
        base = self.head_sha()
        self.write("js/src/café.ts", "one\nchanged\n")
        self.commit("change")
        changes = diff_coverage.changed_lines(base, "HEAD")
        self.assertEqual(changes, {"js/src/café.ts": {2}})


class LcovCoverageTest(unittest.TestCase):
    def test_parses_records_and_ignores_other_lines(self):
        with tempfile.NamedTemporaryFile("w", suffix=".info", delete=False) as handle:
            handle.write(
                "TN:\n"
                "SF:src/protocol.ts\n"
                "FN:23,isValidId\n"
                "DA:23,1\n"
                "DA:24,0\n"
                "LF:2\n"
                "LH:1\n"
                "end_of_record\n"
                "SF:src/json.ts\n"
                "DA:3,7\n"
                "end_of_record\n"
            )
            path = handle.name
        self.addCleanup(os.remove, path)
        # The c8-relative keys are normalized to the repo-relative form.
        coverage = diff_coverage.lcov_coverage(path)
        self.assertEqual(
            coverage,
            {"js/src/protocol.ts": {23: 1, 24: 0}, "js/src/json.ts": {3: 7}},
        )

    def test_absolute_sf_paths_become_working_directory_relative(self):
        absolute = os.path.join(os.getcwd(), "js", "src", "abs.ts")
        with tempfile.NamedTemporaryFile("w", suffix=".info", delete=False) as handle:
            handle.write(f"SF:{absolute}\nDA:1,1\nend_of_record\n")
            path = handle.name
        self.addCleanup(os.remove, path)
        coverage = diff_coverage.lcov_coverage(path)
        self.assertEqual(coverage, {"js/src/abs.ts": {1: 1}})


@TOOLCHAIN_REQUIRED
class ExecutableLinesTest(RepoTestCase):
    def test_classifies_comment_blank_and_code_lines(self):
        self.write(
            "f.ts",
            "/**\n"  # 1: block comment opens
            " * doc\n"  # 2
            " */\n"  # 3: block comment closes
            "\n"  # 4: blank
            "// line\n"  # 5: line comment
            "export const a = 1;\n"  # 6: code
            "/* one-line */\n"  # 7: one-line block comment
            "  // indented\n"  # 8: indented line comment
            "export const b = 2; // trailing\n"  # 9: code with a trailing comment
            "/* note */ export const c = 3;\n"  # 10: code after a closing delimiter
            "/* starts here\n"  # 11: multiline block comment opens
            " * continues */ export const d = 4;\n"  # 12: it ends before code
            "/* a */ /* b */\n"  # 13: adjacent blocks, no code
            "/* a */ // note\n"  # 14: block comment then a line comment, no code
            "const value = 1; /* explanation\n"  # 15: code, then a block opens
            " * continuation\n"  # 16: inside that block, no code
            " */ more;\n"  # 17: the block ends before more code
            "const url = \"https://example.org\"; /* explanation\n"  # 18: // inside the string is text; the block really opens
            " * continuation\n"  # 19: inside that block, no code
            " */\n"  # 20: the block ends, no code follows
            "const marker = \"/*\";\n"  # 21: /* inside the string opens nothing
            "export const after = 2;\n"  # 22: code after the marker line stays code
            "const t = `a // b ${ value } c`;\n"  # 23: template text and expression
            "const re = /\\/\\*/;\n"  # 24: /* inside a regex opens nothing
            "export function pick(): RegExp {\n"  # 25: code
            "  return /[/*]/;\n"  # 26: regex after a keyword: the class's /* opens nothing
            "}\n"  # 27: still code, no block hid it
            "export const half = value\n"  # 28: dividend; the next line starts with /
            "  / 2 /* explanation\n"  # 29: division (prev line ended a value), then a real block opens
            " * continuation\n"  # 30: inside that block, no code
            " */\n"  # 31: the block ends, no code follows
            "export const after2 = 1;\n"  # 32: code after the block is scored
            "if (true) /[/*]/.test(\"/\");\n"  # 33: regex after a control condition's paren
            "const ratio = 10 /* divisor follows */\n"  # 34: a comment ends the line; the token carries through it
            "  / 2 /* explanation\n"  # 35: still division (10 preceded the comment), then a real block opens
            " * continuation\n"  # 36: inside that block, no code
            " */\n"  # 37: the block ends
            "export const obj = { if(): number { return 10; } };\n"  # 38: a method named like a control keyword
            "export const half2 = obj.if() / 2 /* explanation\n"  # 39: the member call's parens are not a condition; division, then a real block opens
            " * continuation\n"  # 40: inside that block, no code
            " */\n"  # 41: the block ends
            "export const tail2 = 2;\n",  # 42: code after the block is scored
        )
        self.commit("base")
        rev = self.head_sha()
        self.assertEqual(
            diff_coverage.executable_lines("f.ts", rev),
            {
                6, 9, 10, 12, 15, 17, 18, 21, 22, 23, 24, 25, 26, 27,
                28, 29, 32, 33, 34, 35, 38, 39, 42,
            },
        )

    def test_missing_file_returns_none(self):
        self.write("f.ts", "x\n")
        self.commit("base")
        rev = self.head_sha()
        self.assertIsNone(diff_coverage.executable_lines("missing.ts", rev))


class NormalizeLcovPathTest(unittest.TestCase):
    def test_relative_key_gets_the_js_prefix(self):
        # c8 keys files relative to js/; the diff reports repo-relative paths.
        self.assertEqual(
            diff_coverage._normalize_lcov_path("src/protocol.ts"),
            "js/src/protocol.ts",
        )

    def test_shim_prefix_gets_the_js_prefix(self):
        # The shim tests' remapped coverage keys the shim relative to js/
        # (SF:shim/entry.ts, #203); it must resolve like the src/ records.
        self.assertEqual(
            diff_coverage._normalize_lcov_path("shim/entry.ts"),
            "js/shim/entry.ts",
        )

    def test_absolute_key_becomes_working_directory_relative(self):
        absolute = os.path.join(os.getcwd(), "js", "src", "protocol.ts")
        self.assertEqual(
            diff_coverage._normalize_lcov_path(absolute),
            "js/src/protocol.ts",
        )


class PercentTest(unittest.TestCase):
    def test_percent_and_na(self):
        self.assertEqual(diff_coverage.percent(3, 4), "75.0%")
        self.assertEqual(diff_coverage.percent(0, 0), "n/a")


@TOOLCHAIN_REQUIRED
class MainTest(RepoTestCase):
    def run_main(self, lcov_path, base):
        argv = ["diff_coverage.py", "--lcov", lcov_path, "--base", base, "--head", "HEAD"]
        old_argv = sys.argv
        out = io.StringIO()
        try:
            sys.argv = argv
            with contextlib.redirect_stdout(out):
                code = diff_coverage.main()
        finally:
            sys.argv = old_argv
        self.assertEqual(code, 0)
        return out.getvalue()

    def test_scores_changed_js_lines_and_lists_unscored_files(self):
        self.write("js/src/a.ts", "one\ntwo\nthree\n")
        self.write("README.md", "# Title\n")
        self.commit("base")
        base = self.head_sha()

        # Modify line 1 and add lines 4-5 (the prefix stays, so the diff is
        # one changed line plus one appended hunk); c8 keys the file under
        # js/ and the fixture marks line 1 and line 4 covered, line 5 not.
        self.write("js/src/a.ts", "ONE\ntwo\nthree\nfour\nfive\n")
        self.write("README.md", "# Title changed\nsecond line\n")
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write(
                "SF:src/a.ts\n"
                "DA:1,1\nDA:2,1\nDA:3,1\nDA:4,1\nDA:5,0\n"
                "end_of_record\n"
            )

        out = self.run_main(lcov, base)
        # Changed lines 1, 4, 5: all instrumented, two covered.
        self.assertIn("| `js/src/a.ts` | 3 | 3 | 2 | 66.7% |", out)
        self.assertIn("| **TOTAL** | 3 | 3 | 2 | 66.7% |", out)
        # README.md changed but has no coverage data.
        self.assertIn("Changed files without coverage data (not scored): `README.md`", out)

    def test_comment_lines_are_not_scored(self):
        # c8 marks every line of a loaded file, comments included, so the
        # run must score only the executable changed lines.
        self.write("js/src/c.ts", "// header\nexport const a = 1;\nexport const b = 2;\n")
        self.commit("base")
        base = self.head_sha()

        self.write(
            "js/src/c.ts",
            "// header updated\nexport const a = 1;\nexport const b = 2;\n"
            "export const c = 3;\n// trailing note\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line has a DA entry; line 4 covered, line 5 not.
            handle.write("SF:src/c.ts\nDA:1,5\nDA:2,5\nDA:3,5\nDA:4,1\nDA:5,0\nend_of_record\n")

        out = self.run_main(lcov, base)
        # Changed lines 1, 4, 5; only line 4 is executable, and it is covered.
        # Without the comment filter this would score 3 lines and 66.7%.
        self.assertIn("| `js/src/c.ts` | 3 | 1 | 1 | 100.0% |", out)
        self.assertIn("| **TOTAL** | 3 | 1 | 1 | 100.0% |", out)

    def test_comment_only_change_is_not_scored(self):
        self.write("js/src/d.ts", "// note\nexport const x = 1;\n")
        self.commit("base")
        base = self.head_sha()
        self.write("js/src/d.ts", "// note updated\nexport const x = 1;\n")
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write("SF:src/d.ts\nDA:1,5\nDA:2,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/d.ts`", out)

    def test_non_ascii_file_is_scored_against_the_raw_lcov_path(self):
        # The diff header is C-quoted by Git; the LCOV SF: path is raw UTF-8.
        # The run must match the decoded diff path to it and score the file.
        self.write("js/src/café.ts", "one\ntwo\nthree\n")
        self.commit("base")
        base = self.head_sha()
        self.write("js/src/café.ts", "ONE\ntwo\nthree\nfour\n")
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write("SF:src/café.ts\nDA:1,1\nDA:2,1\nDA:3,1\nDA:4,0\nend_of_record\n")

        out = self.run_main(lcov, base)
        # Changed lines 1 and 4, both instrumented; line 1 covered, line 4 not.
        self.assertIn("| `js/src/café.ts` | 2 | 2 | 1 | 50.0% |", out)

    def test_edit_confined_to_a_multiline_comment_is_not_scored(self):
        # A block that opens after code keeps the scanner inside the block,
        # so an edit confined to its continuation contributes no scored line.
        self.write(
            "js/src/e.ts",
            "export const value = 1; /* explanation\n"
            " * the value does nothing\n"
            " */\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/e.ts",
            "export const value = 1; /* explanation\n"
            " * the value does something now\n"
            " */\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/e.ts\nDA:1,5\nDA:2,5\nDA:3,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/e.ts`", out)

    def test_string_containing_a_block_opener_does_not_hide_uncovered_code(self):
        # `const marker = "/*";` must not open a phantom block: the uncovered
        # code after it stays in the denominator instead of vanishing, which
        # the old prefix-blind scan let inflate the reported percentage.
        self.write(
            "js/src/f.ts",
            "const marker = \"/*\";\n"
            "export const a = 1;\n"
            "export const b = 2;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/f.ts",
            "const marker = \"/*\";\n"
            "export const a = 1;\n"
            "export const b = 3;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered except the changed line 3.
            handle.write("SF:src/f.ts\nDA:1,5\nDA:2,5\nDA:3,0\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("| `js/src/f.ts` | 1 | 1 | 0 | 0.0% |", out)
        self.assertIn("| **TOTAL** | 1 | 1 | 0 | 0.0% |", out)

    def test_edit_inside_a_block_opened_after_a_string_line_is_not_scored(self):
        # The // inside the string on line 1 is literal text, so the block
        # really opens there; an edit confined to its continuation contributes
        # no scored line.
        self.write(
            "js/src/g.ts",
            "const url = \"https://example.org\"; /* explanation\n"
            " * the url does nothing\n"
            " */\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/g.ts",
            "const url = \"https://example.org\"; /* explanation\n"
            " * the url does something now\n"
            " */\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/g.ts\nDA:1,5\nDA:2,5\nDA:3,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/g.ts`", out)

    def test_same_suffix_outside_js_does_not_match_the_lcov_record(self):
        # The LCOV record is js/src/a.ts (SF:src/a.ts). A change to
        # docs/src/a.ts must be listed as not scored, not scored against the
        # js record's hits the way the old suffix match did.
        self.write("js/src/a.ts", "one\ntwo\nthree\n")
        self.write("docs/src/a.ts", "one\ntwo\nthree\n")
        self.commit("base")
        base = self.head_sha()
        self.write("docs/src/a.ts", "ONE\ntwo\nthree\n")
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write("SF:src/a.ts\nDA:1,1\nDA:2,1\nDA:3,0\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("Changed files without coverage data (not scored): `docs/src/a.ts`", out)
        self.assertNotIn("| `docs/src/a.ts` |", out)

    def test_regex_after_a_return_keyword_keeps_later_lines_scored(self):
        # `return /[/*]/;` is a regex whose character class holds /*; a
        # scanner that reads the slash as division sees a phantom block and
        # hides every later line, dropping them from the denominator.
        self.write(
            "js/src/h.ts",
            "export function pick(kind: string): RegExp {\n"
            "  if (kind === \"special\") {\n"
            "    return /[/*]/;\n"
            "  }\n"
            "  return /plain/;\n"
            "}\n"
            "export const after = pick(\"x\");\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/h.ts",
            "export function pick(kind: string): RegExp {\n"
            "  if (kind === \"special\") {\n"
            "    return /[/*]/;\n"
            "  }\n"
            "  return /plain/;\n"
            "}\n"
            "export const after = pick(\"y\");\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write(
                "SF:src/h.ts\n"
                "DA:1,1\nDA:2,1\nDA:3,1\nDA:4,1\nDA:5,1\nDA:6,1\nDA:7,0\n"
                "end_of_record\n"
            )

        out = self.run_main(lcov, base)
        self.assertIn("| `js/src/h.ts` | 1 | 1 | 0 | 0.0% |", out)
        self.assertIn("| **TOTAL** | 1 | 1 | 0 | 0.0% |", out)

    def test_block_comment_after_a_division_continuation_is_not_scored(self):
        # The line starts with `/ 2` because the dividend is on the line
        # before; the leading slash is division (the carried state knows),
        # so the real /* block opens and its continuation stays unscored.
        self.write(
            "js/src/i.ts",
            "export const half = value\n"
            "  / 2 /* explanation\n"
            " * the halving is cached\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/i.ts",
            "export const half = value\n"
            "  / 2 /* explanation\n"
            " * the halving is cached now\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/i.ts\nDA:1,1\nDA:2,5\nDA:3,5\nDA:4,5\nDA:5,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/i.ts`", out)

    def test_regex_after_an_if_condition_keeps_later_lines_scored(self):
        # `if (cond) /re/` is a regex, not division after a call's paren;
        # reading it as division opens a phantom block on the class's /*
        # and hides every later line from the denominator.
        self.write(
            "js/src/j.ts",
            "export function check(input: string): boolean {\n"
            "  if (input.length > 0) /[/*]/.test(input);\n"
            "  return input.length > 1;\n"
            "}\n"
            "export const after = check(\"x\");\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/j.ts",
            "export function check(input: string): boolean {\n"
            "  if (input.length > 0) /[/*]/.test(input);\n"
            "  return input.length > 1;\n"
            "}\n"
            "export const after = check(\"y\");\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write(
                "SF:src/j.ts\n"
                "DA:1,1\nDA:2,1\nDA:3,1\nDA:4,1\nDA:5,0\n"
                "end_of_record\n"
            )

        out = self.run_main(lcov, base)
        self.assertIn("| `js/src/j.ts` | 1 | 1 | 0 | 0.0% |", out)
        self.assertIn("| **TOTAL** | 1 | 1 | 0 | 0.0% |", out)

    def test_dividend_through_a_comment_keeps_its_division_unscored(self):
        # The dividend ends the line before a comment, so the block close
        # must carry the token through: the next line's leading slash is
        # division, the real /* block opens, and its continuation stays
        # unscored instead of counting as covered code.
        self.write(
            "js/src/k.ts",
            "export const half = 10 /* divisor follows */\n"
            "  / 2 /* explanation\n"
            " * the halving is cached\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/k.ts",
            "export const half = 10 /* divisor follows */\n"
            "  / 2 /* explanation\n"
            " * the halving is cached now\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/k.ts\nDA:1,1\nDA:2,5\nDA:3,5\nDA:4,5\nDA:5,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/k.ts`", out)

    def test_division_after_a_member_named_like_a_control_keyword_stays_unscored(self):
        # `obj.if()` is a call on a member named `if`, not a control
        # condition: its parens stay expressions, so the `/ 2` is division,
        # the real /* block opens, and a change confined to the comment body
        # contributes no scored line.
        self.write(
            "js/src/l.ts",
            "export const obj = { if(): number { return 10; } };\n"
            "export const half = obj.if() / 2 /* explanation\n"
            " * the halving is cached\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/l.ts",
            "export const obj = { if(): number { return 10; } };\n"
            "export const half = obj.if() / 2 /* explanation\n"
            " * the halving is cached now\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/l.ts\nDA:1,1\nDA:2,5\nDA:3,5\nDA:4,5\nDA:5,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/l.ts`", out)

    def test_division_after_a_property_named_like_a_keyword_stays_unscored(self):
        # `obj.return` is a property, not the keyword: its `/` is division,
        # the real block opens, and a change confined to the comment body
        # contributes no scored line.
        self.write(
            "js/src/m.ts",
            "export const obj = { return: 10 };\n"
            "export const half = obj.return / 2 /* note\n"
            " * the halving is cached\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/m.ts",
            "export const obj = { return: 10 };\n"
            "export const half = obj.return / 2 /* note\n"
            " * the halving is cached now\n"
            " */\n"
            "export const after = 1;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered, including the comment lines.
            handle.write("SF:src/m.ts\nDA:1,1\nDA:2,5\nDA:3,5\nDA:4,5\nDA:5,5\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`js/src/m.ts`", out)

    def test_added_increment_lines_do_not_replace_the_file(self):
        # The added statement `++ counter;` produces the patch line
        # `+++ counter;`; read as a file header it moves the second hunk to
        # a bogus path and the uncovered change leaves the total — 100%
        # instead of 50% on this two-hunk change.
        self.write(
            "js/src/n.ts",
            "let counter = 0;\n"
            "export const first = counter;\n"
            "export const second = counter;\n"
            "export const third = counter;\n"
            "export const fourth = counter;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/n.ts",
            "let counter = 0;\n"
            "++ counter;\n"
            "export const second = counter;\n"
            "export const third = counter;\n"
            "export const fourth = counter;\n"
            "export const fifth = counter;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: line 2 covered, the added line 6 not.
            handle.write(
                "SF:src/n.ts\n"
                "DA:1,1\nDA:2,1\nDA:3,1\nDA:4,1\nDA:5,1\nDA:6,0\n"
                "end_of_record\n"
            )

        out = self.run_main(lcov, base)
        # Changed lines 2 and 6: both executable, one covered.
        self.assertIn("| `js/src/n.ts` | 2 | 2 | 1 | 50.0% |", out)
        self.assertIn("| **TOTAL** | 2 | 2 | 1 | 50.0% |", out)

    def test_regex_after_a_statement_block_keeps_uncovered_lines_scored(self):
        # `if (true) {} /[/*]/.test("x");` — a regex statement after a
        # control block: the block's closing brace is statement position,
        # so the regex opens and its class's /* hides nothing; the uncovered
        # line after it stays in the denominator. The interpolated-template
        # line covers the same shape when the block also holds a ${}
        # expression: the interpolation's closing } belongs to the template
        # and must not pop the enclosing block's brace.
        self.write(
            "js/src/o.ts",
            "export function check(flag: boolean): number {\n"
            "  if (flag) {\n"
            "    return 0;\n"
            "  }\n"
            "  if (true) {} /[/*]/.test(\"x\");\n"
            "  if (true) { const x = `${1}`; } /[/*]/.test(\"x\");\n"
            "  const uncovered = 1;\n"
            "  return uncovered;\n"
            "}\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/o.ts",
            "export function check(flag: boolean): number {\n"
            "  if (flag) {\n"
            "    return 0;\n"
            "  }\n"
            "  if (true) {} /[/*]/.test(\"x\");\n"
            "  if (true) { const x = `${1}`; } /[/*]/.test(\"x\");\n"
            "  const uncovered = 1;\n"
            "  return uncovered + 1;\n"
            "}\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: every line covered except the changed line 8.
            handle.write(
                "SF:src/o.ts\n"
                "DA:1,1\nDA:2,1\nDA:3,1\nDA:4,1\nDA:5,1\nDA:6,1\nDA:7,1\n"
                "DA:8,0\nDA:9,1\n"
                "end_of_record\n"
            )

        out = self.run_main(lcov, base)
        self.assertIn("| `js/src/o.ts` | 1 | 1 | 0 | 0.0% |", out)
        self.assertIn("| **TOTAL** | 1 | 1 | 0 | 0.0% |", out)

    def test_regex_after_a_function_declaration_keeps_uncovered_lines_scored(self):
        # `function ready() {} /[/*]/.test("/");` — the declaration body is
        # a statement block and the regex statement after it is a real
        # regex, so its class's /* hides nothing; the uncovered line after
        # stays in the denominator.
        self.write(
            "js/src/p.ts",
            "function ready() {} /[/*]/.test(\"/\");\n"
            "const uncovered = 1;\n"
            "export const after = uncovered;\n",
        )
        self.commit("base")
        base = self.head_sha()
        self.write(
            "js/src/p.ts",
            "function ready() {} /[/*]/.test(\"/\");\n"
            "const uncovered = 2;\n"
            "export const after = uncovered;\n",
        )
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            # c8-style: the changed line 2 is uncovered.
            handle.write("SF:src/p.ts\nDA:1,1\nDA:2,0\nDA:3,1\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("| `js/src/p.ts` | 1 | 1 | 0 | 0.0% |", out)
        self.assertIn("| **TOTAL** | 1 | 1 | 0 | 0.0% |", out)

    def test_diff_without_instrumented_files_says_so(self):
        self.write("README.md", "# Title\n")
        self.commit("base")
        base = self.head_sha()
        self.write("README.md", "# Title changed\n")
        self.commit("change")

        lcov = os.path.join(self.repo, "lcov.info")
        with open(lcov, "w", encoding="utf-8") as handle:
            handle.write("SF:src/a.ts\nDA:1,1\nend_of_record\n")

        out = self.run_main(lcov, base)
        self.assertIn("No changed file in this diff has instrumented lines.", out)
        self.assertIn("`README.md`", out)


if __name__ == "__main__":
    unittest.main()
