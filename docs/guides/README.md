# User guides

Guides for using SlimBridge in an app: getting started on each platform, and
the bridge's features across platforms. The API references are generated from
the source documentation comments and live on the
[documentation site](https://projectflora.github.io/SlimBridge/) (see
[docs/api-references.md](../api-references.md)); each package README carries
development, conformance, and publishing details.

## Getting started

One guide per package, from an existing WebView to the first call.

| Guide | Platform | Package |
| --- | --- | --- |
| [Apple](getting-started-apple.md) | iOS, iPadOS, macOS (WKWebView) | [`SlimBridge`](../../apple/) (SwiftPM) |
| [Android](getting-started-android.md) | Android (WebView) | [`slimbridge`](../../android/) (Maven Central) |
| [Windows](getting-started-windows.md) | Windows (WebView2, WPF/WinForms/WinUI 3) | [`SlimBridge.WebView2`, `SlimBridge.WinUI`](../../windows/) (NuGet) |
| [Linux](getting-started-linux.md) | Linux (WebKitGTK) | [`slimbridge`](../../linux/) (source) |
| [Web content](getting-started-js.md) | any platform's WebView | [`slimbridge`](../../js/) (npm) |

## Topics

| Guide | Contents |
| --- | --- |
| [Events](events.md) | events in both directions, payloads, queuing, delivery |
| [Native-to-JS calls](native-to-js-calls.md) | calling page-registered methods from native code |
| [Errors](errors.md) | the error object, reserved codes, raising and handling errors |
| [Origin allowlist](origin-allowlist.md) | which pages may call which modules, and which pages the app's data reaches |
| [Timeouts](timeouts.md) | call timeouts, the handshake timeout, cancellation |
| [Type generation](type-generation.md) | method definitions, the native emitters, typed TypeScript wrappers |

## Conventions

- The protocol is defined once in [`spec/`](../../spec/); the guides link to
  the spec sections that carry the normative detail.
- Every package supports protocol version **1** and ships the same JS shim, so
  the page side is identical on every platform.
- The [example apps](../../examples/) show each adapter at work; the getting
  started guides adapt their setup.