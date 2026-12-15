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

CAMPAIGN_RESULTS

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