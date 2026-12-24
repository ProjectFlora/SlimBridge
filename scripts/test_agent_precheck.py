"""Tests for scripts/agent-precheck.sh (Issue #326).

A fake ``gh`` on PATH plays the GitHub API: the precheck's ``--jq`` filters
run through the real ``jq``, so the tests exercise the script's own logic
against canned issue, PR, comment, review-thread and issue-field data.

The cases cover the issue-reply scan (#326): an issue whose linked PR the PR
scan skipped for an active claim must not wake a run through a newer owner
comment, while a claim that cannot be read still wakes the run. To exercise
the issue-reply scan on its own, the issue carries no agent label, so the PR
scan's label check does not wake the run and the issue-reply scan decides.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
PRECHECK = os.path.join(SCRIPTS_DIR, "agent-precheck.sh")
BASH = shutil.which("bash")
JQ = shutil.which("jq")

# The fake gh: it answers the calls the precheck makes from a scenario JSON
# file (PRECHECK_SCENARIO). API and list responses are stored raw, so the
# precheck's own --jq filters run through the real jq, exactly as gh applies
# them. FAKE_GH_FAIL lists endpoint keys the fake gh must fail, so the
# precheck sees a read error and must treat it as "cannot be read".
# FAKE_GH_FAIL_JQ fails only the API calls whose --jq filter contains that
# text, so one read of an endpoint can fail while the others succeed (the
# claim lookup and the issue-reply scan read the same comments endpoint).
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys

with open(os.environ["PRECHECK_SCENARIO"]) as handle:
    scenario = json.load(handle)
fail = set(os.environ.get("FAKE_GH_FAIL", "").split(","))
fail_jq = os.environ.get("FAKE_GH_FAIL_JQ", "")


def jq_filter(expression, payload):
    # gh applies --jq to each page's JSON; one page keeps the filter simple.
    # -r matches gh: string results are raw (unquoted), objects and arrays
    # stay compact JSON.
    result = subprocess.run(
        [os.environ["JQ"], "-r", expression],
        input=json.dumps(payload), capture_output=True, text=True,
    )
    if result.returncode != 0:
        sys.exit("jq failed: " + result.stderr)
    sys.stdout.write(result.stdout)


def payload_for(key):
    if key in fail:
        sys.exit("fake gh: %s failed on request" % key)
    if key not in scenario:
        sys.exit("fake gh: no scenario data for %s" % key)
    return scenario[key]


args = sys.argv[1:]
if args[:1] == ["auth"]:
    sys.exit(0)
elif args[:2] == ["repo", "view"]:
    sys.stdout.write(scenario["repo"] + "\n")
elif args[:2] == ["api", "user"]:
    jq_filter(args[args.index("--jq") + 1], {"login": scenario["agent_login"]})
elif args[:2] == ["issue", "list"]:
    label = args[args.index("--label") + 1]
    issues = [issue for issue in scenario["issues"] if label in issue["labels"]]
    jq_filter(args[args.index("--jq") + 1], issues)
elif args[:2] == ["pr", "list"]:
    jq_filter(args[args.index("--jq") + 1], scenario["prs"])
elif args[:2] == ["pr", "checks"]:
    sys.exit(scenario.get("pr_checks_exit", {}).get(args[2], 0))
elif args[:2] == ["api", "graphql"]:
    jq_filter(args[args.index("--jq") + 1], scenario["review_threads"])
elif args[0] == "api":
    # Drop header flags (-H VALUE) and --paginate; the endpoint is the first
    # positional argument left.
    rest = []
    skip_value = False
    for arg in args[1:]:
        if skip_value:
            skip_value = False
            continue
        if arg == "-H":
            skip_value = True
            continue
        if arg == "--paginate":
            continue
        rest.append(arg)
    endpoint = rest[0].split("?")[0]
    if fail_jq and "--jq" in rest and fail_jq in rest[rest.index("--jq") + 1]:
        sys.exit("fake gh: %s failed on request for this filter" % endpoint)
    data = payload_for(endpoint)
    if "--jq" in rest:
        jq_filter(rest[rest.index("--jq") + 1], data)
    else:
        sys.stdout.write(json.dumps(data) + "\n")
else:
    sys.exit("fake gh: unexpected call %r" % args)
'''


@unittest.skipUnless(BASH, "bash is not installed")
@unittest.skipUnless(JQ, "jq is not installed")
class AgentPrecheckTestCase(unittest.TestCase):
    REPO = "ProjectFlora/Test"
    AGENT = "agent-user"
    OWNER = "owner-user"
    ISSUE = 326
    PR = 400

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        bin_dir = os.path.join(self.tmp.name, "bin")
        os.mkdir(bin_dir)
        fake_gh = os.path.join(bin_dir, "gh")
        with open(fake_gh, "w") as handle:
            handle.write(FAKE_GH)
        os.chmod(fake_gh, 0o755)
        self.scenario_path = os.path.join(self.tmp.name, "scenario.json")

    def scenario(self, issue_comments=(), issue_fields=(), issue_labels=("enhancement",),
                 pr_checks_exit=None):
        repo = self.REPO
        issue_key = "repos/%s/issues/%d" % (repo, self.ISSUE)
        comments_key = issue_key + "/comments"
        fields_key = issue_key + "/issue-field-values"
        pr_issue_comments = "repos/%s/issues/%d/comments" % (repo, self.PR)
        pr_review_comments = "repos/%s/pulls/%d/comments" % (repo, self.PR)
        pr_reviews = "repos/%s/pulls/%d/reviews" % (repo, self.PR)
        data = {
            "repo": repo,
            "agent_login": self.AGENT,
            "owner_login": self.OWNER,
            # The issue carries no agent label on purpose: the PR scan's label
            # check then does not wake the run, so the issue-reply scan decides.
            "issues": [{"number": self.ISSUE, "labels": list(issue_labels)}],
            "prs": [{"number": self.PR, "mergeable": "MERGEABLE",
                     "closingIssuesReferences": [{"number": self.ISSUE}]}],
            issue_key: {"labels": [{"name": name} for name in issue_labels]},
            comments_key: list(issue_comments),
            fields_key: list(issue_fields),
            pr_issue_comments: [],
            pr_review_comments: [],
            pr_reviews: [],
            "review_threads": {"data": {"repository": {"pullRequest": {"reviewThreads": {"nodes": []}}}}},
            "pr_checks_exit": pr_checks_exit or {},
        }
        with open(self.scenario_path, "w") as handle:
            json.dump(data, handle)

    def run_precheck(self, fail="", fail_jq=""):
        env = {
            "PATH": os.path.join(self.tmp.name, "bin") + os.pathsep + os.environ["PATH"],
            "PRECHECK_SCENARIO": self.scenario_path,
            "JQ": JQ,
            "FAKE_GH_FAIL": fail,
            "FAKE_GH_FAIL_JQ": fail_jq,
            "HOME": os.environ.get("HOME", ""),
        }
        return subprocess.run((BASH, PRECHECK, "--phases", "pr"),
                              env=env, capture_output=True, text=True)

    @staticmethod
    def comment(login, body, created_at):
        return {"user": {"login": login}, "body": body, "created_at": created_at}

    def fields(self, priority="Low", effort="Medium"):
        result = []
        if priority is not None:
            result.append({"issue_field_name": "Priority",
                           "single_select_option": {"name": priority}})
        if effort is not None:
            result.append({"issue_field_name": "Effort",
                           "single_select_option": {"name": effort}})
        return result

    def test_reported_pr_without_new_activity_needs_revalidation(self):
        self.scenario(issue_labels=("agent-done",), issue_fields=self.fields())
        result = self.run_precheck()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("needs its final report rechecked", result.stdout)

    def test_active_claim_with_newer_owner_comment_does_not_start_a_run(self):
        # #326: the PR scan skips the PR for the active claim, and the
        # issue-reply scan must leave the issue to the claiming run too, even
        # though the owner comment is newer than the last agent post.
        self.scenario(
            issue_comments=[
                self.comment(self.AGENT,
                            "<!-- agent-workflow:claim phase=pr flow=split run=r1 until=2999-01-01T00:00:00Z -->\nclaim",
                            "2026-12-07T06:00:00Z"),
                self.comment(self.AGENT, "<!-- agent-workflow -->\nreply", "2026-12-07T06:10:00Z"),
                self.comment(self.OWNER, "please continue", "2026-12-07T06:20:00Z"),
            ],
            issue_fields=self.fields(),
        )
        result = self.run_precheck()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("PR #%d skipped: issue #%d has an active claim" % (self.PR, self.ISSUE),
                      result.stdout)
        self.assertNotIn("work found", result.stdout)

    def test_unreadable_claim_starts_the_run(self):
        # A claim that cannot be read counts as no claim, so the issue-reply
        # scan still wakes the run for the newer owner comment. Only the claim
        # lookup fails (its filter is the only one that names
        # claim-withdrawn); the issue-reply scan reads the comments, so the
        # run starts for the owner reply, not for a generic read error. The
        # claim in the data is active, so a lookup that wrongly succeeded
        # would skip the issue instead.
        self.scenario(
            issue_comments=[
                self.comment(self.AGENT,
                            "<!-- agent-workflow:claim phase=pr flow=split run=r1 until=2999-01-01T00:00:00Z -->\nclaim",
                            "2026-12-07T06:00:00Z"),
                self.comment(self.AGENT, "<!-- agent-workflow -->\nreply", "2026-12-07T06:10:00Z"),
                self.comment(self.OWNER, "please continue", "2026-12-07T06:20:00Z"),
            ],
            issue_fields=self.fields(),
        )
        result = self.run_precheck(fail_jq="claim-withdrawn")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("issue #%d has a comment after the last agent comment" % self.ISSUE,
                      result.stdout)
        self.assertNotIn("has an active claim", result.stdout)
        self.assertNotIn("could not be read", result.stdout)

    def test_owner_comment_without_a_claim_starts_the_run(self):
        # The control case: with no claim, the newer owner comment wakes the
        # run, so the fix did not disable the issue-reply scan.
        self.scenario(
            issue_comments=[
                self.comment(self.AGENT, "<!-- agent-workflow -->\nreply", "2026-12-07T06:10:00Z"),
                self.comment(self.OWNER, "please continue", "2026-12-07T06:20:00Z"),
            ],
            issue_fields=self.fields(),
        )
        result = self.run_precheck()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("issue #%d has a comment after the last agent comment" % self.ISSUE,
                      result.stdout)


if __name__ == "__main__":
    unittest.main()
