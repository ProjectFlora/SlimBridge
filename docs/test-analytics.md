# Test Analytics (Codecov)

SlimBridge uploads CI test results to [Codecov Test Analytics](https://docs.codecov.com/docs/test-analytics), which surfaces test durations, failure history, and flaky-test signals across commits and branches. This document says which suite is uploaded, from where, and how to find the results. Tracked in issue #166.

## What is uploaded

| Suite | Job | Flag | Report source |
| --- | --- | --- | --- |
| Android Gradle JVM unit tests | `CI - android` → `CI platform placeholder` (`.github/workflows/ci-platform.yml`, android caller) | `android` | `android/slimbridge/build/test-results/testDebugUnitTest/TEST-*.xml`, the JUnit XML `./gradlew build` writes |

The upload uses `codecov/codecov-action` with `report_type: test_results`, pinned to a full commit SHA like every other action here. It points `files` at exactly the unit-test XML and sets `disable_search`, so nothing else in the workspace can be uploaded by accident. Only `testDebugUnitTest` is uploaded: `build` also runs `testReleaseUnitTest` for the same suite, and uploading both variants would duplicate every test in Codecov.

The `android-instrumented` (emulator), JavaScript, Swift, and shared conformance suites are not uploaded yet; they are follow-ups named in #166. When one is added, it gets its own flag so the suites stay separable in Codecov.

## Behavior when tests fail or credentials are missing

- The upload step runs even when the tests fail (`!cancelled()`), so a failed run still reports its available results to Codecov.
- The upload step never changes the job's conclusion (`fail_ci_if_error: false`): a failing test step keeps failing the job, and an upload that cannot happen — no `CODECOV_TOKEN`, a fork PR without secrets, a Codecov outage, or no XML because compilation failed — keeps the job green. Test exit status is unaffected by this document's wiring.

## Setting up the token

The repository has no `CODECOV_TOKEN` secret yet. Until one is set:

- The upload step runs but cannot authorize on runs that need a token, and the job stays green (`fail_ci_if_error: false`).
- To enable uploads: connect the repository to a Codecov account (org) at [codecov.io](https://codecov.io) with the GitHub App installed, copy the repository upload token, and set it as the `CODECOV_TOKEN` repository secret. `ci-android.yml` passes the secret by name to the reusable `CI platform placeholder` workflow; no other caller passes it.

## Finding the results

- **Tests tab**: the repository's Codecov page on codecov.io has a *Tests* tab with per-test durations, failure rates, and commit history. The default branch view shows `main`; other branches are selectable via the branch context.
- **PR comments**: when Test Analytics receives results for a pull request with a failed test, Codecov comments on the PR listing the failures (and known-flaky tests that failed again).
- **Upload logs**: each run's `CI - android` → placeholder job log shows the upload result ("Test Analytics" upload success, or the reason it was skipped).

Data is kept on Codecov servers for 60 days.