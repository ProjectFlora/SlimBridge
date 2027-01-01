#!/usr/bin/env python3
"""Re-run a CI run when it failed only because no runner was acquired.

GitHub cancels a job that no hosted runner picks up within about 15
minutes, with the annotation NOT_ACQUIRED below. The run then fails
although nothing was tested. This script decides whether a completed run
of a watched workflow failed only that way and, if so, re-runs its failed
jobs in the same run (same commit, same required checks), at most twice
per run. Runs of the `push`, `pull_request`, and `schedule` events are
considered: a scheduled CodeQL run is the weekly full-scan backstop for
the analyses a cancelled run left outstanding (#293), so losing its job to
a capacity failure must not go unretried either. The rule, the measurements
behind it, and how to read these failures are in docs/ci-runner-retry.md
("Runner acquisition retry").

  ci_runner_retry.py --repo OWNER/REPO --run-id ID [--dry-run]

It reads the run through `gh api` (GH_TOKEN), writes the decision to
stdout and GITHUB_STEP_SUMMARY, and posts `rerun-failed-jobs` only when
the decision is to retry and --dry-run is not given.
"""

import argparse
import json
import os
import subprocess
import sys
from urllib.parse import quote

NOT_ACQUIRED = "was not acquired by Runner"
# Jobs that only collect other jobs' results: they fail whenever a job they
# need was cancelled, so their failure says nothing on its own. The watched
# SlimBridge workflows (CI - apple, CI - apple conformance, CI - swift-syntax
# range, CodeQL) have no such job, so the set is empty; add a name here if one
# is ever introduced.
AGGREGATE_JOBS = frozenset()
# At most this many automatic retries per run: attempt 1 failing leads to
# attempt 2, attempt 2 failing leads to attempt 3, and the completion of
# attempt 3 is beyond the limit and left alone. The workflow's `if:` stops
# the retry job for attempt 3 as well; this check is the second guard.
MAX_RETRIES = 2
# The events whose runs are retried. A scheduled CodeQL run is the weekly
# full-scan backstop for the outstanding analyses (#293): a run cancelled by
# concurrency keeps its own recovery (the scan cannot be cancelled anymore),
# but one that loses a job to runner capacity is retried here, like a push.
EVENTS = frozenset({"push", "pull_request", "schedule"})


def not_acquired(job, annotations):
    """True when the job was cancelled before any runner took it, by GitHub's
    runner acquisition timeout (not by concurrency or by hand)."""
    return (
        job.get("conclusion") == "cancelled"
        and not job.get("runner_name")
        and any(NOT_ACQUIRED in message for message in annotations.get(job["id"], ()))
    )


def decide(run, jobs, annotations, newest_run_id):
    """Return (retry, reason) for a completed workflow run.

    run: the workflow run object; jobs: the jobs of its latest attempt;
    annotations: {job id: [annotation messages]} for cancelled jobs without
    a runner; newest_run_id: the newest run of the same workflow for the
    same event, head repository and head branch, or None when the lookup
    could not establish it.
    """
    if run.get("event") not in EVENTS:
        return False, f"event {run.get('event')!r} is not push, pull_request, or schedule"
    if run.get("conclusion") != "failure":
        return False, f"run concluded {run.get('conclusion')!r}, not 'failure'"
    attempt = run.get("run_attempt")
    if attempt is None or attempt > MAX_RETRIES:
        return False, f"attempt {attempt} is beyond the {MAX_RETRIES} automatic retries per run"
    if newest_run_id is None:
        return False, "could not establish whether a newer run supersedes this one"
    if newest_run_id != run["id"]:
        return False, f"superseded by run {newest_run_id}"
    stuck = [job for job in jobs if not_acquired(job, annotations)]
    if not stuck:
        return False, "no job was cancelled for lack of a runner"
    stuck_ids = {job["id"] for job in stuck}
    others = [
        job for job in jobs
        if job["id"] not in stuck_ids
        and job.get("conclusion") not in ("success", "skipped")
        and job["name"] not in AGGREGATE_JOBS
    ]
    if others:
        listed = ", ".join(f"{job['name']} ({job.get('conclusion') or job.get('status')})" for job in others)
        return False, f"other jobs did not pass: {listed}"
    listed = ", ".join(job["name"] for job in stuck)
    return True, f"no runner acquired for: {listed}"


def gh_api(path, method="GET"):
    out = subprocess.run(
        ["gh", "api", "--method", method, path],
        check=True, capture_output=True, text=True, encoding="utf-8",
    ).stdout
    return json.loads(out) if out.strip() else None


RUNS_PER_PAGE = 100
# Runs of one branch and event older than this many pages are not looked
# up; a run that is not found within them is not retried.
MAX_RUN_PAGES = 10


def newest_run_id(repo, run, api):
    """The newest run of the same workflow, event, head repository and branch.

    The API filters by event and branch only, and lists runs newest first,
    so pages are read until the run itself appears: every run listed before
    it is newer. Runs from other head repositories (forks with the same
    branch name) are ignored. Returns None when the run is not found, so
    that a run whose supersession cannot be established is not retried.
    """
    head_repo = (run.get("head_repository") or {}).get("id")
    newest = None
    for page in range(1, MAX_RUN_PAGES + 1):
        runs = api(
            f"repos/{repo}/actions/workflows/{run['workflow_id']}/runs"
            f"?event={quote(run['event'], safe='')}&branch={quote(run['head_branch'], safe='')}"
            f"&per_page={RUNS_PER_PAGE}&page={page}"
        )["workflow_runs"]
        for listed in runs:
            if (listed.get("head_repository") or {}).get("id") == head_repo and (
                newest is None or listed["run_number"] > newest["run_number"]
            ):
                newest = listed
            if listed["id"] == run["id"]:
                return newest["id"]
        if len(runs) < RUNS_PER_PAGE:
            break
    return None


def inspect(repo, run_id, api):
    """Read a run, the jobs of its current attempt, and decide on it."""
    run = api(f"repos/{repo}/actions/runs/{run_id}")
    attempt = run.get("run_attempt")
    jobs = api(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100")["jobs"]
    annotations = {
        job["id"]: [a.get("message", "") for a in api(f"repos/{repo}/check-runs/{job['id']}/annotations")]
        for job in jobs
        if job.get("conclusion") == "cancelled" and not job.get("runner_name")
    }
    return run, decide(run, jobs, annotations, newest_run_id(repo, run, api))


def recheck(repo, inspected, api):
    """Return (still_valid, reason) right before the re-run request.

    A maintainer may start or finish a re-run, or a newer run may start,
    while the jobs and annotations are read. The re-run endpoint takes only
    the run ID, so the run must still be the completed, failed attempt that
    was inspected, and still the newest run. The paginated lookup may take
    several requests, so the run itself is read after it, as the last read
    before the re-run request.
    """
    newest = newest_run_id(repo, inspected, api)
    if newest is None:
        return False, "could not establish whether a newer run supersedes this one"
    if newest != inspected["id"]:
        return False, f"superseded by run {newest}"
    run = api(f"repos/{repo}/actions/runs/{inspected['id']}")
    if run.get("run_attempt") != inspected.get("run_attempt"):
        return False, f"run moved to attempt {run.get('run_attempt')} after attempt {inspected.get('run_attempt')} was inspected"
    if run.get("status") != "completed" or run.get("conclusion") != "failure":
        return False, f"run is now {run.get('status')}/{run.get('conclusion')}, not completed/failure"
    return True, ""


def main(argv, api=gh_api):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--run-id", required=True, type=int)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)

    run, (retry, reason) = inspect(args.repo, args.run_id, api)
    if retry and not args.dry_run:
        still_valid, why = recheck(args.repo, run, api)
        if not still_valid:
            retry, reason = False, f"{reason}, but {why}"

    action = "re-running failed jobs" if retry else "no retry"
    if retry and args.dry_run:
        action = "would re-run failed jobs (dry run)"
    line = f"Run {run['id']} attempt {run.get('run_attempt')} ({run.get('event')}, {run.get('head_sha', '')[:7]}): {action}: {reason}"
    print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(f"### Runner acquisition retry\n\n[Run {run['id']}]({run.get('html_url', '')}): {action}: {reason}\n")
    if retry and not args.dry_run:
        api(f"repos/{args.repo}/actions/runs/{run['id']}/rerun-failed-jobs", method="POST")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
