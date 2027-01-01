# Coverage reporting

SlimBridge reports test coverage in two ways from one coverage run per suite:

- **Codecov** (#186): the LCOV report is uploaded to [Codecov](https://codecov.io), which adds the `main` baseline, history, per-flag and per-component totals, the `codecov/project` and `codecov/patch` status checks, and coverage annotations on the PR diff. Codecov's PR comment is the standard PR coverage report (#206, following ProjectFlora/NativeOIDC#455): it carries the changed-line (diff) and per-file detail, plus the per-flag and per-component impact. The `codecov/project` and `codecov/patch` statuses enforce the thresholds in [`codecov.yml`](../codecov.yml) (see [Coverage policy](#coverage-policy)): they fail a PR that drops coverage beyond them, but they are not required checks, so a red status is visible and does not block a merge.
- **The changed-line table** (#151): `scripts/diff_coverage.py` combines the suite's LCOV report with the PR diff into a Markdown table of coverage on the changed lines. It is in the job summary only, as the fallback for fork PRs and Codecov outages (#206). It needs no external service, no token, and no baseline.

Test results (JUnit XML) go to Codecov Test Analytics, which is a separate integration: see [test-analytics.md](test-analytics.md).

## What is uploaded

| Flag | Source | Job | Report |
| --- | --- | --- | --- |
| `js` | `npm run test:coverage` (c8 over `node --test`) | `CI - js` → `js coverage` (`.github/workflows/ci-js.yml`) | `js/coverage/lcov.info` |
| `apple` | `swift test --enable-code-coverage` + `xcrun llvm-cov export` (#187) | `CI - apple` → `apple` (`.github/workflows/ci-apple.yml`, shared job in `.github/workflows/ci-platform.yml`, xcode-27 lane) | `apple/coverage/lcov.info` |
| `android` | Kover over the existing Gradle unit-test run (#188) | `CI - android` → `placeholder` (`.github/workflows/ci-android.yml`, shared job in `.github/workflows/ci-platform.yml`, android caller with the `coverage` input) | `android/slimbridge/build/reports/kover/xml/report-debug.xml` |
| `windows` | coverlet over the three `dotnet test` runs (#189) | `CI - windows` → `placeholder` (`.github/workflows/ci-windows.yml`, shared job in `.github/workflows/ci-platform.yml`, windows caller with the `coverage` input) | `windows/coverage/lcov-core.info`, `windows/coverage/lcov-webview2.info`, `windows/coverage/lcov-winui.info` |
| `linux` | gcov over the existing `meson test` runs, exported with gcovr (#190) | `CI - linux` → `placeholder` (`.github/workflows/ci-linux.yml`, shared job in `.github/workflows/ci-platform.yml`, linux caller with the `coverage` input) | `linux/coverage/lcov-webkitgtk-6.0.info`, `linux/coverage/lcov-webkit2gtk-4.1.info` |

The `js coverage` job runs on pull requests and on pushes to `main`, for the paths in `ci-js.yml`'s filters. It runs the suite once. The upload and the changed-line table both read that one `lcov.info`; the table is produced on pull requests only, because it needs the PR diff.

The apple upload runs inside the `apple` job of `CI - apple` (#187): the same test run the job performs is instrumented with `--enable-code-coverage`, exported to `apple/coverage/lcov.info`, and uploaded with the `apple` flag. A `coverage` input on `ci-platform.yml` gates it; only the xcode-27 lane sets it, so the Xcode matrix does not duplicate the flag and `apple-minimum` stays a plain build-and-test run. Apple gets no changed-line table: the table's line classifier is a TypeScript parser (`scripts/code_lines.mjs`), and extending it to Swift is left open (see "Onboarding an adapter").

The android upload runs inside the `placeholder` job of `CI - android` (#188): the Kover Gradle plugin instruments the JVM unit tests, and the caller's `coverage` input adds Kover's debug-variant report task (`:slimbridge:koverXmlReportDebug`) to the job's own `./gradlew build` invocation. The report task depends on `testDebugUnitTest`, which `build` has already run in the same invocation, so the suite runs once and the JaCoCo-compatible XML report comes from that run. The caller passes `CODECOV_TOKEN` by name, as it already did for the Test Analytics upload (#166), which stays a separate step.

The windows upload runs inside the `placeholder` job of `CI - windows` (#189): the caller's `coverage` input makes the job's own three `dotnet test` invocations (`SlimBridge.Core.Tests`, `SlimBridge.WebView2.Tests`, `SlimBridge.WinUI.Tests`) collect coverage with coverlet's `XPlat Code Coverage` collector in LCOV format (`--collect:"XPlat Code Coverage;Format=lcov"`), so the suite runs once. The export step normalizes each report's Windows backslash paths to forward slashes, verifies the report, and saves it as `windows/coverage/lcov-core.info`, `lcov-webview2.info`, or `lcov-winui.info`; one upload step sends all three with the `windows` flag and Codecov merges them. Windows gets no changed-line table either, for the same classifier reason as apple.

The linux upload runs inside the `placeholder` job of `CI - linux` (#190): the caller's `coverage` input sets `SLIMBRIDGE_COVERAGE=1` for `linux/ci/build-and-test.sh`, which runs in a Debian 13 container and adds `-Db_coverage=true` (gcc's gcov) to the job's own sanitizer builds of both WebKitGTK APIs, so the suite runs once per API, as before. After each API's `meson test`, gcovr exports that build's report with a filter on `linux/src/`, and the script strips the container's checkout path (`/src/`) from its absolute paths, so the records are repository-relative (`SF:linux/src/sb-core.c`); the script verifies each report and fails on a missing or empty report, any record outside `linux/src/`, or any JavaScript record. One upload step sends both reports with the `linux` flag, and Codecov merges them. Linux gets no changed-line table either, for the same classifier reason.

c8 runs in `js/` and writes paths relative to it (`SF:src/bridge.ts`). The `fixes` in [`codecov.yml`](../codecov.yml) map `src/`, `scripts/`, and `shim/` to `js/src/`, `js/scripts/`, and `js/shim/`, so Codecov shows repository paths. `diff_coverage.py` does the same mapping on its side. The `shim/` records come from the shim tests' remapped coverage (#203): the tests run a source-mapped build of the bundle with a `filename`, and c8 maps the vm coverage back through the inline map to `shim/entry.ts` and the bundled `src/` sources. The apple report needs no such mapping: llvm-cov writes absolute checkout paths (`SF:/Users/runner/work/SlimBridge/SlimBridge/apple/Sources/...`), which Codecov maps itself, and the `fixes` above only rewrite js's bare prefixes. The android report needs a mapping too: Kover's JaCoCo XML carries no `sourcepath`, so Codecov derives each file's path from its package (`net/projectflora/slimbridge/Bridge.kt`); the `fixes` entry maps that prefix to `android/slimbridge/src/main/kotlin/net/projectflora/slimbridge/`. The windows report needs no mapping either: coverlet also writes absolute checkout paths, and the export step's backslash normalization keeps them in the forward-slash form Codecov maps. The linux report needs none either: gcovr writes absolute paths inside the container (`/src/linux/src/...`), which match no checkout, so the script rewrites them to repository-relative ones (`linux/src/...`), never a bare `src/` that the `js` fixes would rewrite.

## Flags and path-filtered runs

`codecov.yml` defines one flag per platform: `js`, `apple`, `android`, `windows`, and `linux`. Each flag covers its own directory and has `carryforward: true`.

Each CI workflow runs only for its own paths, so a commit uploads only the flags whose workflows ran:

- **A flag with no upload on a commit is carried forward**: Codecov reuses that flag's last report from the parent commit. A single-platform PR therefore changes only its own flag. The other platforms keep their earlier numbers and are not shown as uncovered or dropped. Codecov marks carried-forward flags as such in its UI.
- **A commit with no coverage upload at all** (for example a docs-only PR, or a linux-only PR) gets no Codecov coverage report and no coverage statuses. The changed-line table is also absent, because the `js coverage` job does not run. Nothing is misreported, because nothing is reported.
- **Every platform uploads**: `js`, `apple`, `android`, `windows`, and `linux` (#190).
- **A `codecov.yml` change runs the `js` and `apple` uploads.** Codecov applies the `codecov.yml` of the commit an upload belongs to, so `ci-js.yml` and `ci-apple.yml` also trigger on `codecov.yml` (#201). A PR that changes only the Codecov configuration then gets its own report, and its effect can be checked before the merge.

## Components

Flags and components answer different questions, and both are kept:

- **Flags** follow the upload: a flag is "what this platform's CI measured". Carryforward works per flag, so flags are what keeps path-filtered runs from dropping the other platforms.
- **Components** follow the code: a component is "how well this part of the code is covered", whatever upload measured it. They are defined only in `codecov.yml` (`component_management`), by repository path, and need no change to any upload step.

| Component (`component_id`) | Paths | Data today |
| --- | --- | --- |
| JS bridge runtime (`js_runtime`) | `js/src/**` | Yes (`js` flag) |
| JS shim (`js_shim`) | `js/shim/**` | Yes (`js` flag): the shim tests run a source-mapped build of the bundle in vm contexts with a `filename`, and c8 maps the coverage back through the inline map to `js/shim/entry.ts` and the bundled `js/src/` code (#203) |
| JS build scripts (`js_scripts`) | `js/scripts/**` | Partly, by decision: only `js/scripts/shim-build.ts`, which the tests import. The other three are command-line entry points CI exercises by running them (`check:shim` and `check:pack` on every PR, `license.ts` as `prepack`), so they stay out of c8's sources instead of reporting a permanent 0% (#203) |
| Apple adapter (`apple_adapter`) | `apple/Sources/SlimBridge/**`, except `apple/Sources/SlimBridge/Resources/slimbridge.js` | Yes (`apple` flag) |
| Android adapter (`android_adapter`) | `android/slimbridge/src/main/**`, except `android/slimbridge/src/main/assets/slimbridge/slimbridge.js` | Yes (`android` flag) |
| Windows adapter (`windows_adapter`) | `windows/dotnet/src/**`, except `windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js` | Yes (`windows` flag) |
| Linux adapter (`linux_adapter`) | `linux/src/**`, except `linux/src/resources/slimbridge.js` | Yes (`linux` flag, #190). Narrowed from `linux/**` to the source directory, like the other adapters, so test files never count toward it |

- **Repository paths**: component paths match the paths Codecov stores, after the `fixes` (`js/src/...`, `js/scripts/...`, `js/shim/...`) and after Codecov maps apple's absolute checkout paths (`apple/Sources/...`).
- **Exactly one component per path**: every file in the uploaded reports (`js/src/*`, `js/scripts/shim-build.ts`, `js/shim/entry.ts`, `apple/Sources/SlimBridge/*.swift`, `android/slimbridge/src/main/kotlin/net/projectflora/slimbridge/*.kt`, `windows/dotnet/src/SlimBridge.Core/*.cs`, `windows/dotnet/src/SlimBridge.WebView2/*.cs`, `linux/src/*.c`) falls in exactly one component, and the component paths do not overlap. The generated shim copies in the adapters (the same files `ci-js.yml` checks with `check:shim`) are excluded from the adapter components, because their source is `js/shim/`. The apple export step drops its copy anyway (see "What the apple measurement covers"); the exclusions keep the other adapters' copies out once those adapters upload.
- **No component statuses**: components add views on Codecov (the Components tab, and per-component totals on the PR page) and no check runs, so they cannot fail a PR. The checks that can fail a PR are `codecov/project` and `codecov/patch` (see [Coverage policy](#coverage-policy)); they measure the whole project and the PR's diff, not components.
- **Empty components** stay defined so that an adapter's first upload shows up in its component without a `codecov.yml` change.

## What the apple measurement covers

The `apple` flag measures the Swift adapter code that the macOS test run exercises: `swift test --enable-code-coverage --skip ConformanceTests` on the xcode-27 lane runs the unit tests and the WKWebView integration test, and the export step turns the profiles into LCOV. The report holds the sources under `apple/Sources/SlimBridge/`; the export step verifies this and fails on an empty report or any record outside that directory (#187).

Outside the measurement:

- **WebKit and the WKWebView process**: the integration test drives a real WKWebView, but WebKit runs out of process and is not this repository's code. Only the Swift side of the bridge is instrumented.
- **The injected JS shim** (`apple/Sources/SlimBridge/Resources/slimbridge.js`): a generated JavaScript resource; its source coverage belongs to the `js` flag.
- **The macro targets** (`apple/Sources/SlimBridgeMacros/` and `apple/Sources/SlimBridgeMacroImplementation/`, #54): build-time tools — a macro is a compiler plugin and is never linked into the app or the adapter library, so its sources stay out of the report like the `js_scripts` component's command-line tools do. The expansion tests run the implementation in the test process, so the export step's ignore regex drops those records; the report still holds only `apple/Sources/SlimBridge/`.
- **The conformance suite** (`ConformanceTests`): skipped in this lane, and the conformance runners (`ci-apple-conformance.yml`) do not instrument coverage.
- **The iOS build and the iOS Simulator runs**: the lane builds for iOS without running tests, and the simulator conformance job has no coverage step.
- **The example app** (`examples/apple/`): an Xcode project outside the SwiftPM package; `swift test` never builds it, so it never appears in the report.
- **The `apple-minimum` lane**: runs the same tests but does not upload, so the two Xcode lanes never duplicate the `apple` flag.

## What the android measurement covers

The `android` flag measures the Kotlin adapter code that the JVM unit tests exercise: `./gradlew build` runs `testDebugUnitTest` (and `testReleaseUnitTest` for the same suite), Kover instruments both runs, and CI generates the debug variant's XML report from that one run (#188). The report holds the sources under `android/slimbridge/src/main/kotlin/`. Test sources are excluded from Kover reports by default, and no generated class (e.g. `BuildConfig`) appears in the report; both were checked on the first local run.

Outside the measurement:

- **The instrumented emulator tests** (`connectedDebugAndroidTest`): Kover does not support on-device instrumented tests, and device-side coverage would need AGP's Emma-style `.ec` instrumentation on the emulator job. Decision (#188): unit tests only; the `android-instrumented` job stays uninstrumented. The suite drives a real WebView, which runs out of process and is not this repository's code, and the injected shim's source coverage belongs to the `js` flag.
- **The release variant's test run**: `build` runs the same suite for the release variant too; only the debug variant's report is generated and uploaded, so the flag is not measured twice.
- **The generated shim copy** (`android/slimbridge/src/main/assets/slimbridge/slimbridge.js`): a generated JavaScript asset; it is not Kotlin code and never appears in the JaCoCo report, and the `android_adapter` component excludes it anyway.
- **The annotation processor module** (`android/slimbridge-processor/`, #55): a build-time tool whose own test suite (`:slimbridge-processor:test`, part of `./gradlew build`) runs under kctfork instead of the real build. Kover instruments `:slimbridge` only, so the processor is outside the `android` flag, and no component covers it: `android_adapter` is limited to `android/slimbridge/src/main/**`.
- **Test Analytics**: the JUnit test-results upload (#166) stays a separate step with its own report source ([test-analytics.md](test-analytics.md)).

## What the windows measurement covers

The `windows` flag measures the .NET adapter code that the `CI - windows` job exercises: its three `dotnet test` runs, `SlimBridge.Core.Tests` (the protocol engine, the JSON parser, and the rules, on any OS), `SlimBridge.WebView2.Tests` (the transport on a real `CoreWebView2` in a hidden window), and `SlimBridge.WinUI.Tests` (the same sources and tests on the WinRT `CoreWebView2`, #182), are instrumented with coverlet in the same invocation, and the export step turns the three LCOV reports into `windows/coverage/lcov-core.info`, `lcov-webview2.info`, and `lcov-winui.info`. The WebView2 and WinUI runs also measure the core they reference, and Codecov merges the reports. `SlimBridge.WinUI` has no sources of its own, so its records carry the `windows/dotnet/src/SlimBridge.WebView2/` paths. The export step verifies each report and fails on a missing or empty report, any record outside `windows/dotnet/src/` (the test projects live under `windows/dotnet/tests/`), or any JavaScript record (#189).

Outside the measurement:

- **The WebView2 Runtime and its browser process**: the integration test drives a real `CoreWebView2`, but the Runtime runs out of process and is not this repository's code. Only the managed side of the adapter is instrumented.
- **The injected JS shim** (`windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js`): a generated JavaScript resource, embedded and never compiled, so it never appears in a report; its source coverage belongs to the `js` flag, and the component excludes the copy.
- **The conformance suite** (`SlimBridge.Conformance.Tests`, `SlimBridge.WinUI.Conformance`): it runs in the `ci-conformance.yml` windows and windows-winui jobs, which do not instrument coverage, as on the other platforms.

## What the linux measurement covers

The `linux` flag measures the C adapter code that the `CI - linux` job's test runs exercise, once per WebKitGTK API (`webkitgtk-6.0`, `webkit2gtk-4.1`), under ASan and UBSan (#190):

- **`test-json` and `test-core`**: the JSON parser (`linux/src/sb-json.c`), the protocol rules (`sb-protocol.c`), the core (`sb-core.c`), the invocation (`slimbridge-invocation.c`), and the types (`slimbridge-types.c`), without WebKit, including the spec's example messages
- **`test-webview`**: the WebKitGTK transport (`slimbridge-bridge.c`) in a real `WebKitWebView` under Xvfb: attaching, the relay's messages, deliveries, the token check, page changes, and the core through it. No test drives a return from the back/forward cache, so that path shows as uncovered. Each API's build measures its own branches of the 4.1/6.0 compatibility code; Codecov merges the two reports

The reports hold only `linux/src/*.c` (the script checks it). Outside the measurement:

- **WebKit and its web process**: the WebView test drives a real `WebKitWebView`, but WebKit runs out of process and is not this repository's code
- **The relay and facade scripts** (`linux/src/resources/relay.js`, `facade.js`): JavaScript that runs in the page's web process; no coverage tool runs there. The WebView test exercises them end to end
- **The generated shim copy** (`linux/src/resources/slimbridge.js`) and the GResource C file Meson generates: the first is the `js` flag's, the second is in the build directory and outside the filter
- **The conformance suite** (#51): when it lands, it runs uninstrumented, as on the other platforms
- **Distributed builds**: Meson's default is `b_coverage=false`; only the CI script turns it on

**Reproduce the report locally** (Linux, with Docker, from the repository root):

```sh
docker run --rm -e SLIMBRIDGE_COVERAGE=1 -v "$PWD:/src" -w /src debian:trixie bash linux/ci/build-and-test.sh
```

It writes `linux/coverage/lcov-webkitgtk-6.0.info` and `lcov-webkit2gtk-4.1.info`. Without Docker: `meson setup build -Db_coverage=true`, `meson test -C build`, then `gcovr --root .. --filter "$PWD/src/" --lcov coverage.info build` from `linux/`.

## Comments, statuses, and annotations

- **Codecov's comment is the standard report** (#206): `layout: "condensed_header, diff, flags, components, files, condensed_footer"` — the condensed header shows the project and patch totals against the base commit, `diff` the changed-line (patch) coverage, `flags` and `components` the per-flag and per-component impact, and `files` the per-file detail of the PR's files. The token is `files`, not `condensed_files`: on #217, `condensed_files` never rendered the per-file table across three renders, while `files` listed the changed file with its patch coverage. The local changed-line table is no longer posted as a PR comment.
- **Why Codecov's comment is not off**: the same Codecov comment carries the Test Analytics failed-test report ([test-analytics.md](test-analytics.md)). On #191, a temporary failing Android unit test got no Codecov comment with `comment: false`, and got the failed-test comment once `comment: false` was removed and with the condensed layout. Do not set `comment: false` while Test Analytics is in use.
- **When CI fails**: Codecov holds its coverage statuses and coverage section until CI passes (`require_ci_to_pass`), but it still posts the failed-test report.
- **Statuses**: `codecov/project` and `codecov/patch` enforce the thresholds in `codecov.yml` (see [Coverage policy](#coverage-policy)): they show the numbers and fail a PR that drops coverage beyond them. They are not required checks, so a red status is visible but does not block a merge.
- **Forks and unavailable uploads**: the changed-line table always goes to the job summary, as the fallback for fork PRs and Codecov outages (#206). Fork PRs get a read-only GitHub token, so they rely on the summary (and on Codecov, which accepts their tokenless upload).

## Coverage policy

Since #210 the two statuses are real signals; before that they were `informational: true` from #186 through the onboarding of every adapter (#187–#190, #203), when each new coverage surface structurally lowered the project total. The numbers below are based on the coverage history at that point (retrieved from the check runs on recent commits and PRs, 2026-12-22).

- **`codecov/project`**: `target: auto` (the coverage of the PR's base commit) with `threshold: 0.5%`. The project total on `main` is about 89.8%, and recent PR fluctuation stayed within 0.2% (the largest recent drops were -0.18% and -0.17%, retrieved 2026-12-22 from #232 through #256), so 0.5% lets fluctuation pass and fails a real regression. Drops beyond the threshold happened during the onboarding period, while new coverage surfaces were landing one after another: #230, the first linux upload, moved the project total from 92.30% to 90.18% (-2.12%) structurally, with no regression. Every platform uploads now, and a future surface is handled by the exception below.
- **`codecov/patch`**: an explicit `target: 70%`, not the default `target: auto`. The auto target is the project coverage (about 90% today), which would fail legitimate PRs whose diff coverage is a little below the project average, like #231 (84.73% of diff covered, a well-tested Linux feature PR), and it moves with the project total. A fixed 70% passes every recent measurable-diff PR except #232 (26.08%), whose changed lines are exercised by the uninstrumented conformance suite; a PR like that documents the artifact on the PR, and because the status is not required, the maintainer decides. "Coverage not affected" PRs (no measured changed lines) pass either way.
- **Not required checks**: the statuses stay out of branch protection. A required `codecov/project` would block every merge while Codecov is unreachable, because the status never posts and a required check that never reports blocks the merge; fork PRs upload tokenless, where an upload failure means no status either. The repository has no required checks, and the merge path is the agent's final report followed by a manual merge, so a visible red status plus the exceptions above is the signal path.
- **Onboarding exception**: a new coverage surface (a new adapter, a new measured area) lowers the project total structurally. The issue that adds the surface states that a structural drop in `codecov/project` from that addition does not block its final report; `codecov/project` is red on that PR as expected, and the maintainer merges. The "Onboarding an adapter" checklist carries this as a step.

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
4. Check that every path of the new report falls in exactly one component (see "Components"). If the report covers code outside the adapter's component paths, add those paths to that component, or add a component, in `codecov.yml` in the same PR, and keep the paths from overlapping other components.
5. Check the first PR's Codecov report: the files resolve to the platform's directory, the flag shows its own totals while the other flags are carried forward, and the adapter's component now has data.
6. Update the tables in "What is uploaded" and "Components" above. If the changed-line table should cover the platform too, extend `scripts/diff_coverage.py` in the same PR (it reads LCOV only).
7. State the onboarding exception in the issue that adds the coverage (see "Coverage policy"): the issue says that a structural drop in `codecov/project` from the addition does not block its final report. `codecov/project` is red on the PR as expected, and the maintainer merges.

Per platform:

| Flag | Where the tests run today | Suggested tool and report | Path notes |
| --- | --- | --- | --- |
| `apple` | Implemented (#187): the `apple` lane of `ci-apple.yml` runs `swift test --skip ConformanceTests` on macOS, with `--enable-code-coverage` when the `coverage` input is set | Implemented: `xcrun llvm-cov export -format=lcov` over the XCTest bundle binary and `codecov/default.profdata`, with `-ignore-filename-regex='apple/Tests/|\.build/'` to drop test sources and generated files | Absolute paths in the checkout; Codecov maps them |
| `android` | Implemented (#188): the `placeholder` job of `ci-android.yml` runs `./gradlew build`; with the `coverage` input, Kover's `:slimbridge:koverXmlReportDebug` joins the same invocation | Implemented: Kover 0.9.11, `koverXmlReportDebug` writes `android/slimbridge/build/reports/kover/xml/report-debug.xml` (the file name is set in `android/slimbridge/build.gradle.kts`), uploaded with the `android` flag | The JaCoCo XML carries no sourcepath: Codecov derives package-relative paths; the `fixes` entry maps `net/projectflora/slimbridge/` to `android/slimbridge/src/main/kotlin/net/projectflora/slimbridge/` |
| `windows` | Implemented (#189): the `CI - windows` job runs `dotnet test` for `SlimBridge.Core.Tests`, `SlimBridge.WebView2.Tests`, and `SlimBridge.WinUI.Tests`, with `--collect:"XPlat Code Coverage;Format=lcov"` when the `coverage` input is set | Implemented: coverlet.collector 10.1.1 (test projects only), one LCOV report per test project; the export step normalizes the paths, verifies them, and saves them under `windows/coverage/` | Absolute paths in the checkout; Windows backslashes are normalized to forward slashes, which Codecov maps; no `fixes` entry |
| `linux` | The Linux adapter (#49): `linux/ci/build-and-test.sh` runs `meson test` for both WebKitGTK APIs, under ASan and UBSan, in a Debian 13 container; no coverage yet | The adapter is C, built with Meson (#48): gcov data from the C toolchain (Meson's `b_coverage`), exported as LCOV; the exporter is chosen in #190 | As above |

**`android` is already a flag name on Codecov.** The Android Test Analytics upload in `ci-platform.yml` (`report_type: test_results`) uses `flags: android`, so Codecov listed `android` as a flag before any Android coverage existed. Its API reported the flag at 0.0% with no coverage data. On #186, no page of the Codecov UI showed Android as uncovered, and the repository total was the `js` total. The Flags page counts `android` among the configured flags. Its per-flag table stays hidden while Flag analytics is off, so the `android` row there was not checked.

- If Flag analytics is turned on, check the Flags table's `android` row: before #188 it showed 0.0% with no coverage data (the test-results upload created the flag); since #188 it shows the coverage upload's numbers.
- **Decided in #188: both uploads keep the `android` flag.** The coverage upload and the test-results upload stay separate steps, and the flag is not renamed: one flag per platform is the model #186 established, a rename would change the flag Test Analytics filters by and split the test-result history, and with the coverage upload in place the flag shows real Android coverage instead of the 0.0% placeholder. If the two ever need to be told apart on Codecov, renaming the test-results flag (for example `android-tests`) remains the option.

## Measured CI overhead

Measured on #191, the PR that added the upload:

| What | Time |
| --- | --- |
| `Upload the js coverage to Codecov` step | 2 s ([run 49795610117](https://github.com/ProjectFlora/SlimBridge/actions/runs/49795610117)) |
| `js coverage` job, with the upload | 101–107 s over the 4 successful runs of #191 |
| `js coverage` job, before #186 | median 103 s (96–108 s) over the 8 latest successful PR runs |

The upload adds about 2 s per run, which is within the job's normal variation. The other new cost is that `js coverage` now also runs on pushes to `main` that match `ci-js.yml`'s paths: about 105 s of runner time per such push, running in parallel with the existing `placeholder / js` job, so the workflow's wall-clock time does not grow.

The apple lane (#187): the `apple` job (xcode-27 lane) of `CI - apple`, measured from the job's start to its completion:

| What | Time |
| --- | --- |
| Before coverage | 207–336 s over the 10 latest successful runs, median 244 s (e.g. [run 49852730693](https://github.com/ProjectFlora/SlimBridge/actions/runs/49852730693): 232 s) |
| With coverage | 279 s in [run 49860128958](https://github.com/ProjectFlora/SlimBridge/actions/runs/49860128958/job/153642376949) (35 s above the baseline median, within the observed baseline range) |

The android lane (#188): the `placeholder / android` job of `CI - android`, measured from the job's start to its completion:

| What | Time |
| --- | --- |
| Before coverage | 95–118 s over the 6 latest successful main runs, median 105 s (e.g. [run 49919418325](https://github.com/ProjectFlora/SlimBridge/actions/runs/49919418325): 118 s) |
| With coverage | 133 s in [run 50231995711](https://github.com/ProjectFlora/SlimBridge/actions/runs/50231995711/job/154923965829), 28 s above the baseline median |

The Kover agent adds a small overhead to the instrumented unit-test runs, and the report task itself adds seconds (locally: under 1 s once the tests have run).

The windows lane (#189): the `placeholder` job of `CI - windows`, measured from the job's start to its completion:

| What | Time |
| --- | --- |
| Before coverage | 89–128 s over the 4 latest successful `main` runs, median 98 s (e.g. [run 50161862462](https://github.com/ProjectFlora/SlimBridge/actions/runs/50161862462): 128 s) |
| With coverage | 88 s in [run 50267052317](https://github.com/ProjectFlora/SlimBridge/actions/runs/50267052317/job/155039607963) (10 s below the baseline median) |

The linux lane (#190): the `placeholder / linux` job of `CI - linux`, measured from the job's start to its completion:

| What | Time |
| --- | --- |
| Before coverage | 70–92 s over the 6 latest successful runs on #229 (e.g. [run 50679681396](https://github.com/ProjectFlora/SlimBridge/actions/runs/50679681396): 80 s) |
| With coverage | 87 s in [run 50682342566](https://github.com/ProjectFlora/SlimBridge/actions/runs/50682342566/job/156390573237), within the baseline range; the upload step took 2 s |

gcov's instrumentation and the two gcovr exports run inside the existing build-and-test step and add seconds; the sanitizers dominate the test time either way.

The first linux upload (#230): Codecov's report for the PR showed the `linux` flag at 81.14% over the seven files under `linux/src/` (the C sources and the compatibility header), with the other flags carried forward, and the Linux adapter component at 81.14% with data for the first time. The project total moved from 92.30% to 90.18%: a structural drop from the new surface, which the informational statuses do not act on.

## After merging #186: baseline and patch-coverage check

Codecov compares a PR with the coverage of its base commit, so patch coverage needs a report on `main` first. That can exist only after the upload step merges. ProjectFlora/NativeOIDC#416 showed this: with no baseline, Codecov posted no diff coverage. Issue #186 stays open until these checks are done:

1. **Baseline**: after the merge, the `CI - js` run for the merge commit on `main` uploads the `js` flag with the token. Check that the run's upload step succeeded and that Codecov shows the commit on `main` with `js` totals and `js/src/...` paths.
2. **Sample PR**: on the next PR that changes `js/src/`, compare Codecov's `codecov/patch` result and diff annotations with the changed-line table:
   - Expect the same changed files.
   - The counts can differ: `diff_coverage.py` scores only lines that can carry an instruction (`executable_lines`), while Codecov scores every line c8 marks.
   - Record the comparison on #186.
3. **Comments**: check that the PR has the changed-line comment, and that Codecov's comment shows only the condensed header and footer (no files table). (Superseded by #206: Codecov's comment is the standard report with the per-file detail, and the changed-line table is in the job summary only.)
4. **Missing base**: a `main` commit without a `js` upload (a push outside `ci-js.yml`'s paths) has no report of its own. Check that Codecov uses the nearest ancestor with a report for a PR based on such a commit, and note it on #186 if it does not.

## After merging #187: main-branch upload

The PR's CI run verifies the export and the upload on a pull request. The main-branch upload can only be checked after the merge, the same way #186 did:

1. **Baseline**: after the merge, a `CI - apple` run on `main` (any `apple/**`, `Package.swift`, or workflow change reaches it) runs the `apple` job with coverage and uploads the `apple` flag with the token. Check that the run's `Upload the apple coverage to Codecov` step succeeded and that Codecov shows the commit on `main` with `apple` totals and `apple/Sources/...` paths.
2. **No duplicate upload**: exactly one of the two apple lanes uploads. The run shows the upload step only in the `apple` job (xcode-27 lane), none in `apple-minimum`.
3. **PR report**: on the next PR that changes `apple/Sources/`, the `apple` flag shows its own totals while the other flags are carried forward, and Codecov's `codecov/patch` status compares against the baseline.

## After merging #188: main-branch upload

The PR's CI run verifies the report task and the upload on a pull request. The main-branch upload can only be checked after the merge, the same way #186 and #187 did:

1. **Baseline**: after the merge, the next `CI - android` run on `main` (any `android/**`, `examples/android/**`, `spec/**`, `js/**`, or workflow change reaches it; a `codecov.yml`-only change does not) runs the `placeholder / android` job with the `coverage` input and uploads the `android` flag with the token. Check that the run's `Upload the android coverage to Codecov` step succeeded and that Codecov shows the commit on `main` with `android` totals and `android/slimbridge/src/main/kotlin/...` paths.
2. **Live carryforward check** (#186, deferred by the decision on #188, tracked in #208): this check cannot run on the onboarding PR or its merge run — the diff touches `.github/workflows/ci-platform.yml` and `codecov.yml`, so `CI - js` runs and uploads every flag. It happens on the first PR that changes `android/**` without touching `js/**`, `spec/**`, workflow files, or `codecov.yml` (or that PR's merge run on `main`). On that qualifying run, the `android` flag shows its own totals, `js` and `apple` are marked as carried forward, and the `android_adapter` component has data. Record the result on #208.
3. **Test Analytics unchanged**: the test-results upload still posts for the same runs, and the `android` flag carries both the coverage and the test-results data (the decision above).

## After merging #189: main-branch upload and first-upload checks

The PR's CI run verifies the export and the upload on a pull request. The main-branch upload can only be checked after the merge, the same way #187 did:

1. **Baseline**: after the merge, a `CI - windows` run on `main` (any `windows/**` or workflow change reaches it) runs the job with coverage and uploads the `windows` flag with the token. Check that the run's `Upload the windows coverage to Codecov` step succeeded and that Codecov shows the commit on `main` with `windows` totals.
2. **Path resolution**: the first upload is also the check the onboarding guide asks for: the `SF:` paths resolve to `windows/dotnet/src/SlimBridge.Core/...` and `windows/dotnet/src/SlimBridge.WebView2/...` on Codecov (the export step normalizes the Windows backslashes to forward slashes; confirm Codecov maps them without a `fixes` entry). If they do not, normalize differently or fall back to the Cobertura format and record the decision here.
3. **No duplicate upload**: only the windows caller of `ci-platform.yml` sets the `coverage` input, so exactly one job uploads the `windows` flag; the conformance workflow's windows job stays without coverage.
4. **PR report**: verify that a Windows PR shows totals for the `windows` flag and data for the `windows_adapter` component. Follow [#208](https://github.com/ProjectFlora/SlimBridge/issues/208) for the shared carryforward check on a qualifying single-platform run.
5. **Overhead**: record the with-coverage job time in "Measured CI overhead" above, and the coverlet restore and instrumentation cost if it stands out.

## After merging #203: shim coverage on Codecov

The PR's CI run verifies the remapped report locally (the changed-line table scores this PR's `js/scripts/shim-build.ts` change from it) and uploads it to Codecov. The component data can only be confirmed on Codecov, the same way #186 checked its own report:

1. **PR report**: on the PR itself, check the Codecov report: the `js` flag's file list includes `js/shim/entry.ts` (not the bare `shim/entry.ts`, which would mean the `fixes` entry does not apply), and the `js_shim` component shows data. If the path is unmapped or the component stays empty, fix the `fixes` entry here and in `codecov.yml` in a follow-up.
2. **Baseline**: after the merge, the next `CI - js` run on `main` (any `js/**` change reaches it) uploads the `js` flag with the token. Check that Codecov shows the commit with `js/shim/entry.ts` among the `js` paths, and that the `js_shim` component has data on `main` too.
3. **Changed-line table**: a follow-up PR that changes `js/shim/entry.ts` scores in the changed-line table (the `shim/` SF key normalizes to `js/shim/entry.ts`); confirm the table shows the file instead of listing it under "Changed files without coverage data".
