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
  with scheme `ExampleApp-macOS`, the command and flags of the `swift`
  matrix entry of `codeql.yml` (the `codeql-arm64` variant adds
  `ARCHS=arm64`, see below)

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
  are 48–95s; the issue's 48–96s "analysis" figure matches the analyze
  step (finalize plus query evaluation plus upload).

## The variants

`.github/workflows/profile-swift-codeql.yml` runs the same build as:

| Variant | What it is | Question it answers |
|---|---|---|
| `plain` | the build without CodeQL init/analyze | how much of the job is CodeQL at all |
| `codeql` | the `codeql.yml` Swift job as it was before #161 (universal build) | the baseline to beat |
| `codeql-arm64` | `codeql` plus `ARCHS=arm64` | does building one architecture instead of a universal binary cut the compilation safely |
| `codeql-pre-resolve` | `codeql` with the package graph resolved before the traced build | is the traced resolution the cause of the resolution gap, and does resolving first avoid it |

The working hypothesis for the resolution gap: the tracer injection applies
to every process xcodebuild spawns, including the SwiftPM subprocesses of
package resolution, so resolution runs under tracing even though resolution
produces nothing to extract. `plain` tests whether the gap exists without
the tracer; `codeql-pre-resolve` tests whether moving resolution out of the
traced step removes it.

## Campaign results

Each variant runs three to five times on the issue branch (one full matrix
per push; more than three because some waves lost jobs to runner-side
cancellations). Runs of the same variant are independent jobs on
independent runners; queue time is reported separately and not part of the
build timings.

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
| [49671911973](https://github.com/ProjectFlora/SlimBridge/actions/runs/49671911973) | codeql | 303 | 72 | 275 | 16 | 162 | 11 | 18 | 6 | 591 |
| [49671911973](https://github.com/ProjectFlora/SlimBridge/actions/runs/49671911973) | codeql-arm64 | 305 | 115 | 453 | 30 | 239 | 27 | 36 | 6 | 955 |
| [49671911973](https://github.com/ProjectFlora/SlimBridge/actions/runs/49671911973) | codeql-pre-resolve | 685 | 146 | 512 | 35 | 389 | 39 | 60 | 6 | 1261 |
| [49671911973](https://github.com/ProjectFlora/SlimBridge/actions/runs/49671911973) | plain | 304 | 2 | 13 | 9 | 37 | – | – | – | 71 |

### With and without CodeQL

The `plain` build of the same sources, the same command, and the same
runner image completes its whole build step in 37–100s across five runs:
xcodebuild starts in about 2s, resolves the local package graph in 6–18s,
and compiles all four targets for both architectures in 24–67s. The
`codeql` variant's build step takes 525–1815s (startup 72–274s, resolution
275–833s, compilation 162–670s), and CodeQL adds the init step, the TRAP
import (finalize), and query evaluation on top. The spread within each
variant is hosted-runner hardware and load, not the variants; the gap
between them is more than an order of magnitude either way.

The difference is the tracer, not the build: CodeQL injects its tracing
library into every process of the build step
(`DYLD_INSERT_LIBRARIES`/`SEMMLE_PRELOAD_libtrace` in the job
environment), and every phase pays for it — xcodebuild startup, the
SwiftPM subprocesses of package resolution, and every traced `swiftc`
invocation. Package resolution produces nothing to extract, yet it costs
275–833s under the tracer against 6–18s without it.

### codeql-arm64 (single architecture)

Compiling arm64 only removes half of the traced compilations: the three
runs compiled in 230s, 239s, and 313s, against 162–670s for the universal
builds, with startup and resolution unchanged (230s, 239s, and 313s vs a
median of 381s; the one 162s universal run is a fast-host outlier — its
whole job finished in 591s).

Hosted macOS runners vary by roughly a factor of two between jobs, so raw
times overlap. Package resolution does the same work in every CodeQL
variant and is dominated by the tracer, which makes its duration a usable
host-speed proxy; dividing compilation by it separates the variants:

| Variant | n | Compilation (median) | Compilation ÷ resolution (all runs) |
|---|---|---|---|
| `codeql` | 4 | 381s | 0.59, 0.74, 0.80, 0.82 |
| `codeql-arm64` | 3 | 239s | 0.46, 0.53, 0.60 |
| `codeql-pre-resolve` | 5 | 389s | 0.68, 0.72, 0.76, 0.76, 1.05 |

The single-architecture database extracts consistently fewer AST nodes:
704,586, 705,026, and 707,650 against 763,019–779,329 for the universal
runs (about 9% less, stable across runs, unresolved nodes 0 in every
run). Every source file is compiled and extracted in both variants, and
the code has no architecture-conditional paths (no `#if arch` in
`apple/Sources/`, and the example app's `#if os(...)`/`#if DEBUG` evaluate
the same for both architectures), so the difference is the universal build
tracing each file twice, not coverage the single build misses. The
verification below checks the file-level evidence.

### codeql-pre-resolve (resolve before the traced build)

The pre-resolve step itself takes about 19s untraced, but the traced build
still resolved the graph again: its resolution ran 344–605s against
275–833s for `codeql`, and its compilation 326–413s against 162–670s —
both inside the `codeql` spread. The warm cache does not remove the
tracer's cost from resolution, because the traced build re-runs the
resolution work either way. The variant adds a step and does not shorten
the job.

### Summary

Medians across the campaign (seconds):

| Variant | n | Startup | Resolution | Compilation | Job total |
|---|---|---|---|---|---|
| `plain` | 5 | 2 | 13 | 37 | 71 |
| `codeql` | 4 | 128 | 493 | 381 | 1239 |
| `codeql-arm64` | 3 | 120 | 497 | 239 | 1000 |
| `codeql-pre-resolve` | 5 | 145 | 512 | 389 | 1261 |

The queue range (125s–14,115s across campaign runs) is runner availability
and is not part of any job's work.

## Coverage verification

Checked on the `codeql-arm64` campaign runs (for example
[49634538865](https://github.com/ProjectFlora/SlimBridge/actions/runs/49634538865),
job log of 152864449229), from the job logs themselves:

- every source file is compiled: the 8 files under `apple/Sources/SlimBridge/`
  and the 4 under `examples/apple/Sources/` all appear as `CompileSwift`
  lines (arm64 only — no `x86_64` compilation remains)
- the SwiftPM resource bundle is built: `SlimBridge_SlimBridge.bundle`
  appears with its `CpResource`/`ProcessInfoPlistFile` lines, as in the
  universal build
- the analysis metrics are unchanged: `Number of unresolved AST nodes` is
  0 in every run, and the `swift/diagnostics/successfully-extracted-files`
  diagnostic evaluates in every run; its per-file list is on the tool
  status page of each run (the AST-node counts are compared above)

After `ARCHS=arm64` lands in `codeql.yml`, the pull request's own CodeQL
run repeats these checks against the real workflow.

## Decision

- **Adopted: `ARCHS=arm64` for the CodeQL Swift build** (in
  `codeql.yml`). The single-architecture build halves the traced
  compilations: median compilation 239s against 381s (−37%), normalized
  compilation/resolution 0.46–0.60 against 0.59–0.82, and coverage is
  verified unchanged above. The job-total saving is modest (median 1000s
  against 1239s) because startup and resolution dominate and do not depend
  on the architecture.
- **Rejected: `codeql-pre-resolve`.** Its resolution and compilation ran
  inside the `codeql` spread in five runs; the traced build re-resolves the
  graph whether or not a warm cache exists.
- **Recorded, not actionable here:** the tracer injection is the dominant
  cost of the job (its build step is more than an order of magnitude above
  the plain build, package resolution included), and nothing in the workflow
  can avoid it short of changing how CodeQL traces the build. Reducing the
  traced work (this PR) is the lever that remains. The queue-time spread
  (125s–14,115s in the campaign) is runner availability, not job behavior.

## Reproducing the measurements

1. Dispatch the harness for one variant: `gh workflow run
   profile-swift-codeql.yml --ref <branch> -f variant=<variant>` (from the
   default branch, or with `gh api -X POST
   repos/ProjectFlora/SlimBridge/actions/workflows/{id}/dispatches` for a
   branch where the workflow has not been dispatched before)
2. Save a job log: `gh run view --repo ProjectFlora/SlimBridge --job
   {job-id} --log > job.log`
3. Profile it: `python3 scripts/profile_codeql_swift_job.py job.log
   --run-created-at {run createdAt} --job-started-at {job startedAt}`
