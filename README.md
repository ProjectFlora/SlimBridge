# SlimBridge

SlimBridge is a small, dependency-free bridge between WebView and native code,
built on each platform's standard APIs.

It lets web content running in a WebView call native functionality, and lets
native code push events into web content. One protocol, one JavaScript
implementation, and a native adapter per platform — all built only on the
platform's standard WebView (WKWebView, WebView, WebView2, WebKitGTK), with
no third-party runtime dependencies.

## Status

Pre-release: this repository is in the foundation milestone (M0). The
protocol, packages, and examples are being built now, and there are no public
releases yet. See the
[milestones](https://github.com/ProjectFlora/SlimBridge/milestones) for the
roadmap.

## Goals

- A single bridge protocol, defined once in [`spec/`](spec/) and implemented identically everywhere
- Web content → native: JavaScript calls native functionality, with typed requests, responses, and correlation
- Native → web content: native code pushes events into the page
- Built only on each platform's standard WebView APIs — no third-party runtime dependencies
- One JavaScript package ([`js/`](js/)) that runs in web content on every platform
- Behavior verified across platforms by the shared conformance tests ([`conformance/`](conformance/))

## Target platforms

| Platform | WebView | Adapter |
| --- | --- | --- |
| iOS, iPadOS, macOS | WKWebView | [`apple/`](apple/) (Swift) |
| Android | WebView | [`android/`](android/) |
| Windows | WebView2 | [`windows/`](windows/) (.NET) |
| Linux | WebKitGTK | [`linux/`](linux/) |

## Non-goals

SlimBridge is **not an app framework**:

- It provides no UI, navigation, app lifecycle, storage, or other app functionality — only the bridge between web content and the host app
- It does not replace your WebView: you still create and configure the WebView; SlimBridge wires the bridge into it
- It ships no runtime dependencies

## Repository layout

| Path | Contents |
| --- | --- |
| [`spec/`](spec/) | The bridge protocol specification — the single source of truth every implementation follows |
| [`js/`](js/) | The JavaScript/TypeScript package: the web-content side of the bridge (planned for npm) |
| [`apple/`](apple/) | The Swift adapter for iOS, iPadOS, and macOS (WKWebView) |
| [`android/`](android/) | The Android adapter (WebView) |
| [`windows/`](windows/) | The Windows adapter (WebView2, .NET) |
| [`linux/`](linux/) | The Linux adapter (WebKitGTK) |
| [`conformance/`](conformance/) | Cross-platform conformance tests run against every implementation |
| [`examples/`](examples/) | Example apps and demos, per platform |
| [`docs/`](docs/) | Project documentation, including the agent workflow docs |
| [`scripts/`](scripts/) | Repository scripts (such as the agent precheck) |
| [`Package.swift`](Package.swift) | The SwiftPM manifest (at the repository root; the Apple sources live under `apple/`) |

## License

SlimBridge is licensed under the Apache License 2.0 — see
[LICENSE](LICENSE). The choice is recorded in
[#1](https://github.com/ProjectFlora/SlimBridge/issues/1): Apache-2.0 is
consistent with the other ProjectFlora libraries, its §5 makes the license of
incoming contributions explicit (no separate CLA), its explicit patent grant
helps corporate adoption, and it is widely used on npm, so it does not
disadvantage the JavaScript package.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). This repository is developed with the
agent-driven issue → PR workflow described in
[docs/agent-workflows/](docs/agent-workflows/).
