"""Tests for scripts/find-previous-tag.sh and its workflow entry points.

The script picks the tag a GitHub Release starts its generated notes from.
The ordering cases mirror Issue #300: `sort -V` places a pre-release such as
0.7.0-rc.1 after its final version 0.7.0, so the notes of 0.7.1 started at
0.7.0-rc.1 and repeated pull requests already listed for 0.7.0. The script
sorts in SemVer order (a pre-release before its final version, pre-release
identifiers compared one by one per section 11), and a final release skips
pre-release tags, so its notes cover everything since the last final
version.

The release workflows of .github/workflows/ are exercised too, by reading
each "Create the GitHub Release" step and running `bash -n` over its own
commands, so a workflow that calls the script the repository does not have,
with the wrong prefix, or with commands that no longer parse, fails here
instead of at release time.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import os
import subprocess
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
FIND_PREVIOUS = os.path.join(SCRIPTS_DIR, "find-previous-tag.sh")
REPO_ROOT = os.path.dirname(SCRIPTS_DIR)
WORKFLOWS_DIR = os.path.join(REPO_ROOT, ".github", "workflows")

# The four release workflows and the tag prefix of each package.
RELEASE_WORKFLOWS = {
    "release-android.yml": "maven-v",
    "release-apple.yml": "v",
    "release-js.yml": "js-v",
    "release-nuget.yml": "nuget-v",
}


def run_script(prefix, tag, candidates):
    """Runs the script with the candidate tags on stdin.

    Returns the CompletedProcess; callers assert on returncode and stdout.
    """
    return subprocess.run(
        ["bash", FIND_PREVIOUS, prefix, tag],
        input="\n".join(candidates) + "\n",
        capture_output=True, text=True, timeout=60)


def previous(prefix, tag, candidates):
    result = run_script(prefix, tag, candidates)
    if result.returncode != 0:
        raise AssertionError(
            "find-previous-tag.sh failed (%d): %s"
            % (result.returncode, result.stderr))
    return result.stdout.strip()


def _workflow_lines(name):
    with open(os.path.join(WORKFLOWS_DIR, name), encoding="utf-8") as f:
        return f.read().splitlines()


def _job_block(lines, job_name, workflow):
    """The lines of one job, from its ``name:`` line up to the next job."""
    start = None
    for i, line in enumerate(lines):
        if line == "  %s:" % job_name:
            start = i
            break
    if start is None:
        raise AssertionError("no job %r in %s" % (job_name, workflow))
    block = []
    for line in lines[start + 1:]:
        # The next job is the first non-empty line indented less than a
        # job's content (jobs sit at two spaces, their content at four).
        if line.strip() and not line.startswith("    "):
            break
        block.append(line)
    return "\n".join(block)


def _step_run_block(lines, step_name, workflow):
    """The dedented body of the ``run:`` block of a named step.

    A line-based reader: enough for the workflow files of this repository,
    so the test can check the workflow's own commands without a YAML
    dependency.
    """
    start = None
    for i, line in enumerate(lines):
        if line.strip() == "- name: %s" % step_name:
            start = i
            break
    if start is None:
        raise AssertionError("no step %r in %s" % (step_name, workflow))
    in_run = False
    body_indent = None
    block = []
    for line in lines[start + 1:]:
        stripped = line.strip()
        if not in_run:
            if stripped.startswith("- name:"):
                break
            if stripped.startswith("run:"):
                in_run = True
            continue
        if not stripped:
            block.append("")
            continue
        indent = len(line) - len(line.lstrip())
        if body_indent is None:
            body_indent = indent
        if indent < body_indent:
            break
        block.append(line[body_indent:])
    if not in_run:
        raise AssertionError("step %r has no run block" % step_name)
    return "\n".join(block).strip("\n") + "\n"


class PreviousTagTests(unittest.TestCase):
    def test_final_after_its_prerelease_and_final_takes_the_final(self):
        # The Issue #300 scenario: with sort -V order the previous tag of
        # maven-v0.7.1 was maven-v0.7.0-rc.1, repeating the pull requests
        # already listed for maven-v0.7.0.
        self.assertEqual(
            previous("maven-v", "maven-v0.7.1", [
                "maven-v0.6.0", "maven-v0.7.0-rc.1", "maven-v0.7.0",
                "maven-v0.7.1"]),
            "maven-v0.7.0")

    def test_final_skips_its_own_prereleases(self):
        # A final release starts from the last final tag, so its notes cover
        # everything since the previous final version even when pre-release
        # tags sit in between.
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0", [
                "maven-v0.6.0", "maven-v0.7.0-rc.1", "maven-v0.7.0"]),
            "maven-v0.6.0")

    def test_prerelease_takes_the_immediately_preceding_final(self):
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0-rc.1", [
                "maven-v0.6.0", "maven-v0.7.0-rc.1"]),
            "maven-v0.6.0")

    def test_second_prerelease_takes_the_first(self):
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0-rc.2", [
                "maven-v0.7.0-rc.1", "maven-v0.7.0-rc.2"]),
            "maven-v0.7.0-rc.1")

    def test_hyphen_inside_prerelease_identifier_keeps_semver_order(self):
        # A prerelease identifier may contain a hyphen, e.g. alpha-beta.
        # Only the separator between the version part and the prerelease
        # part becomes "~" in the sort key; turning the identifier's own
        # hyphen into "~" as well would sort 1.0.0-alpha-beta before
        # 1.0.0-alpha (a "~" sorts before an empty string), the wrong way
        # round per SemVer section 11, where 1.0.0-alpha-beta comes after
        # 1.0.0-alpha and both come after 1.0.0-1 (numeric identifiers rank
        # below alphanumeric ones).
        candidates = ["v1.0.0-1", "v1.0.0-alpha", "v1.0.0-alpha-beta"]
        self.assertEqual(
            previous("v", "v1.0.0-alpha", candidates), "v1.0.0-1")
        self.assertEqual(
            previous("v", "v1.0.0-alpha-beta", candidates), "v1.0.0-alpha")

    def test_prerelease_that_is_a_prefix_of_another_keeps_semver_order(self):
        # alpha sorts before alpha1 (SemVer section 11.4.1: identifiers are
        # compared lexically, so the shorter one that is a prefix of the
        # other comes first), and both sort after the numeric identifier 1.
        # The original tag carried after the sort key must not take part in
        # the comparison: sorting whole records lets the tag text after the
        # tab decide, which orders v1.0.0-alpha1 before v1.0.0-alpha when
        # one key is a prefix of the other (both GNU and BSD sort -V do this).
        candidates = ["v1.0.0-1", "v1.0.0-alpha", "v1.0.0-alpha1"]
        self.assertEqual(
            previous("v", "v1.0.0-alpha", candidates), "v1.0.0-1")
        self.assertEqual(
            previous("v", "v1.0.0-alpha1", candidates), "v1.0.0-alpha")

    def test_dotted_numeric_identifiers_compare_as_numbers(self):
        # rc.2 before rc.10: dot-separated identifiers compare one by one
        # and all-digit identifiers compare as numbers (SemVer section
        # 11.4), so 2 < 10.
        candidates = ["v1.0.0-rc.2", "v1.0.0-rc.10"]
        self.assertEqual(
            previous("v", "v1.0.0-rc.10", candidates), "v1.0.0-rc.2")

    def test_prerelease_identifier_with_digits_compares_as_text(self):
        # rc10 before rc2: both are single non-numeric identifiers, so
        # SemVer compares them as ASCII text ("1" < "2") and rc10 precedes
        # rc2. sort -V compares the digit runs as numbers (2 < 10) and
        # reverses the pair: with it, releasing v1.0.0-rc2 among v0.9.0,
        # v1.0.0-rc10 and v1.0.0-rc2 picked v0.9.0, repeating the changes
        # already listed for rc10.
        candidates = ["v0.9.0", "v1.0.0-rc10", "v1.0.0-rc2"]
        self.assertEqual(
            previous("v", "v1.0.0-rc2", candidates), "v1.0.0-rc10")
        self.assertEqual(
            previous("v", "v1.0.0-rc10", candidates), "v0.9.0")

    def test_dotted_numeric_identifier_before_hyphenated_identifier(self):
        # alpha.1 before alpha-beta: the identifiers compare one by one and
        # "alpha" is a prefix of "alpha-beta", so alpha.1 sorts first.
        # Ordering the whole strings by bytes or by version fields can
        # reverse the pair: "-" (0x2D) sorts before "." (0x2E), so a
        # byte-wise comparison puts alpha-beta first, and sort -V did too.
        candidates = ["v1.0.0-alpha.1", "v1.0.0-alpha-beta"]
        self.assertEqual(
            previous("v", "v1.0.0-alpha-beta", candidates),
            "v1.0.0-alpha.1")

    def test_prerelease_after_a_final_takes_the_final(self):
        self.assertEqual(
            previous("maven-v", "maven-v0.8.0-rc.1", [
                "maven-v0.7.0", "maven-v0.8.0-rc.1"]),
            "maven-v0.7.0")

    def test_several_prereleases_between_two_finals(self):
        candidates = [
            "maven-v0.6.0", "maven-v0.7.0-rc.1", "maven-v0.7.0-rc.2",
            "maven-v0.7.0", "maven-v0.7.1"]
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0-rc.1", candidates),
            "maven-v0.6.0")
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0-rc.2", candidates),
            "maven-v0.7.0-rc.1")
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0", candidates),
            "maven-v0.6.0")
        self.assertEqual(
            previous("maven-v", "maven-v0.7.1", candidates),
            "maven-v0.7.0")

    def test_first_release_has_no_previous(self):
        result = run_script("maven-v", "maven-v0.1.0", ["maven-v0.1.0"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "")

    def test_tag_among_other_candidates_only(self):
        # The released tag does not have to be last in the listing.
        self.assertEqual(
            previous("maven-v", "maven-v0.2.0", [
                "maven-v0.1.0", "maven-v0.2.0", "maven-v0.3.0"]),
            "maven-v0.1.0")

    def test_released_tag_not_among_candidates_prints_nothing(self):
        result = run_script("maven-v", "maven-v0.9.0", ["maven-v0.1.0"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "")

    def test_no_candidates_prints_nothing(self):
        result = subprocess.run(
            ["bash", FIND_PREVIOUS, "maven-v", "maven-v0.1.0"],
            input="", capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "")

    def test_ignores_tags_that_are_not_versions(self):
        # Only PREFIX followed by a digit takes part, so unrelated tags that
        # share the prefix cannot become the previous tag.
        self.assertEqual(
            previous("maven-v", "maven-v0.2.0", [
                "maven-v0.1.0", "maven-v0.2.0", "maven-vfoo",
                "maven-vnext", "maven-"]),
            "maven-v0.1.0")

    def test_ignores_other_prefixes(self):
        self.assertEqual(
            previous("js-v", "js-v0.2.0", [
                "js-v0.1.0", "js-v0.2.0", "maven-v0.9.0", "v0.9.0"]),
            "js-v0.1.0")

    def test_orders_by_number_not_text(self):
        self.assertEqual(
            previous("js-v", "js-v0.10.0", ["js-v0.9.0", "js-v0.10.0"]),
            "js-v0.9.0")

    def test_build_metadata_counts_as_final(self):
        # Build metadata is not a pre-release part: a version with it is a
        # final release, so it is a valid previous tag and is never skipped.
        self.assertEqual(
            previous("maven-v", "maven-v0.7.1", [
                "maven-v0.6.0", "maven-v0.7.0+build-1", "maven-v0.7.1"]),
            "maven-v0.7.0+build-1")
        self.assertEqual(
            previous("maven-v", "maven-v0.7.0+build-1", [
                "maven-v0.6.0", "maven-v0.7.0+build-1"]),
            "maven-v0.6.0")

    def test_missing_last_line_without_newline_still_counts(self):
        result = subprocess.run(
            ["bash", FIND_PREVIOUS, "maven-v", "maven-v0.2.0"],
            input="maven-v0.1.0\nmaven-v0.2.0",
            capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "maven-v0.1.0")

    def test_usage_error_exits_2(self):
        result = subprocess.run(
            ["bash", FIND_PREVIOUS],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 2)
        self.assertIn("usage:", result.stderr)


class WorkflowTests(unittest.TestCase):
    def test_each_release_workflow_calls_the_script_with_its_prefix(self):
        for workflow, prefix in RELEASE_WORKFLOWS.items():
            with self.subTest(workflow=workflow):
                body = _step_run_block(
                    _workflow_lines(workflow),
                    "Create the GitHub Release", workflow)
                self.assertIn("scripts/find-previous-tag.sh %s " % prefix, body)
                self.assertNotIn("sort -V", body)

    def test_each_release_job_checks_the_repository_out(self):
        # The notes script lives in the repository, so the github-release
        # job, which starts on a fresh runner, checks the tagged commit out.
        for workflow in RELEASE_WORKFLOWS:
            with self.subTest(workflow=workflow):
                text = _job_block(
                    _workflow_lines(workflow), "github-release", workflow)
                self.assertIn("actions/checkout@", text)
                self.assertLess(
                    text.index("actions/checkout@"),
                    text.index("- name: Create the GitHub Release"))

    def test_release_steps_still_parse_as_bash(self):
        for workflow in RELEASE_WORKFLOWS:
            with self.subTest(workflow=workflow):
                body = _step_run_block(
                    _workflow_lines(workflow),
                    "Create the GitHub Release", workflow)
                result = subprocess.run(
                    ["bash", "-n"], input=body,
                    capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()