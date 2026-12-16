# Coverage reporting

SlimBridge reports test coverage in two ways from one coverage run per suite:

- **The changed-line table** (#151): `scripts/diff_coverage.py` combines the suite's LCOV report with the PR diff into a Markdown table of coverage on the changed lines. It is posted as one PR comment that re-runs update in place, and it is always in the job summary. It needs no external service, no token, and no baseline. This is the standard PR coverage summary, decided in ProjectFlora/NativeOIDC#414.
- **Codecov** (#186): the same LCOV report is uploaded to [Codecov](https://codecov.io), which adds the `main` baseline, history, per-flag totals, the `codecov/project` and `codecov/patch` status checks, and coverage annotations on the PR diff. Coverage there is informational: no status fails a PR, and there are no merge thresholds.

Test results (JUnit XML) go to Codecov Test Analytics, which is a separate integration: see [test-analytics.md](test-analytics.md).

## What is uploaded

| Flag | Source | Job | Report |
| --- | --- | --- | --- |
| `js` | `npm run test:coverage` (c8 over `node --test`) | `CI - js` → `js coverage` (`.github/workflows/ci-js.yml`) | `js/coverage/lcov.info` |
| `apple` | Not uploaded yet | — | — |
| `android` | Not uploaded yet | — | — |
| `windows` | Not uploaded yet | — | — |
| `linux` | Not uploaded yet | — | — |

The `js coverage` job runs on pull requests and on pushes to `main`, for the paths in `ci-js.yml`'s filters. It runs the suite once. The upload and the changed-line table both read that one `lcov.info`, and only pull requests get the PR comment.

c8 runs in `js/` and writes paths relative to it (`SF:src/bridge.ts`). The `fixes` in [`codecov.yml`](../codecov.yml) map `src/` and `scripts/` to `js/src/` and `js/scripts/`, so Codecov shows repository paths. `diff_coverage.py` does the same mapping on its side.

## Flags and path-filtered runs

`codecov.yml` defines one flag per platform: `js`, `apple`, `android`, `windows`, and `linux`. Each flag covers its own directory and has `carryforward: true`.

Each CI workflow runs only for its own paths, so a commit uploads only the flags whose workflows ran:

- **A flag with no upload on a commit is carried forward**: Codecov reuses that flag's last report from the parent commit. A single-platform PR therefore changes only its own flag. The other platforms keep their earlier numbers and are not shown as uncovered or dropped. Codecov marks carried-forward flags as such in its UI.
- **A commit with no coverage upload at all** (for example a docs-only PR, or an Android-only PR before Android uploads coverage) gets no Codecov coverage report and no coverage statuses. The changed-line table is also absent, because the `js coverage` job does not run. Nothing is misreported, because nothing is reported.
- **Only `js` uploads today.** The other flags exist so that each adapter only adds an upload step (see "Onboarding an adapter").

## Comments, statuses, and annotations

- **No duplicated per-file detail**: the `<!-- slimbridge-diff-coverage -->` table is the per-file changed-line report. Codecov's comment uses `layout: "condensed_header, condensed_footer"`: only the project and patch totals against the base commit, without Codecov's files table.
- **Why Codecov's comment is not off**: the same Codecov comment carries the Test Analytics failed-test report ([test-analytics.md](test-analytics.md)). On #191, a temporary failing Android unit test got no Codecov comment with `comment: false`, and got the failed-test comment once `comment: false` was removed and with the condensed layout. Do not set `comment: false` while Test Analytics is in use.
- **When CI fails**: Codecov holds its coverage statuses and coverage section until CI passes (`require_ci_to_pass`), but it still posts the failed-test report.
- **Statuses**: `codecov/project` and `codecov/patch` are `informational: true`. They show the numbers but always pass.
- **Forks and unavailable uploads**: the changed-line table always goes to the job summary. On same-repository PRs it is also the PR comment, whether or not the Codecov upload worked. Fork PRs get a read-only GitHub token, so they rely on the summary (and on Codecov, which accepts their tokenless upload).

## Security and failure behavior

- **Pinned action**: `codecov/codecov-action` is pinned to a full commit SHA, like every action here (`scripts/check-action-pinning.rb`).
- **Explicit files**: `files: js/coverage/lcov.info` with `disable_search: true` and `plugins: noop`. The uploader sends that report and nothing else from the workspace (not `coverage-run.log`, for example), and it does not run its gcov, xcode, or coverage.py plugins to generate extra reports.
- **Token only in trusted contexts**: `CODECOV_TOKEN` is an organization secret. The upload step passes it only for pushes to `main` and same-repository PRs. Fork PRs upload tokenless, which Codecov accepts for public repositories ([test-analytics.md](test-analytics.md)). The workflow runs on `pull_request`, never `pull_request_target`, so fork code never runs with secrets.
- **Test failures fail the job**: the upload runs only after the test step succeeds, so a failing test fails the job and uploads no partial report.
- **Upload failures are visible but not blocking**: the upload step sets `fail_ci_if_error: true` with `continue-on-error: true`. When it fails, the job stays green, and a `Codecov upload failed` warning annotation plus a job-summary line point to the step log.
- **What leaves GitHub**: the LCOV report (file paths and per-line hit counts). Codecov reads source lines from the repository through its GitHub App to render them. The repository is public.

## Onboarding an adapter

To add another platform's coverage, change only that platform's job. Every adapter follows the same steps:

1. Produce a coverage report in the platform job that already runs its tests, from the same test run. Do not add a second run. Codecov accepts LCOV, Cobertura, and JaCoCo XML, among others.
2. Make the report's paths repository-relative (`apple/...`, `android/...`) or absolute in the checkout. Do not emit bare `src/...` or `scripts/...` paths: the `js` fixes in `codecov.yml` would rewrite them into `js/`. If a tool emits package-relative paths, add a precise `fixes` entry for that tool.
3. Add an upload step after the test step, copying the `js` one: `files` pointing at exactly the report, `disable_search: true`, the platform's `flags`, the same `token` expression, `plugins: noop`, `fail_ci_if_error: true` with `continue-on-error: true`, and the warning step after it. If the job is in the reusable `ci-platform.yml`, the caller passes `CODECOV_TOKEN` by name, as `ci-android.yml` already does.
4. Check the first PR's Codecov report: the files resolve to the platform's directory, and the flag shows its own totals while the other flags are carried forward.
5. Update the table in "What is uploaded" above. If the changed-line table should cover the platform too, extend `scripts/diff_coverage.py` in the same PR (it reads LCOV only).

Per platform:

| Flag | Where the tests run today | Suggested tool and report | Path notes |
| --- | --- | --- | --- |
| `apple` | `ci-platform.yml` apple caller: `swift test --skip ConformanceTests` on macOS | `swift test --enable-code-coverage`, then `xcrun llvm-cov export -format=lcov` with the test bundle and `.build/debug/codecov/default.profdata`, and `-ignore-filename-regex` to drop `.build/` and test sources | Absolute paths in the checkout; Codecov maps them |
| `android` | `ci-platform.yml` android caller: `./gradlew build` runs `testDebugUnitTest` | Kover (or JaCoCo) XML report from `testDebugUnitTest` only, not the release variant | JaCoCo XML uses package-relative paths: add a `fixes` entry to `android/slimbridge/src/main/...` |
| `windows` | No test project yet (`windows/dotnet/src/SlimBridge.Core` only) | Once a test project exists: coverlet (`dotnet test --collect:"XPlat Code Coverage"`), Cobertura or LCOV output, on `windows-latest` | Cobertura carries source roots; check them on the first upload |
| `linux` | No adapter code yet (`linux/shim/` only) | Decided with the adapter's language: LCOV from that toolchain's coverage tool | As above |

**`android` is already a flag name on Codecov.** The Android Test Analytics upload in `ci-platform.yml` (`report_type: test_results`) uses `flags: android`, so Codecov lists `android` as a flag before any Android coverage exists. Its API reports the flag at 0.0% with no coverage data. On #186, no page of the Codecov UI showed Android as uncovered, and the repository total is the `js` total. The Flags page counts `android` among the configured flags. Its per-flag table stays hidden while Flag analytics is off, so the `android` row there was not checked.

- If Flag analytics is turned on, check whether the Flags table shows an `android` row at 0%. If it does, it misrepresents Android coverage until Android uploads coverage.
- When Android coverage is onboarded (#188), the coverage upload and the test-results upload would both use `android`. Decide in that PR whether to rename the test-results flag (for example `android-tests`) so that the two stay apart on Codecov. A rename also changes the flag that Test Analytics filters by.

## Measured CI overhead

Measured on #191, the PR that added the upload:

| What | Time |
| --- | --- |
| `Upload the js coverage to Codecov` step | 2 s ([run 49795610117](https://github.com/ProjectFlora/SlimBridge/actions/runs/49795610117)) |
| `js coverage` job, with the upload | 101–107 s over the 4 successful runs of #191 |
| `js coverage` job, before #186 | median 103 s (96–108 s) over the 8 latest successful PR runs |

The upload adds about 2 s per run, which is within the job's normal variation. The other new cost is that `js coverage` now also runs on pushes to `main` that match `ci-js.yml`'s paths: about 105 s of runner time per such push, running in parallel with the existing `placeholder / js` job, so the workflow's wall-clock time does not grow.

## After merging #186: baseline and patch-coverage check

Codecov compares a PR with the coverage of its base commit, so patch coverage needs a report on `main` first. That can exist only after the upload step merges. ProjectFlora/NativeOIDC#416 showed this: with no baseline, Codecov posted no diff coverage. Issue #186 stays open until these checks are done:

1. **Baseline**: after the merge, the `CI - js` run for the merge commit on `main` uploads the `js` flag with the token. Check that the run's upload step succeeded and that Codecov shows the commit on `main` with `js` totals and `js/src/...` paths.
2. **Sample PR**: on the next PR that changes `js/src/`, compare Codecov's `codecov/patch` result and diff annotations with the changed-line table:
   - Expect the same changed files.
   - The counts can differ: `diff_coverage.py` scores only lines that can carry an instruction (`executable_lines`), while Codecov scores every line c8 marks.
   - Record the comparison on #186.
3. **Comments**: check that the PR has the changed-line comment, and that Codecov's comment shows only the condensed header and footer (no files table).
4. **Missing base**: a `main` commit without a `js` upload (a push outside `ci-js.yml`'s paths) has no report of its own. Check that Codecov uses the nearest ancestor with a report for a PR based on such a commit, and note it on #186 if it does not.
