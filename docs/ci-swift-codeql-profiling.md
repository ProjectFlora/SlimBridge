# Profiling the Swift CodeQL build

This document records the measurement campaign behind
[#161](https://github.com/ProjectFlora/SlimBridge/issues/161): where the
time of the Swift job of the
[CodeQL workflow](../../.github/workflows/codeql.yml) goes, how an
equivalent build without CodeQL compares on the same runner image, and
which optimizations were evaluated, adopted, or rejected.

## Toolchain and environment

All runs below used the same hosted runner image and toolchain, taken from
the job logs themselves:

- Runner image: `macos-26-arm64` version `20261207.0551.1` (macOS 26.7.3)
- Xcode: 26.6 (`/Applications/Xcode_26.6.app`)
- CodeQL bundle: 2.27.7, `github/codeql-action` v4.39.x
- Swift build: `xcodebuild build` of `examples/apple/ExampleApp.xcodeproj`
  with scheme `ExampleApp-macOS`, the same command and flags as the
  `swift` matrix entry of `codeql.yml`

## How the measurements work

- `scripts/profile_codeql_swift_job.py` parses the log of one job
  (`gh run view --job {id} --log`) into per-phase durations. The phase
  boundaries are log markers: the build step's `Run xcodebuild` group,
  xcodebuild's `Command line invocation:`, `Resolve Package Graph` /
  `Resolved source packages:`, the first `CompileSwiftSources` line,
  `** BUILD SUCCEEDED **`, `Finished writing database`, `Exported results
  to SARIF`, and `Analysis upload status is complete.` Queue time comes
  from the run and job timestamps of the GitHub API (run creation to job
  start, which includes runner provisioning).
- `.github/workflows/profile-swift-codeql.yml` is the measurement harness:
  the same build in four variants (see below), run repeatedly on
  `macos-latest`.
- The per-target compilation breakdown in the profiler output is a
  heuristic (task lines that are not compilation lines close the block);
  the phase durations are exact log timestamps.

Phases and what they mean:

| Phase | From | To |
|---|---|---|
| queue | run creation | job start (includes provisioning) |
| Xcode startup | build step start | xcodebuild's first output |
| Package resolution | `Resolve Package Graph` | `Resolved source packages` |
| Build description | resolution done | first `CompileSwiftSources` |
| Compilation | first `CompileSwiftSources` | `** BUILD SUCCEEDED **` |
| Finalize (extraction) | analyze step start | `Finished writing database` (TRAP import) |
| Query evaluation | database written | SARIF exported |
| Upload | SARIF exported | upload complete |

Extraction itself happens during the build: CodeQL injects its tracer into
the whole build step (`DYLD_INSERT_LIBRARIES`/`SEMMLE_PRELOAD_libtrace`
are visible in the job's environment), so each traced `swiftc` invocation
costs extra time inside the compilation phase, and the TRAP files are
imported into the database in the finalize phase.

## Baseline: the successful Swift jobs of December 15, 2026

The ten successful CodeQL runs of December 15 (UTC) all built essentially
the same Swift code (their changes were JS, pip, and documentation
changes), so they form a baseline without spending new runs. Times in
seconds:

| Run | Event | Queue | Xcode startup | Resolution | Build description | Compilation | Finalize | Query evaluation | Upload | Job total |
|---|---|---|---|---|---|---|---|---|---|---|
| [49438574277](https://github.com/ProjectFlora/SlimBridge/actions/runs/49438574277) | pull_request | 3 | 119 | 487 | 32 | 386 | 28 | 39 | 6 | 1146 |
| [49470826948](https://github.com/ProjectFlora/SlimBridge/actions/runs/49470826948) | pull_request | 78 | 128 | 449 | 31 | 301 | 32 | 36 | 6 | 1033 |
| [49479045653](https://github.com/ProjectFlora/SlimBridge/actions/runs/49479045653) | push | 3 | 103 | 460 | 31 | 361 | 41 | 43 | 11 | 1095 |
| [49529247112](https://github.com/ProjectFlora/SlimBridge/actions/runs/49529247112) | push | 5 | 151 | 506 | 35 | 357 | 40 | 41 | 12 | 1200 |
| [49529413290](https://github.com/ProjectFlora/SlimBridge/actions/runs/49529413290) | pull_request | 3 | 125 | 497 | 30 | 338 | 38 | 39 | 6 | 1125 |
| [49529416238](https://github.com/ProjectFlora/SlimBridge/actions/runs/49529416238) | pull_request | 193 | 90 | 360 | 28 | 314 | 34 | 40 | 6 | 912 |
| [49531040144](https://github.com/ProjectFlora/SlimBridge/actions/runs/49531040144) | pull_request | 601 | 132 | 380 | 23 | 226 | 21 | 27 | 6 | 873 |
| [49529522488](https://github.com/ProjectFlora/SlimBridge/actions/runs/49529522488) | pull_request | 1406 | 86 | 302 | 16 | 200 | 19 | 23 | 6 | 688 |
| [49534553434](https://github.com/ProjectFlora/SlimBridge/actions/runs/49534553434) | push | 1366 | 92 | 332 | 22 | 274 | 27 | 52 | 15 | 855 |
| [49535979314](https://github.com/ProjectFlora/SlimBridge/actions/runs/49535979314) | pull_request | 1225 | 121 | 461 | 25 | 303 | 35 | 35 | 6 | 1032 |

Median of the in-job phases: Xcode startup 120s, package resolution 454s,
compilation 309s, finalize 33s, query evaluation 39s. The queue varied
from 3s to 1406s depending on macOS runner availability and is not
attributable to the job itself.

What the baseline shows:

- **Package resolution is the largest in-job phase** (302–506s) even though
  the only package is the local one (`SlimBridge: ... @ local`): nothing is
  downloaded, yet `Resolve Package Graph` takes minutes. The gap is the
  subject of the variants below.
- **Xcode startup** (86–151s) is the second largest fixed cost: the time
  between the build step starting and xcodebuild printing its first line.
- **Compilation** (200–386s) covers a universal binary: the
  `generic/platform=macOS` destination builds every file twice (x86_64 and
  arm64), because `ONLY_ACTIVE_ARCH` does not apply to generic
  destinations.
- The CodeQL-specific parts (finalize, query evaluation, upload) together
  are 60–100s; the analysis the issue quotes as 48–96s is finalize plus
  query evaluation.

## The variants

`.github/workflows/profile-swift-codeql.yml` runs the same build as:

| Variant | What it is | Question it answers |
|---|---|---|
| `plain` | the build without CodeQL init/analyze | how much of the job is CodeQL at all |
| `codeql` | exactly the `codeql.yml` Swift job | the baseline to beat |
| `codeql-arm64` | `codeql` plus `ARCHS=arm64` | does building one architecture instead of a universal binary cut the compilation safely |
| `codeql-pre-resolve` | `codeql` with the package graph resolved before the traced build | is the traced resolution the cause of the resolution gap, and does resolving first avoid it |

The working hypothesis for the resolution gap: the tracer injection applies
to every process xcodebuild spawns, including the SwiftPM subprocesses of
package resolution, so resolution runs under tracing even though resolution
produces nothing to extract. `plain` tests whether the gap exists without
the tracer; `codeql-pre-resolve` tests whether moving resolution out of the
traced step removes it.

## Campaign results

Each variant runs three times on the issue branch (one full matrix per
push). Runs of the same variant are independent jobs on independent
runners; queue time is reported separately and not part of the build
timings.

The first wave of the campaign (dispatched 2026-12-15 13:03–14:11 UTC)
met severe hosted-macOS congestion: jobs waited 2–4 hours for a runner,
and queued jobs that never got one were cancelled GitHub-side. The
campaign was repeated once runner capacity freed up (20:02 UTC); one more
wave (21:26 UTC) lost all four queued jobs to the same runner-side
cancellations. The table lists the successful runs. All runs are on
`macos-26-arm64` 20261207.0551.1 with Xcode 26.6.

| Run | Variant | Queue | Startup | Resolution | Build desc. | Compilation | Finalize | Evaluation | Upload | Job total |
|---|---|---|---|---|---|---|---|---|---|---|
| [49546817941](https://github.com/ProjectFlora/SlimBridge/actions/runs/49546817941) | codeql-pre-resolve | 14115 | 145 | 455 | 28 | 326 | 43 | 43 | 6 | 1117 |
| [49559695542](https://github.com/ProjectFlora/SlimBridge/actions/runs/49559695542) | codeql | 6499 | 139 | 542 | 37 | 399 | 39 | 43 | 6 | 1262 |
| [49559695542](https://github.com/ProjectFlora/SlimBridge/actions/runs/49559695542) | plain | 9976 | 2 | 17 | 13 | 43 | – | – | – | 90 |
| [49634538865](https://github.com/ProjectFlora/SlimBridge/actions/runs/49634538865) | codeql | 303 | 117 | 444 | 29 | 363 | 90 | 110 | 6 | 1216 |
| [49634538865](https://github.com/ProjectFlora/SlimBridge/actions/runs/49634538865) | codeql-arm64 | 303 | 120 | 497 | 33 | 230 | 27 | 40 | 6 | 1000 |
| [49634538865](https://github.com/ProjectFlora/SlimBridge/actions/runs/49634538865) | codeql-pre-resolve | 303 | 90 | 344 | 31 | 360 | 55 | 44 | 6 | 983 |
| [49634538865](https://github.com/ProjectFlora/SlimBridge/actions/runs/49634538865) | plain | 1538 | 2 | 13 | 10 | 29 | – | – | – | 67 |
| [49640514102](https://github.com/ProjectFlora/SlimBridge/actions/runs/49640514102) | codeql | 1382 | 274 | 833 | 38 | 670 | 78 | 78 | 6 | 2055 |
| [49640514102](https://github.com/ProjectFlora/SlimBridge/actions/runs/49640514102) | codeql-pre-resolve | 1848 | 142 | 605 | 38 | 413 | 49 | 57 | 7 | 1412 |
| [49640514102](https://github.com/ProjectFlora/SlimBridge/actions/runs/49640514102) | plain | 1937 | 2 | 6 | 5 | 24 | – | – | – | 46 |
| [49665506815](https://github.com/ProjectFlora/SlimBridge/actions/runs/49665506815) | codeql-arm64 | 131 | 145 | 524 | 24 | 313 | 37 | 47 | 6 | 1152 |
| [49665506815](https://github.com/ProjectFlora/SlimBridge/actions/runs/49665506815) | codeql-pre-resolve | 132 | 172 | 514 | 34 | 393 | 34 | 46 | 6 | 1286 |
| [49665506815](https://github.com/ProjectFlora/SlimBridge/actions/runs/49665506815) | plain | 125 | 2 | 18 | 13 | 67 | – | – | – | 115 |

### With and without CodeQL

The `plain` build of the same sources, the same command, and the same
runner image completes its build in about a minute: xcodebuild starts in
about 2s, resolves the local package graph in 13–17s, and compiles all
four targets for both architectures in 29–43s. The `codeql` variant's
build step takes 15–18 times longer (startup 117–139s, resolution
444–542s, compilation 363–399s), and CodeQL adds the init step, the TRAP
import (finalize), and query evaluation on top.

The difference is the tracer, not the build: CodeQL injects its tracing
library into every process of the build step
(`DYLD_INSERT_LIBRARIES`/`SEMMLE_PRELOAD_libtrace` in the job
environment), and every phase pays for it — xcodebuild startup, the
SwiftPM subprocesses of package resolution, and every traced `swiftc`
invocation. Package resolution produces nothing to extract, yet it costs
444–542s under the tracer against 13–17s without it.

### codeql-arm64 (single architecture)

Compiling arm64 only removes half of the compilation work: the two runs
compiled in 230s and 313s against 363–399s for the universal builds (the
230s run and one universal run shared a wave and time window, so that pair
— 230s against 363s — is directly comparable), with startup and resolution
unchanged.

The single-architecture database extracts consistently fewer AST nodes:
704,586 and 707,650 against 763,019–779,329 for the universal runs (about
9% less, stable across runs, unresolved nodes 0 in every run). Every source
file is compiled and extracted in both variants, and the code has no
architecture-conditional paths (no `#if arch` in `apple/Sources/`, and the
example app's `#if os(...)`/`#if DEBUG` evaluate the same for both
architectures), so the difference is the universal build tracing each file
twice, not coverage the single build misses. The verification below checks
the file-level evidence.

### codeql-pre-resolve (resolve before the traced build)

The pre-resolve step itself takes about 19s untraced, but the traced build
still resolved the graph again (344–455s against 444–542s for `codeql`):
the warm cache does not remove the tracer's cost from resolution, because
the traced build re-runs the resolution work either way. The variant adds
a step and does not demonstrably shorten the job.

CAMPAIGN_ANALYSIS

## Decision

DECISION

## Reproducing the measurements

1. Dispatch (or push to the campaign branch, while the campaign trigger
   exists): `gh workflow run profile-swift-codeql.yml --ref <branch> -f
   variant=<variant>`
2. Save a job log: `gh run view --repo ProjectFlora/SlimBridge --job
   {job-id} --log > job.log`
3. Profile it: `python3 scripts/profile_codeql_swift_job.py job.log
   --run-created-at {run createdAt} --job-started-at {job startedAt}`