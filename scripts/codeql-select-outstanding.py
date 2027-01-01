#!/usr/bin/env python3
"""Select the CodeQL languages whose analyses are outstanding for a push to main.

The CodeQL workflow (.github/workflows/codeql.yml) runs this script for a
push to main instead of diffing the push's own range alone: a run that a
later push cancelled leaves its languages unanalyzed, and the replacing
push's range no longer contains those changes. The script therefore selects
each language from the diff between the commit its last completed analysis
covered and the new tip, so a selective push covers what cancelled runs left
outstanding.

The baseline of a language is the tag ``codeql/analyzed/<language>``, which
the analysis jobs move to their commit after a successful analysis. A
cancelled or failed analysis leaves its tag where it was, so the language
stays outstanding until a later run analyzes it. A language whose tag is
missing (the bootstrap state, or the language was never analyzed) or
unusable (a force push left it off the history) has no baseline at all:
what it still needs is unknown, so the language is selected without a diff,
like every other uncertain state below. Falling back to the push's own range
instead would lose the changes of a run a later push cancelled whenever the
push range no longer contains them. The state clears when an analysis
completes and moves the tag. The scheduled run does not use this script: it
analyzes every language.

Every failure selects every language, like the per-push selection in the
workflow: the base commit must exist and be an ancestor of the new tip, and
a failing diff selects everything. An unreachable origin only degrades the
selection to the tags the checkout already has; it never fails the run.

Usage:
    python3 scripts/codeql-select-outstanding.py --before "$BEFORE" --after "$AFTER"

The selected languages are printed to stdout as a JSON array, in the
canonical order of codeql-select-languages.py, whose rules decide which
files need which language (it runs this script's ranges through that
selector unchanged). The tags are read from the local repository, after a
best-effort ``git fetch --tags origin``.

Run the tests with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import argparse
import json
import os
import subprocess
import sys

SELECTOR = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "codeql-select-languages.py")
# The tag whose commit is the last completed analysis of a language. The
# analysis jobs in .github/workflows/codeql.yml move it; deleting all of
# them selects every language until the analyses complete and move the
# tags back.
TAG_PREFIX = "codeql/analyzed/"


def git(*args, text=False):
    """Run git in the current repository and return the CompletedProcess.

    Byte mode by default: the diff feeds NUL-separated paths straight into
    the selector, and no locale round-trip can quote a path.
    """
    return subprocess.run(["git", *args], capture_output=True, text=text,
                          timeout=300)


def selector_languages():
    """The canonical language list, from the selector itself (--all)."""
    out = subprocess.run([sys.executable, SELECTOR, "--all"],
                         capture_output=True, text=True, check=True,
                         timeout=60).stdout
    return json.loads(out)


def selector_selects(diff, language):
    """Run the selector over one NUL-separated diff; True when it selects
    ``language``. The diff and the selector's answer travel as bytes, so no
    locale round-trip can alter a path."""
    out = subprocess.run([sys.executable, SELECTOR], input=diff,
                         capture_output=True, timeout=60).stdout
    return language in json.loads(out)


def tag_commit(language, after):
    """The commit the baseline tag of ``language`` points at, or None.

    None means "no usable baseline": the tag is missing (the bootstrap
    state, or the language was never analyzed) or it does not lead to
    ``after`` (a force push left it off the history). The caller selects
    the language without a diff, so an unknown baseline never skips a
    scan.
    """
    ref = "refs/tags/{}{}".format(TAG_PREFIX, language)
    resolved = git("rev-parse", "--verify", "--quiet", "{}^{{commit}}".format(ref),
                   text=True)
    sha = resolved.stdout.strip()
    if not sha:
        print("The tag {} is missing; selecting {} without a baseline.".format(
            ref, language), file=sys.stderr)
        return None
    if git("merge-base", "--is-ancestor", sha, after).returncode != 0:
        print("The tag {} does not lead to {}; selecting {} without a "
              "baseline.".format(ref, after[:7], language), file=sys.stderr)
        return None
    return sha


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--before", required=True,
                        help="the base commit of the push (github.event.before)")
    parser.add_argument("--after", required=True,
                        help="the new tip of the push (github.event.after)")
    args = parser.parse_args(argv)
    before, after = args.before, args.after

    def select_all(reason):
        # An incomplete or uncertain diff must never skip a scan: every
        # failure selects every language, like the per-push selection.
        print(reason, file=sys.stderr)
        print(json.dumps(selector_languages()))
        return 0

    if git("cat-file", "-e", "{}^{{commit}}".format(before)).returncode != 0:
        return select_all("The base commit {} of the push is not available; "
                          "selecting every language.".format(before[:7]))
    if git("merge-base", "--is-ancestor", before, after).returncode != 0:
        return select_all("The push range {}..{} is not a fast-forward; "
                          "selecting every language.".format(before[:7], after[:7]))

    # Best effort: without the fetched tags, every language the checkout did
    # not already carry a tag for is selected without a baseline.
    if git("fetch", "--tags", "origin").returncode != 0:
        print("Cannot fetch tags from origin; using the tags the checkout "
              "already has.", file=sys.stderr)

    selected = []
    for language in selector_languages():
        start = tag_commit(language, after)
        if start is None:
            # No usable baseline: what the language still needs is unknown,
            # and an unknown state must never skip a scan. Selecting the
            # language covers the changes of a run a later push cancelled
            # even when this push's own range no longer contains them; the
            # state clears once an analysis completes and moves the tag.
            selected.append(language)
            continue
        diff = git("diff", "--name-only", "-z", "--no-renames", start, after)
        if diff.returncode != 0:
            return select_all("The diff {}..{} failed; selecting every "
                              "language.".format(start[:7], after[:7]))
        if selector_selects(diff.stdout, language):
            selected.append(language)
    print(json.dumps(selected))
    return 0


if __name__ == "__main__":
    sys.exit(main())