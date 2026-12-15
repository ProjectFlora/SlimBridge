"""Tests for scripts/diff_coverage.py.

The diff parsing runs against real throwaway git repositories, so the hunks
are real `git diff --unified=0` output; the LCOV parsing uses fixture files
in the shape c8 writes for the js test suite (paths relative to js/). The
end-to-end test drives main() and checks the Markdown table a reviewer sees.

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
        coverage = diff_coverage.lcov_coverage(path)
        self.assertEqual(coverage, {"src/protocol.ts": {23: 1, 24: 0}, "src/json.ts": {3: 7}})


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
            "/* a */ // note\n",  # 14: block comment then a line comment, no code
        )
        self.commit("base")
        rev = self.head_sha()
        self.assertEqual(diff_coverage.executable_lines("f.ts", rev), {6, 9, 10, 12})

    def test_missing_file_returns_none(self):
        self.write("f.ts", "x\n")
        self.commit("base")
        rev = self.head_sha()
        self.assertIsNone(diff_coverage.executable_lines("missing.ts", rev))


class ResolveTest(unittest.TestCase):
    def setUp(self):
        self.coverage = {"src/protocol.ts": {1: 1}, "README.md": {}}

    def test_exact_match(self):
        self.assertEqual(diff_coverage.resolve("src/protocol.ts", self.coverage), "src/protocol.ts")

    def test_c8_paths_are_js_relative(self):
        # The diff reports repo-relative paths, c8 keys files under js/.
        self.assertEqual(diff_coverage.resolve("js/src/protocol.ts", self.coverage), "src/protocol.ts")

    def test_no_match(self):
        self.assertIsNone(diff_coverage.resolve("js/src/missing.ts", self.coverage))


class PercentTest(unittest.TestCase):
    def test_percent_and_na(self):
        self.assertEqual(diff_coverage.percent(3, 4), "75.0%")
        self.assertEqual(diff_coverage.percent(0, 0), "n/a")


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