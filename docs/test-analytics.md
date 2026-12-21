# Test Analytics (Codecov)

SlimBridge uploads CI test results to [Codecov Test Analytics](https://docs.codecov.com/docs/test-analytics), which surfaces test durations, failure history, and flaky-test signals across commits and branches. This document says which suite is uploaded, from where, and how to find the results. Tracked in issue #166.

## What is uploaded

| Suite | Job | Flag | Report source |
| --- | --- | --- | --- |
| Android Gradle JVM unit tests | `CI - android` → `CI platform placeholder` (`.github/workflows/ci-platform.yml`, android caller) | `android` | `android/slimbridge/build/test-results/testDebugUnitTest/TEST-*.xml`, the JUnit XML `./gradlew build` writes |

The upload uses `codecov/codecov-action` with `report_type: test_results`, pinned to a full commit SHA like every other action here. It points `files` at exactly the unit-test XML and sets `disable_search`, so nothing else in the workspace can be uploaded by accident. Only `testDebugUnitTest` is uploaded: `build` also runs `testReleaseUnitTest` for the same suite, and uploading both variants would duplicate every test in Codecov.

The `android-instrumented` (emulator), JavaScript, Swift, and shared conformance suites are not uploaded yet; they are follow-ups named in #166. When one is added, it gets its own flag so the suites stay separable in Codecov.

Since #188 the `android` flag also carries the coverage upload from the same job: the flag is deliberately shared between the two uploads (the decision is recorded in [coverage.md](coverage.md)).

## Behavior when tests fail or the upload cannot happen

- The upload step runs even when the tests fail (`!cancelled()`), so a failed run still reports its available results to Codecov.
- The upload step never changes the job's conclusion (`fail_ci_if_error: false` and `continue-on-error: true`): a failing test step keeps failing the job, and an upload that cannot happen — no `CODECOV_TOKEN` on a main-branch upload, a Codecov outage, or no XML because compilation failed — keeps the job green. `continue-on-error` also covers the action's own setup steps, which run before the upload reads `fail_ci_if_error` and exit 1 when a required tool is missing. Test exit status is unaffected by this document's wiring.

## Tokenless uploads and `CODECOV_TOKEN`

Uploads already work without any secret on pull requests, including fork PRs: this repository is public, and Codecov accepts tokenless uploads for commits on unprotected branch names — which is what PR builds report — and codecov-action gives fork PRs an unprotected name automatically. Verified on #167 and #169: with no `CODECOV_TOKEN` set, the upload was accepted ("Upload queued for processing complete") and Codecov processed the results, including the failed-test report on #169.

The runs that need a token are the uploads for commits on the protected `main` branch (pushes after a merge): Codecov requires a token there for public repositories unless the Codecov organization disables token authentication for public repositories. `CODECOV_TOKEN` is set as a ProjectFlora organization secret. `ci-android.yml` passes it by name to the reusable `CI platform placeholder` workflow, and the `js coverage` job in `ci-js.yml` uses it for the coverage upload ([coverage.md](coverage.md)). If the secret is missing or rejected, the test-results upload fails softly and the job stays green (`fail_ci_if_error: false`, and `continue-on-error: true` on the step).

## Finding the results

- **Tests tab**: the repository's Codecov page on codecov.io has a *Tests* tab with per-test durations, failure rates, and commit history. The default branch view shows `main`; other branches are selectable via the branch context.
- **PR comments**: when Test Analytics receives results for a pull request with a failed test, Codecov comments on the PR listing the failures (and known-flaky tests that failed again). This is the same Codecov comment that coverage uses, so `codecov.yml` must not set `comment: false` ([coverage.md](coverage.md)).
- **Upload logs**: each run's `CI - android` → placeholder job log shows the upload result ("Test Analytics" upload success, or the reason it was skipped).

Data is kept on Codecov servers for 60 days.
