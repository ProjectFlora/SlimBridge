# Getting started: Apple (Swift)

Connect a [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview)
in an iOS, iPadOS, or macOS app to native Swift code with the
[`SlimBridge`](../../apple/) package, and make the first call from the page.

This guide takes an existing WebView to a working call in both directions. The
[example app](../../examples/apple/README.md) shows the same setup running, with
events and the origin allowlist.

## Requirements

| | Minimum |
| --- | --- |
| iOS, iPadOS | 18 |
| macOS | 15 |
| Xcode | 26 |

The package supports SlimBridge protocol version **1**. See
[Supported platforms](../../README.md#supported-platforms) for the minimums and
their rationale, and [Protocol versions](../../apple/README.md#protocol-versions)
for the version.

## Install

Add the package with Swift Package Manager. In your `Package.swift`:

```swift
platforms: [.iOS(.v18), .macOS(.v15)],
dependencies: [
    .package(url: "https://github.com/ProjectFlora/SlimBridge.git", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "SlimBridge", package: "SlimBridge"),
    ]),
]
```

Without `platforms`, the build fails: SwiftPM then assumes older OS versions
than the package supports. `.v18` and `.v15` need `swift-tools-version: 6.0` or
later. An app target in Xcode uses its deployment target instead.

In Xcode, choose **File > Add Package Dependencies**, enter
`https://github.com/ProjectFlora/SlimBridge.git`, and add the `SlimBridge`
library to your app target.

The page's bridge comes with the package: the adapter injects the
[JS shim](../../js/README.md#injectable-shim), so the page needs no npm package.

## Set up the bridge

Create a `Bridge`, register the methods the page may call, set the allowlists,
and attach the bridge to the web view's configuration **before** creating the
web view. Keep a strong reference to the bridge for as long as the web view
uses it — WebKit holds it only weakly.

```swift
import SlimBridge
import WebKit

struct AddParams: Decodable { var a: Int; var b: Int }

@MainActor
final class BrowserController {
    // Keep the bridge alive while the web view uses it.
    let bridge = Bridge(options: .init(onDiagnostic: { print("SlimBridge:", $0.kind, $0.message) }))
    let webView: WKWebView

    init() throws {
        // A method the page can call.
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }

        // Closed by default: only these origins may call the math module.
        try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "math")
        // Which pages the app's events and calls reach (also closed by default).
        try bridge.setDeliveryAllowedOrigins(.origins(["https://app.example"]))

        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)   // before creating the web view
        webView = WKWebView(frame: .zero, configuration: configuration)
    }
}
```

`attach(to: configuration)` injects the shim into every page. `attach(to:
webView)` attaches to a web view that already exists; pages already loaded get
the shim and the ready signal at once, and later pages get them at document
start.

## The page

The injected shim defines `SlimBridge.bridge`. Wait for the connection, then
call the method you registered. The call returns a promise; a minimal page
runs it in an async function and shows the first call's result or error:

```html
<p>sum: <span id="result">…</span></p>
<script>
  const result = document.getElementById('result');
  (async () => {
    try {
      await SlimBridge.bridge.whenConnected();   // resolves once the app is reachable
      result.textContent = await SlimBridge.bridge.call('math.add', { a: 1, b: 2 }); // 3
    } catch (error) {
      result.textContent = `failed: ${error.code} ${error.message}`;
    }
  })();
</script>
```

Calls made before the handshake completes wait in a queue and are sent once the
bridge connects, so there is no need to wait — `whenConnected()` tells a page
outside an app early. See [The page's bridge](../../js/README.md#the-pages-bridge).

## The first call

Load a page served from `https://app.example` and run the snippet above. The
page shows `3`, and the app's handler ran with `a = 1`, `b = 2`. A page from any
other origin is refused with `-32000` (`Origin not allowed`) before the handler
runs, because the `math` module's allowlist does not include it.

To send an event to the page and call a method the page registered, see
[Events](events.md) and [Native-to-JS calls](native-to-js-calls.md).

## Next steps

- [Events](events.md) — events in both directions
- [Native-to-JS calls](native-to-js-calls.md) — calling page methods from Swift
- [Errors](errors.md) — error codes and handling
- [Origin allowlist](origin-allowlist.md) — which pages may call which modules
- [API reference](https://projectflora.github.io/SlimBridge/apple/) — the full `SlimBridge` API
- [Apple README](../../apple/README.md) — macros, origins and frames, delivery, and more