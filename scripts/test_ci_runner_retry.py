import io
import unittest
from contextlib import redirect_stdout
from unittest import mock

from ci_runner_retry import decide, main, newest_run_id

# Job and annotation shapes from real SlimBridge CI runs: 50926158908
# (CI - apple on main: "apple / apple" cancelled without a runner while
# "apple-minimum / apple" passed) and the PR #270 runs 51466363081 /
# 51466362854, where both Apple jobs were cancelled within seconds of
# midnight UTC.
NOT_ACQUIRED = [
    "The job was not acquired by Runner of type hosted even after multiple attempts",
    "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times.",
]
SUPERSEDED = ["Canceling since a higher priority waiting request for ci-apple-refs/heads/main exists"]


def run(**overrides):
    base = {"id": 100, "event": "push", "conclusion": "failure", "run_attempt": 1}
    base.update(overrides)
    return base


def job(job_id, name, conclusion, runner="GitHub Actions 1"):
    return {"id": job_id, "name": name, "conclusion": conclusion, "status": "completed", "runner_name": runner}


def stuck_apple_run():
    # The shape of run 50926158908 ("CI - apple" on main): one job never
    # got a runner, the other passed.
    jobs = [
        job(1, "apple / apple", "cancelled", runner=""),
        job(2, "apple-minimum / apple", "success"),
    ]
    return jobs, {1: NOT_ACQUIRED}


def stuck_codeql_run():
    # The shape of a CodeQL run whose Swift analysis never got a runner:
    # the language selector passed, the other analyses ran or were skipped.
    jobs = [
        job(1, "Select affected languages", "success"),
        job(2, "Analyze (actions)", "skipped", runner=None),
        job(3, "Analyze (swift)", "cancelled", runner=""),
        job(4, "Analyze (python)", "success"),
    ]
    return jobs, {3: NOT_ACQUIRED}


class DecideTests(unittest.TestCase):
    def test_retries_when_only_a_runner_was_not_acquired(self):
        jobs, annotations = stuck_apple_run()
        retry, reason = decide(run(), jobs, annotations, newest_run_id=100)
        self.assertTrue(retry)
        self.assertIn("apple / apple", reason)

    def test_retries_pull_request_runs(self):
        jobs, annotations = stuck_apple_run()
        self.assertTrue(decide(run(event="pull_request"), jobs, annotations, 100)[0])

    def test_retries_a_codeql_run_whose_swift_analysis_never_got_a_runner(self):
        jobs, annotations = stuck_codeql_run()
        retry, reason = decide(run(), jobs, annotations, 100)
        self.assertTrue(retry)
        self.assertIn("Analyze (swift)", reason)

    def test_retries_when_several_legs_were_not_acquired(self):
        jobs, annotations = stuck_apple_run()
        jobs[1] = job(2, "apple-minimum / apple", "cancelled", runner=None)
        annotations[2] = NOT_ACQUIRED
        retry, reason = decide(run(), jobs, annotations, 100)
        self.assertTrue(retry)
        self.assertIn("apple-minimum / apple", reason)

    def test_keeps_a_real_failure_visible(self):
        jobs, annotations = stuck_apple_run()
        jobs[1] = job(2, "apple-minimum / apple", "failure")
        retry, reason = decide(run(), jobs, annotations, 100)
        self.assertFalse(retry)
        self.assertIn("apple-minimum / apple (failure)", reason)

    def test_skips_a_superseded_run(self):
        jobs, annotations = stuck_apple_run()
        retry, reason = decide(run(), jobs, annotations, newest_run_id=101)
        self.assertFalse(retry)
        self.assertIn("superseded by run 101", reason)

    def test_skips_a_concurrency_cancellation(self):
        jobs, _ = stuck_apple_run()
        self.assertFalse(decide(run(), jobs, {1: SUPERSEDED}, 100)[0])

    def test_skips_a_cancellation_without_annotation(self):
        jobs, _ = stuck_apple_run()
        self.assertFalse(decide(run(), jobs, {}, 100)[0])

    def test_skips_a_job_cancelled_after_its_runner_started(self):
        jobs, annotations = stuck_apple_run()
        jobs[0] = job(1, "apple / apple", "cancelled", runner="GitHub Actions 9")
        self.assertFalse(decide(run(), jobs, annotations, 100)[0])

    def test_retries_the_second_attempt(self):
        # Attempt 2 failed the same way: the second automatic retry is
        # still allowed.
        jobs, annotations = stuck_apple_run()
        retry, reason = decide(run(run_attempt=2), jobs, annotations, 100)
        self.assertTrue(retry)
        self.assertIn("apple / apple", reason)

    def test_refuses_beyond_the_second_attempt(self):
        jobs, annotations = stuck_apple_run()
        retry, reason = decide(run(run_attempt=3), jobs, annotations, 100)
        self.assertFalse(retry)
        self.assertIn("beyond the 2 automatic retries", reason)

    def test_skips_runs_that_did_not_fail(self):
        jobs, annotations = stuck_apple_run()
        for conclusion in ("cancelled", "success", None):
            with self.subTest(conclusion=conclusion):
                self.assertFalse(decide(run(conclusion=conclusion), jobs, annotations, 100)[0])

    def test_retries_a_scheduled_codeql_run(self):
        # The weekly CodeQL full scan is the backstop for the analyses a
        # cancelled run left outstanding (#293): losing its Swift job to
        # runner capacity is retried like on a push.
        jobs, annotations = stuck_codeql_run()
        retry, reason = decide(run(event="schedule"), jobs, annotations, 100)
        self.assertTrue(retry)
        self.assertIn("Analyze (swift)", reason)

    def test_skips_other_events(self):
        jobs, annotations = stuck_apple_run()
        for event in ("workflow_dispatch", "pull_request_target"):
            with self.subTest(event=event):
                self.assertFalse(decide(run(event=event), jobs, annotations, 100)[0])

    def test_skips_when_supersession_is_unknown(self):
        jobs, annotations = stuck_apple_run()
        retry, reason = decide(run(), jobs, annotations, newest_run_id=None)
        self.assertFalse(retry)
        self.assertIn("could not establish", reason)

    def test_no_aggregate_job_is_ignored(self):
        # SlimBridge's watched workflows have no result-collecting aggregate
        # jobs (AGGREGATE_JOBS is empty): a failed job always blocks the
        # retry, whatever its name.
        jobs, annotations = stuck_apple_run()
        jobs.append(job(3, "CI result", "failure"))
        retry, reason = decide(run(), jobs, annotations, 100)
        self.assertFalse(retry)
        self.assertIn("CI result (failure)", reason)


REPO = "owner/repo"
OWN = {"id": 1, "full_name": "owner/repo"}


def listed_run(run_id, run_number, head_repo):
    return {"id": run_id, "run_number": run_number, "head_repository": head_repo}


def fork(n):
    return {"id": 1000 + n, "full_name": f"fork{n}/repo"}


class FakeApi:
    """Answers the gh api paths ci_runner_retry.py reads, and records posts.

    runs: the successive answers for the inspected run (the last one
    repeats); pages: the pages of the run list, newest first.
    """

    def __init__(self, runs, pages, jobs=None, annotations=None):
        self.runs = list(runs)
        self.pages = pages
        self.jobs = jobs if jobs is not None else stuck_apple_run()[0]
        self.annotations = annotations if annotations is not None else stuck_apple_run()[1]
        self.calls = []

    def __call__(self, path, method="GET"):
        self.calls.append((method, path))
        if method == "POST":
            return None
        if "/workflows/" in path:
            page = int(path.rsplit("page=", 1)[1])
            return {"workflow_runs": self.pages[page - 1] if page <= len(self.pages) else []}
        if "/attempts/" in path:
            return {"jobs": self.jobs}
        if "/check-runs/" in path:
            job_id = int(path.split("/check-runs/")[1].split("/")[0])
            return [{"message": m} for m in self.annotations.get(job_id, [])]
        return self.runs.pop(0) if len(self.runs) > 1 else self.runs[0]

    def posts(self):
        return [path for method, path in self.calls if method == "POST"]


def api_run(**overrides):
    base = {
        "id": 100, "run_number": 50, "event": "pull_request", "conclusion": "failure",
        "status": "completed", "run_attempt": 1, "workflow_id": 7,
        "head_branch": "main", "head_repository": OWN, "head_sha": "abc1234",
    }
    base.update(overrides)
    return base


def run_main(api, *extra):
    with redirect_stdout(io.StringIO()) as out, mock.patch.dict("os.environ", {"GITHUB_STEP_SUMMARY": ""}):
        main(["--repo", REPO, "--run-id", "100", *extra], api=api)
    return out.getvalue()


class NewestRunTests(unittest.TestCase):
    def test_reads_past_a_first_page_of_other_forks(self):
        # A newer run from the same head repository sits on page 2, behind
        # a full page of newer runs from forks with the same branch name.
        pages = [
            [listed_run(300 - n, 200 - n, fork(n)) for n in range(100)],
            [listed_run(150, 60, OWN), listed_run(100, 50, OWN)],
        ]
        api = FakeApi([api_run()], pages)
        self.assertEqual(newest_run_id(REPO, api_run(), api), 150)
        output = run_main(api)
        self.assertIn("superseded by run 150", output)
        self.assertEqual(api.posts(), [])

    def test_finds_the_run_itself_after_other_forks(self):
        pages = [
            [listed_run(300 - n, 200 - n, fork(n)) for n in range(100)],
            [listed_run(100, 50, OWN), listed_run(90, 40, OWN)],
        ]
        self.assertEqual(newest_run_id(REPO, api_run(), FakeApi([api_run()], pages)), 100)

    def test_unknown_when_the_run_is_not_listed(self):
        pages = [[listed_run(300 - n, 200 - n, fork(n)) for n in range(100)], []]
        api = FakeApi([api_run()], pages)
        self.assertIsNone(newest_run_id(REPO, api_run(), api))
        self.assertIn("could not establish", run_main(api))
        self.assertEqual(api.posts(), [])


class MainTests(unittest.TestCase):
    def test_reruns_a_run_that_only_lacked_a_runner(self):
        api = FakeApi([api_run()], [[listed_run(100, 50, OWN)]])
        self.assertIn("re-running failed jobs", run_main(api))
        self.assertEqual(api.posts(), [f"repos/{REPO}/actions/runs/100/rerun-failed-jobs"])
        self.assertIn(("GET", f"repos/{REPO}/actions/runs/100/attempts/1/jobs?per_page=100"), api.calls)

    def test_dry_run_posts_nothing(self):
        api = FakeApi([api_run()], [[listed_run(100, 50, OWN)]])
        self.assertIn("would re-run failed jobs (dry run)", run_main(api, "--dry-run"))
        self.assertEqual(api.posts(), [])

    def test_skips_when_the_attempt_changes_before_the_rerun(self):
        # A maintainer re-ran the run while attempt 1 was being inspected.
        api = FakeApi(
            [api_run(), api_run(run_attempt=2, status="in_progress", conclusion=None)],
            [[listed_run(100, 50, OWN)]],
        )
        output = run_main(api)
        self.assertIn("no retry", output)
        self.assertIn("run moved to attempt 2 after attempt 1 was inspected", output)
        self.assertEqual(api.posts(), [])

    def test_skips_when_the_attempt_changes_during_the_final_lookup(self):
        # A manual attempt 2 starts and fails while the paginated lookup in
        # the recheck runs. Its run ID is unchanged, so only the run read
        # after that lookup can see it.
        pages = [[listed_run(100, 50, OWN)]]
        api = FakeApi([api_run()], pages)
        original = api.__call__

        def call(path, method="GET"):
            if "/workflows/" in path and any("/workflows/" in p for _, p in api.calls):
                api.runs = [api_run(run_attempt=2)]
            return original(path, method)

        output = run_main(call)
        self.assertIn("run moved to attempt 2 after attempt 1 was inspected", output)
        self.assertEqual(api.posts(), [])

    def test_skips_when_a_newer_run_starts_before_the_rerun(self):
        pages = [[listed_run(100, 50, OWN)]]
        api = FakeApi([api_run()], pages)
        original = api.__call__

        def call(path, method="GET"):
            # The newer run appears after the first supersession lookup.
            if "/workflows/" in path and any("/workflows/" in p for _, p in api.calls):
                pages[0] = [listed_run(150, 60, OWN), listed_run(100, 50, OWN)]
            return original(path, method)

        output = run_main(call)
        self.assertIn("but superseded by run 150", output)
        self.assertEqual(api.posts(), [])


if __name__ == "__main__":
    unittest.main()
