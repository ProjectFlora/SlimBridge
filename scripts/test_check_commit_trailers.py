"""Tests for scripts/check_commit_trailers.py (Issue #139).

Covers the trailer detection (which commit messages count as referencing an
issue) and, in a temporary repository built with git, the commit listing over
a revision range: merge commits are skipped and every commit without a
trailer is reported.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPTS_DIR)

import check_commit_trailers as checker  # noqa: E402

GIT = shutil.which("git")


class HasTrailerTests(unittest.TestCase):
    def test_accepts_the_documented_forms(self):
        for message in (
            "Add the handshake\n\nRefs #13\n",
            "Add the handshake\n\nCloses #139\n",
            "Add the handshake\n\nFixes #7\n",
            "Add the handshake\nrefs#13\n",
            "Add the handshake\ncloses #13\n",
            "Add the handshake\n\nBody text\nFixes #9\nMore text\n",
        ):
            self.assertTrue(checker.has_trailer(message), message)

    def test_rejects_messages_without_a_trailer(self):
        for message in (
            "Add the handshake\n",
            "Add the handshake\n\nSee issue 13\n",
            "Add the handshake\n\nReferences #13\n",
            "Add the handshake\n\n  Refs #13\n",  # not at the start of a line
            "Add the handshake\n\nRefs\n",
            "Add the handshake\n\nRef #13\n",
            "",
        ):
            self.assertFalse(checker.has_trailer(message), message)

    def test_rejects_a_subject_only_reference(self):
        # The subject is part of %B but is not the body trailer the rule
        # requires (Orca Bot review of dd7932c).
        for message in (
            "Refs #139\n",
            "Closes #13\n",
            "Fixes #7\n",
            "Add the handshake Refs #13\n",  # not at the start of the subject
        ):
            self.assertFalse(checker.has_trailer(message), message)


class CommitsMissingTrailerTests(unittest.TestCase):
    def test_reports_only_the_commits_without_a_trailer(self):
        commits = [
            ("a" * 40, "One\n\nRefs #1\n"),
            ("b" * 40, "Two\n"),
            ("c" * 40, "Three\n\nCloses #3\n"),
            ("d" * 40, "Four\n"),
        ]
        missing = checker.commits_missing_trailer(commits)
        self.assertEqual(["b" * 40, "d" * 40], [sha for sha, _ in missing])


@unittest.skipIf(GIT is None, "git is not installed")
class ListCommitsTests(unittest.TestCase):
    def setUp(self):
        self.repo = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.repo)
        previous_cwd = os.getcwd()
        os.chdir(self.repo)
        self.addCleanup(os.chdir, previous_cwd)
        self.git("init", "--quiet", "-b", "main")
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                  "commit", "--quiet", "--allow-empty", "-m", "Base\n\nRefs #1")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()
        self.git("checkout", "--quiet", "-b", "feature")

    def git(self, *args):
        return subprocess.run(
            [GIT, *args], cwd=self.repo, check=True, capture_output=True, text=True
        )

    def test_lists_non_merge_commits_and_marks_missing_trailers(self):
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "First\n\nRefs #2")
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "Second without one")
        # A merge commit in the range must not be reported.
        self.git("checkout", "--quiet", "-b", "side", self.base)
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "Side\n\nRefs #3")
        self.git("checkout", "--quiet", "feature")
        self.git("-c", "user.name=merge", "-c", "user.email=merge@example.com",
                 "merge", "--quiet", "--no-ff", "-m", "Merge side", "side")

        commits = checker.list_commits("main..feature")
        subjects = [checker.subject(message) for _, message in commits]
        # git log order is by commit time, which is not deterministic in a
        # fast test repo; compare as a set. The merge commit is skipped.
        self.assertCountEqual(["Second without one", "Side", "First"], subjects)
        missing = checker.commits_missing_trailer(commits)
        self.assertEqual(["Second without one"],
                         [checker.subject(message) for _, message in missing])

    def test_main_fails_on_a_missing_trailer(self):
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "Bad commit")
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.assertEqual(1, self.run_main())

    def test_main_passes_when_every_commit_has_a_trailer(self):
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--quiet", "--allow-empty", "-m", "Good\n\nRefs #4")
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.assertEqual(0, self.run_main())

    def run_main(self):
        return checker.main(["check_commit_trailers.py"])


if __name__ == "__main__":
    unittest.main()
