# CI runner retry

How SlimBridge's CI handles runs that failed only because GitHub never
assigned a hosted macOS runner, and how to read these failures.

## The failure

Hosted macOS arm64 runners are in short supply; GitHub's own note on the
affected jobs reads "Due to capacity constraints, jobs targeting macOS
arm64 runners may experience longer queue times." A job that no runner
picks up is cancelled by GitHub's scheduler, typically after about 15
minutes in the queue (the issue records 10-20 minute queues):

- the job's conclusion is `cancelled`, it never names a runner, and its
  annotation reads "The job was not acquired by Runner of type hosted even
  after multiple attempts"
- the run's conclusion is `failure`, so the lane shows red although no
  test or build ran: the job ran zero steps, so there are no logs
- the same commit passes on the other lanes, and `swift test` passes
  locally

This is capacity on GitHub's side, not a repository problem; the
measurements are in the comments of issue #271. GitHub says more capacity
is planned from January 2027, with public repositories roughly back to
normal over January and February (a plan, not a commitment).

## Runner acquisition retry

`.github/workflows/ci-runner-retry.yml` watches the four workflows whose
jobs need macOS runners — `CI - apple`, `CI - apple conformance`,
`CI - swift-syntax range`, and `CodeQL` — and re-runs the failed jobs of a
completed run through `scripts/ci_runner_retry.py` when the run failed only
this way. The mechanism is ported from ProjectFlora/NativeOIDC (its issue
#477 makes the same rules there); keep the two aligned.

The other workflows with macOS jobs are not watched, on purpose: `Docs`
(its jobs are not merge requirements, a decision recorded in `docs.yml`
itself), `Profile the Swift CodeQL build` (a manual `workflow_dispatch`
profiling run, which the script's push/pull_request event filter rejects
anyway), and the release workflows (never re-run automatically, as below).

The script retries a run only when all of these hold:

- the run's conclusion is `failure` and its event is `push`,
  `pull_request`, or `schedule` (SlimBridge also retries the scheduled
  CodeQL runs, #293: the weekly full scan is the backstop for the analyses
  a cancelled run left outstanding, and it must not silently lose a job to
  capacity either; this is the one point where the rules diverge from
  NativeOIDC's)
- the run is still the newest for its workflow, event, and branch: a
  superseded run is not retried
- the attempt is within the limit of two automatic retries per run: the
  first re-run is attempt 2, the second is attempt 3, and the failure of
  attempt 3 is left alone
- every job that was cancelled without a runner carries the "not
  acquired" annotation: a cancellation from concurrency or by hand does
  not count
- no other job failed or is still running: a real test or build failure
  in the same run blocks the retry, also when another job never got a
  runner

Right before the re-run request, the script reads the run once more to
confirm that it is still the newest and that its attempt, status, and
conclusion did not change while the jobs were inspected.

The retry re-runs the failed jobs in the same run — same commit, same
required checks — so the lane keeps the checks branch protection expects.
Release workflows are not watched, so a release run is never re-run
automatically; re-run it by hand if a job never got a runner.

## Reading the decision

Every run of the retry workflow writes its decision to the step summary
under "Runner acquisition retry": the run id, the attempt, the event and
commit, and the outcome ("re-running failed jobs", "no retry", or "would
re-run failed jobs (dry run)") with the reason. A red lane with zero-step
cancelled jobs is therefore explained there, without opening the other
runs.

By hand, the failure is recognisable without logs:

    gh run view {run id}          # the job shows as cancelled, with 0 steps
    gh api repos/ProjectFlora/SlimBridge/check-runs/{job id}/annotations

To dry-run the script against any completed run:

    python3 scripts/ci_runner_retry.py --repo ProjectFlora/SlimBridge --run-id {run id} --dry-run

## Manual fallback

When no automatic retry happened — a real failure shared the run, or the
two automatic retries were used — re-run the failed jobs by hand once a
runner is likely free:

    gh run rerun {run id} --failed

## Review

The two-retry limit is a stopgap for GitHub's capacity shortage. Review
this mechanism at the end of February 2027, once GitHub's planned macOS
capacity has landed, and remove it if the failures no longer occur
(issue #271).
