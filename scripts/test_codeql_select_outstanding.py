#!/usr/bin/env python3
"""Tests for scripts/codeql-select-outstanding.py.

Covers the acceptance criteria of issue #293: a language is selected from
the diff since its last completed analysis (the codeql/analyzed/<language>
tag), so a docs-only push still selects Swift after a cancelled Swift scan;
a missing or unusable tag selects the language without a diff, so the
changes of a cancelled run stay outstanding; a missing base commit, a
non-fast-forward range, and a failing selection select every language; and
an unreachable origin only degrades the selection instead of failing the
run. The repository is a temporary git repository with real commits and
tags.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
SELECT_OUTSTANDING = os.path.join(SCRIPTS_DIR, "codeql-select-outstanding.py")

# Paths that trigger one language each, plus a docs path that triggers none.
SWIFT = "apple/Sources/SlimBridge/SlimBridge.swift"
JS = "js/src/index.ts"
PYTHON = "tools/coverage.py"  # any *.py path; the rule is **/*.py
DOCS = "docs/notes.md"
SELECTOR = "scripts/codeql-select-languages.py"
WORKFLOW = ".github/workflows/codeql.yml"


class Repo(unittest.TestCase):
    """A temporary git repository with helpers for commits and tags."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="codeql-outstanding-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "Test")

    def git(self, *args, **kwargs):
        kwargs.setdefault("text", True)
        return subprocess.run(["git", *args], cwd=self.dir,
                              capture_output=True, timeout=60, **kwargs)

    def commit(self, name, **files):
        """Commit the given path -> content mappings; return the commit SHA."""
        for path, content in files.items():
            full = os.path.join(self.dir, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as f:
                f.write(content)
        self.git("add", "-A")
        result = self.git("commit", "-q", "-m", name)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.git("rev-parse", "HEAD", text=True).stdout.strip()

    def tag(self, language, sha):
        result = self.git("tag", "codeql/analyzed/{}".format(language), sha)
        self.assertEqual(result.returncode, 0, result.stderr)

    def all_languages(self):
        """The canonical language list, from the selector itself (--all)."""
        result = subprocess.run(
            [sys.executable,
             os.path.join(SCRIPTS_DIR, "codeql-select-languages.py"), "--all"],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def tag_all(self, sha, skip=()):
        """Move every language's tag to sha, except the skipped ones.

        A language without a tag is selected without a diff (its baseline
        is unknown), so a test that expects a specific selection must tag
        every language it does not want selected.
        """
        for language in self.all_languages():
            if language not in skip:
                self.tag(language, sha)

    def select(self, before, after):
        """Run the script; return (returncode, languages, stderr)."""
        result = subprocess.run(
            [sys.executable, SELECT_OUTSTANDING,
             "--before", before, "--after", after],
            cwd=self.dir, capture_output=True, text=True, timeout=120)
        languages = json.loads(result.stdout) if result.stdout.strip() else None
        return result.returncode, languages, result.stderr

    def diverged(self, name, **files):
        """A commit on a side branch, off the history of the tip."""
        self.git("checkout", "-q", "-b", "side")
        sha = self.commit(name, **files)
        self.git("checkout", "-q", "-")
        return sha


class TagBaselineTest(Repo):
    def test_tag_behind_tip_selects_the_language(self):
        # The problem-1 pattern: the Swift change landed in c2, its scan was
        # cancelled, and c3 is docs-only. The docs-only push must still
        # select Swift, because the diff since the last completed Swift
        # analysis (c1) contains the unanalyzed change. Every language is
        # tagged at c1, so only the Swift diff selects anything.
        c1 = self.commit("base", **{SWIFT: "v1", DOCS: "v1"})
        self.tag_all(c1)
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        c3 = self.commit("docs only", **{DOCS: "v2"})
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertEqual(languages, ["swift"])

    def test_tag_at_the_analyzed_change_selects_nothing(self):
        # The Swift change is already analyzed: its tag is at the change.
        c1 = self.commit("base", **{SWIFT: "v1", DOCS: "v1"})
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        self.tag_all(c2)
        c3 = self.commit("docs only", **{DOCS: "v2"})
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertEqual(languages, [])

    def test_tag_at_the_tip_selects_nothing(self):
        # The tip itself was analyzed for Swift: even though the push range
        # touches Swift, there is nothing outstanding.
        c1 = self.commit("base", **{SWIFT: "v1", DOCS: "v1"})
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        self.tag_all(c2)
        code, languages, err = self.select(c1, c2)
        self.assertEqual(code, 0, err)
        self.assertEqual(languages, [])

    def test_languages_mix_independently(self):
        # Swift is outstanding (old tag, relevant diff); Python was analyzed
        # at the tip and must not be selected although the push range
        # touches it. The other languages are tagged at the push base: the
        # Python change selects none of them.
        c1 = self.commit("base", **{SWIFT: "v1", PYTHON: "v1"})
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        c3 = self.commit("python change", **{PYTHON: "v2"})
        self.tag_all(c2, skip=("swift", "python"))
        self.tag("swift", c1)
        self.tag("python", c3)
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertEqual(languages, ["swift"])

    def test_missing_tag_selects_the_language_without_a_baseline(self):
        # The bootstrap state: no tag exists, so nothing about the language
        # is known to be analyzed. Every language is selected, without any
        # diff; the first completed analyses move the tags.
        c1 = self.commit("base", **{DOCS: "v1"})
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        code, languages, err = self.select(c1, c2)
        self.assertEqual(code, 0, err)
        self.assertEqual(len(languages), len(self.all_languages()))
        self.assertIn("swift", languages)
        self.assertIn("is missing", err)

    def test_missing_tag_keeps_a_cancelled_change_outstanding(self):
        # The regression the push-range fallback lost: c2 changed Swift and
        # its run was cancelled (no Swift tag exists), and c3 is docs-only.
        # The docs-only push must still select Swift: with no baseline the
        # language is selected without a diff, so the change the cancelled
        # run left outstanding is covered even though c2..c3 holds only docs.
        c1 = self.commit("base", **{DOCS: "v1"})
        c2 = self.commit("swift change, cancelled", **{SWIFT: "v2"})
        c3 = self.commit("docs only", **{DOCS: "v2"})
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertIn("swift", languages)

    def test_unusable_tag_selects_the_language_without_a_baseline(self):
        # A force push left the tag off the history: the baseline is
        # unknown, so the language is selected without a diff instead of
        # failing or falling back to the push range.
        c1 = self.commit("base", **{DOCS: "v1"})
        side = self.diverged("side change", **{SWIFT: "side"})
        self.tag("swift", side)
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        code, languages, err = self.select(c1, c2)
        self.assertEqual(code, 0, err)
        self.assertIn("swift", languages)
        self.assertIn("does not lead to", err)

    def test_unusable_tag_keeps_a_cancelled_change_outstanding(self):
        # The same regression with an unusable tag: the Swift tag was left
        # off the history by a force push, the Swift change of c2 was
        # cancelled, and c3 is docs-only. Swift must still be selected,
        # although the push range no longer tells us anything about it.
        c1 = self.commit("base", **{DOCS: "v1"})
        side = self.diverged("side change", **{SWIFT: "side"})
        self.tag("swift", side)
        c2 = self.commit("swift change, cancelled", **{SWIFT: "v2"})
        c3 = self.commit("docs only", **{DOCS: "v2"})
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertIn("swift", languages)
        self.assertIn("does not lead to", err)

    def test_unreachable_origin_degrades_to_local_tags(self):
        # No origin remote: the best-effort fetch fails, but the local tags
        # still provide the baselines. The run must not fail.
        c1 = self.commit("base", **{SWIFT: "v1", DOCS: "v1"})
        self.tag_all(c1)
        c2 = self.commit("swift change", **{SWIFT: "v2"})
        c3 = self.commit("docs only", **{DOCS: "v2"})
        code, languages, err = self.select(c2, c3)
        self.assertEqual(code, 0, err)
        self.assertEqual(languages, ["swift"])
        self.assertIn("Cannot fetch tags", err)


class FailSafeTest(Repo):
    def test_missing_base_selects_every_language(self):
        c1 = self.commit("base", **{DOCS: "v1"})
        code, languages, err = self.select("0" * 40, c1)
        self.assertEqual(code, 0, err)
        self.assertIn("swift", languages)
        self.assertIn("actions", languages)
        self.assertEqual(len(languages), 6)
        self.assertIn("not available", err)

    def test_non_fast_forward_selects_every_language(self):
        c1 = self.commit("base", **{DOCS: "v1"})
        side = self.diverged("side change", **{SWIFT: "side"})
        c2 = self.commit("main change", **{DOCS: "v2"})
        code, languages, err = self.select(side, c2)
        self.assertEqual(code, 0, err)
        self.assertEqual(len(languages), 6)
        self.assertIn("not a fast-forward", err)

    def test_change_to_the_selection_logic_selects_every_language(self):
        # The selector's ALWAYS_ALL_PATHS covers the workflow and the
        # selector itself; the outstanding script joins them. Every language
        # is tagged at the base, so the selection really comes from the
        # always-all path, not from a missing baseline.
        c1 = self.commit("base", **{DOCS: "v1"})
        self.tag_all(c1)
        c2 = self.commit("selector change", **{SELECTOR: "v2"})
        code, languages, err = self.select(c1, c2)
        self.assertEqual(code, 0, err)
        self.assertEqual(len(languages), 6)

    def test_change_to_the_outstanding_script_selects_every_language(self):
        c1 = self.commit("base", **{DOCS: "v1"})
        self.tag_all(c1)
        c2 = self.commit("script change",
                         **{"scripts/codeql-select-outstanding.py": "v2"})
        code, languages, err = self.select(c1, c2)
        self.assertEqual(code, 0, err)
        self.assertEqual(len(languages), 6)


if __name__ == "__main__":
    unittest.main()