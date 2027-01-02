# AGENTS.md

Instructions for coding agents working in this repository. Keep this file short: it is loaded into every session.

## Project

SlimBridge is a small, dependency-free bridge between WebView content and native code.

- `spec/`: the protocol, defined once. It is the source of truth for every implementation
- `js/`: the web-content package (`slimbridge` on npm), shared by every platform
- `apple/` (Swift, WKWebView), `android/`, `windows/` (.NET, WebView2), `linux/` (WebKitGTK): one native adapter per platform
- `conformance/`: shared test cases that every implementation must pass

Design rules that are easy to break:

- No third-party runtime dependencies. Use only each platform's standard WebView APIs
- Change the protocol in `spec/` first, then the conformance cases, then the implementations. Never let one implementation drift from the spec
- The bridge exposes native functionality to web content. Treat origin checks, message validation, and size limits as security features: do not loosen them to make something work
- Platform minimums (iOS/iPadOS 18, macOS 15) are decided. Do not change them without an issue
- From 1.0, a breaking API change needs a major version, and protocol v1 is final ([CONTRIBUTING.md](CONTRIBUTING.md#compatibility-from-10)). Do not make either without an issue that decides it
- A change that matters to an app gets an entry in [CHANGELOG.md](CHANGELOG.md), under `Unreleased`, in the same PR
- A public API change updates the committed API listing in the same PR: [docs/public-api.md](docs/public-api.md)

Conventions (branches, commits, PRs, license): [CONTRIBUTING.md](CONTRIBUTING.md).

Code style: [CONTRIBUTING.md](CONTRIBUTING.md#code-style) — one style per language; the root `.editorconfig` encodes indentation.

## Checks

Run what matches the files you changed. CI runs the full set per platform.

```sh
cd js && npm ci && npm run typecheck && npm test   # js/ changes
cd js && npm ci && npm run check:shim && npm run build && npm run check:pack && npm run check:bin && npm run check:api  # shim, packaging, or public API changes
cd js && npm ci && npm run check:cases && npm run conformance   # spec/ or conformance/ changes
.venv/bin/python spec/tools/validate_examples.py     # spec/ example changes (setup: spec/README.md)
.venv/bin/python conformance/tools/validate_cases.py   # conformance case changes (setup: conformance/README.md)
swift test                                         # apple/ changes (macOS)
cd android && ./gradlew build                     # android/ changes
cd windows/dotnet && dotnet build SlimBridge.slnx && dotnet test tests/SlimBridge.Core.Tests && dotnet test tests/SlimBridge.WebView2.Tests && dotnet test tests/SlimBridge.WinUI.Tests   # windows/dotnet/ changes (Windows)
cmake -S windows/cpp -B windows/cpp/build && cmake --build windows/cpp/build && ctest --test-dir windows/cpp/build -C Debug && bash windows/cpp/ci/check-format.sh && python3 scripts/api_listing.py cpp windows/cpp/api/slimbridge.api.txt --include windows/cpp/include   # windows/cpp/ changes (Windows with MSVC)
cd linux && meson setup build && meson compile -C build && xvfb-run -a meson test -C build   # linux/ changes (Linux with WebKitGTK; else rely on CI)
```

If a check cannot run in your environment (no Xcode, no Android SDK, no Windows), say so in your report. Never write that it passed.

## Working on issues

For issue/PR work, follow [docs/agent-workflows/issue-to-pr.md](docs/agent-workflows/issue-to-pr.md), and read [common-rules.md](docs/agent-workflows/common-rules.md) first.

- The maintainer does the final merge. Bring the PR to a mergeable state and report
- Everything posted to GitHub (comments, PRs, commits, branch names) is in English
- Talk to the person running you in their language

## When you get stuck

- In the issue workflow, the "Repetition Limit" in [common-rules.md](docs/agent-workflows/common-rules.md) decides when to stop, when to take a documented default, and when to continue with a different approach. Follow it instead of the threshold below
- Outside the issue workflow: if you repeat the same command, edit, or reasoning without new information (3 times for reasoning, 5 for actions), stop. Do not try a variation of the same thing
- A truncated tool result or file read is not a reason to stop: read it again in smaller chunks first
- If your output was cut off, or the user tells you that you were looping, do not resume the previous line of thought
- When you stop:
  - In a scheduled run of the issue workflow, when its rules say to pause, follow "Pausing for input" in [issue-to-pr.md](docs/agent-workflows/issue-to-pr.md), so that the pause is recorded on GitHub and the issue is not picked up again without a decision. Put the summary below in the pause comment
  - In any other session, output only the summary below and wait for the user's decision. Do not start new work in the same message
- Summary (keep it short):
  1. **Current state**: what you tried, in order, and the result of each
  2. **Problem**: why you cannot proceed, with the evidence (logs, errors) and any hypothesis about the cause
  3. **Options**: possible next steps, with the risk or cost of each, and which one you recommend
