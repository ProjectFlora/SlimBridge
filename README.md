# SlimBridge

SlimBridge is a small, dependency-free bridge between WebView and native code,
built on each platform's standard APIs.

It lets web content running in a WebView call native functionality, and lets
native code push events into web content. One protocol, one JavaScript
implementation, and a native adapter per platform — all built only on the
platform's standard WebView (WKWebView, WebView, WebView2, WebKitGTK), with
no third-party runtime dependencies.

## Status

Stable since 1.0: a breaking change needs a major version (see
[Compatibility from 1.0](CONTRIBUTING.md#compatibility-from-10)). Released
packages:

| Package | Platform | Install |
| --- | --- | --- |
| [`slimbridge`](https://www.npmjs.com/package/slimbridge) ([`js/`](js/)) | Web content | `npm install slimbridge` |
| `SlimBridge` ([`apple/`](apple/)) | iOS, iPadOS, macOS | Swift Package Manager, from `0.3.0` (see [Installation](apple/README.md#installation)) |
| `slimbridge` ([`android/`](android/)) | Android | Maven Central, `net.project-flora:slimbridge`, from `0.4.0`, and the optional annotation processor `net.project-flora:slimbridge-processor`, from `0.7.0` (see [Publishing](android/README.md#publishing)) |
| [`SlimBridge.WebView2`](https://www.nuget.org/packages/SlimBridge.WebView2) ([`windows/`](windows/)) | Windows (WPF, WinForms) | NuGet, `dotnet add package SlimBridge.WebView2` (brings `SlimBridge.Core`), from `0.5.0` (see [Publishing](windows/README.md#publishing)) |
| `SlimBridge.WinUI` ([`windows/`](windows/)) | Windows (WinUI 3) | NuGet, `dotnet add package SlimBridge.WinUI` (brings `SlimBridge.Core`), from `1.1.0` (see [Publishing](windows/README.md#publishing)) |
| `slimbridge` (C library) ([`linux/`](linux/)) | Linux (WebKitGTK) | Source, from `0.6.0` (see [Building and testing](linux/README.md#building-and-testing)) |

See the [milestones](https://github.com/ProjectFlora/SlimBridge/milestones)
for the roadmap, the [changelog](CHANGELOG.md) for what changed, and the
[releases](https://github.com/ProjectFlora/SlimBridge/releases) for each
package's release notes.

The [user guides](docs/guides/) take an existing WebView to the first call on
each platform, and cover the bridge's features across platforms.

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
| Linux | WebKitGTK | [`linux/`](linux/) (C) |

### Supported platforms

| Platform | Minimum |
| --- | --- |
| iOS, iPadOS | 18 |
| macOS | 15 |
| Android | 10 (API level 29) |
| Windows | Windows 10 22H2, Windows 11 (.NET 10) |
| Linux | WebKitGTK 2.52 (`webkitgtk-6.0` for GTK 4, `webkit2gtk-4.1` for GTK 3) |

The Apple minimums were decided in
[#12](https://github.com/ProjectFlora/SlimBridge/issues/12) and are declared
in [`Package.swift`](Package.swift):

- The APIs the adapter needs (`WKScriptMessageHandlerWithReply` and
  `callAsyncJavaScript`) need only iOS 14 / macOS 11, so the API floor does
  not decide the minimum
- iOS 18 and macOS 15 are the oldest generations that Apple still updates
  regularly with security fixes. Older ones get only occasional updates: in
  the last quarter of 2026, iPadOS 17 and macOS 14 got one each, and Safari 27
  is not available for macOS 14. The bridge exposes native functionality to
  web content, so it does not support OS generations without regular security
  fixes
- They match the baseline of
  [NativeOIDC](https://github.com/ProjectFlora/NativeOIDC), so apps that use
  both ProjectFlora libraries have one floor
- Their WKWebView is the Safari 18 WebKit, which bounds the JavaScript
  engines the [`js/`](js/) shim must run on

These are deployment minimums, not a security patch level: SwiftPM lets an
app built with SlimBridge run on any release of iOS/iPadOS 18 or macOS 15,
including unpatched ones. Apple ships security fixes in later updates, and
an update within a generation may be available only for some devices (see
[Apple security releases](https://support.apple.com/en-us/100100)). Run the
latest security-patched OS version available for each device.

The minimums follow Apple's security-update window, so they are rechecked
before each major or minor release.

The Android minimum was decided in
[#34](https://github.com/ProjectFlora/SlimBridge/issues/34) by the same rule:
Android 10 is the oldest version whose Android System WebView still receives
security fixes, since Chromium 139 dropped Android 8 and 9. The adapter also
needs two WebView features at run time, and refuses to attach to a WebView
that lacks them. See [Minimums](android/README.md#minimums) in
`android/README.md` for the details and the rationale.

The Windows minimums were decided in
[#41](https://github.com/ProjectFlora/SlimBridge/issues/41) by the same rule:
the adapter targets .NET 10, the oldest .NET release still receiving security
fixes, and supports Windows 10 22H2 and Windows 11, where the WebView2 Runtime
still gets security fixes. Like Android, it checks the WebView2 Runtime's
features at run time and refuses to attach without them. See
[Minimums](windows/README.md#minimums) in `windows/README.md` for the details,
the supported hosts, and the rationale.

The Linux minimum was decided in
[#48](https://github.com/ProjectFlora/SlimBridge/issues/48) by the same rule:
WebKitGTK fixes security issues only in its latest stable series, and
distributions deliver new series as security updates, so the adapter requires
WebKitGTK 2.52, the oldest series that supported distributions still ship.
The adapter
([#49](https://github.com/ProjectFlora/SlimBridge/issues/49)) is written in
C and supports both WebKitGTK APIs, `webkitgtk-6.0` (GTK 4) and
`webkit2gtk-4.1` (GTK 3). Like Android and Windows, it checks the WebKitGTK
version at run time and refuses to attach below the minimum. See
[Minimums](linux/README.md#minimums) in `linux/README.md` for the details and
the rationale.

## Non-goals

SlimBridge is **not an app framework**:

- It provides no UI, navigation, app lifecycle, storage, or other app functionality — only the bridge between web content and the host app
- It does not replace your WebView: you still create and configure the WebView; SlimBridge wires the bridge into it
- It ships no runtime dependencies

## Repository layout

| Path | Contents |
| --- | --- |
| [`spec/`](spec/) | The bridge protocol specification — the single source of truth every implementation follows |
| [`js/`](js/) | The JavaScript/TypeScript package: the web-content side of the bridge (npm) |
| [`apple/`](apple/) | The Swift adapter for iOS, iPadOS, and macOS (WKWebView) |
| [`android/`](android/) | The Android adapter (WebView) |
| [`windows/`](windows/) | The Windows adapter (WebView2, .NET) |
| [`linux/`](linux/) | The Linux adapter (WebKitGTK) |
| [`conformance/`](conformance/) | Cross-platform conformance tests run against every implementation |
| [`examples/`](examples/) | Example apps and demos, per platform |
| [`docs/`](docs/) | Project documentation, including the agent workflow docs |
| [`scripts/`](scripts/) | Repository scripts (such as the agent precheck) |
| [`Package.swift`](Package.swift) | The SwiftPM manifest (at the repository root; the Apple sources live under `apple/`) |

## Security

Report vulnerabilities privately, as [SECURITY.md](SECURITY.md) describes.
The [threat model](docs/threat-model.md) says what the bridge protects and
what an app that uses it must do itself.

## License

SlimBridge is licensed under the Apache License 2.0 — see
[LICENSE](LICENSE). The choice is recorded in
[#1](https://github.com/ProjectFlora/SlimBridge/issues/1): Apache-2.0 is
consistent with the other ProjectFlora libraries, its §5 makes the license of
incoming contributions explicit (no separate CLA), its explicit patent grant
helps corporate adoption, and it is widely used on npm, so it does not
disadvantage the JavaScript package.

The Swift macro target contains tables derived from the Unicode Character
Database. The Unicode license notice is in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). This repository is developed with the
agent-driven issue → PR workflow described in
[docs/agent-workflows/](docs/agent-workflows/).
