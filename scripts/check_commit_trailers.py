#!/usr/bin/env python3
"""Checks that every non-merge commit of a pull request references its issue.

CONTRIBUTING.md ("Commit style") requires every commit to carry a trailer line
`Refs #N` or `Closes #N` in its body. This check fails when a commit lacks one.

Run from the repository root on a checkout that has the full history and the
base branch (CI checks out with fetch-depth 0):

    python3 scripts/check_commit_trailers.py [rev-range]

The default range is `origin/main..HEAD`. Exits non-zero, listing every
offending commit, when at least one commit lacks the trailer.
"""

import re
import subprocess
import sys

# GitHub's closing-keyword spelling, case-insensitive, with an optional space
# before the issue number, at the start of a line.
TRAILER = re.compile(r"^(refs|closes|fixes)\s*#\d+", re.IGNORECASE)

DEFAULT_RANGE = "origin/main..HEAD"


def has_trailer(message):
    """Returns True when the commit body carries an issue trailer.

    The subject (first line) does not count: the %B format includes it, and a
    subject-only reference is not the body trailer the rule requires.
    """
    return any(TRAILER.match(line) for line in message.splitlines()[1:])


def list_commits(rev_range):
    """Returns [(sha, message)] for the non-merge commits in rev_range."""
    raw = subprocess.run(
        ["git", "log", "--no-merges", "--format=%H%x00%B%x00", rev_range],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    # Each commit contributes "SHA\0body\0"; the trailing split part is empty.
    parts = raw.split("\x00")
    return [(parts[i], parts[i + 1]) for i in range(0, len(parts) - 1, 2)]


def commits_missing_trailer(commits):
    """Returns the (sha, message) pairs from commits that lack a trailer."""
    return [(sha, message) for sha, message in commits if not has_trailer(message)]


def subject(message):
    return message.splitlines()[0] if message.splitlines() else "(no message)"


def main(argv):
    rev_range = argv[1] if len(argv) > 1 else DEFAULT_RANGE
    commits = list_commits(rev_range)
    missing = commits_missing_trailer(commits)
    if missing:
        lines = [
            "Commit trailers: {} of {} commit(s) in {} lack a "
            "`Refs #N`/`Closes #N`/`Fixes #N` trailer:".format(
                len(missing), len(commits), rev_range
            )
        ]
        lines += ["  {}: {}".format(sha[:12], subject(message)) for sha, message in missing]
        lines.append(
            "Every commit must reference the issue it implements "
            "(see CONTRIBUTING.md, 'Commit style')."
        )
        print("\n".join(lines), file=sys.stderr)
        return 1
    print("OK: all {} commit(s) in {} carry an issue trailer".format(len(commits), rev_range))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
