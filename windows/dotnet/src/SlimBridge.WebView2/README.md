# SlimBridge.WebView2

The [SlimBridge](https://github.com/ProjectFlora/SlimBridge) adapter for
[WebView2](https://learn.microsoft.com/microsoft-edge/webview2/) in WPF and
WinForms apps. A small bridge between web content and native code: the page
calls methods that the app registers in C#, and the app sends events and calls
to the page, following
[the SlimBridge protocol](https://github.com/ProjectFlora/SlimBridge/blob/main/spec/protocol.md).

This package depends on `SlimBridge.Core` (the protocol core, which has no
dependencies) and on `Microsoft.Web.WebView2` 1.0.4370.26 or later (the
WebView2 SDK your app already uses). For WinUI 3, use
[`SlimBridge.WinUI`](https://www.nuget.org/packages/SlimBridge.WinUI) instead.
The page side is the injected JS shim, or the
[`slimbridge`](https://www.npmjs.com/package/slimbridge) npm package.

## Quick start

```csharp
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;

// Check that a WebView2 Runtime is installed before creating the web view.
if (!Bridge.IsSupported)
    return;

await webView.EnsureCoreWebView2Async();

var bridge = new Bridge();
bridge.Register("demo.add", parameters =>
{
    long a = parameters.GetProperty("a").GetInt64();
    long b = parameters.GetProperty("b").GetInt64();
    return Task.FromResult<object?>(a + b);
});

// The bridge is closed by default: a module is callable only from the
// origins on its allowlist.
bridge.SetAllowedOrigins("demo", AllowedOrigins.Origins("https://app.example"));

// Delivery is closed by default too: Emit and CallAsync reach the page only
// while its origin is on the delivery allowlist.
bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"));

// Attach before navigating: pages that load after this call get the shim.
await bridge.AttachAsync(webView.CoreWebView2);
webView.CoreWebView2.Navigate("https://app.example/");
```

The page then calls `await SlimBridge.bridge.call("demo.add", { a: 1, b: 2 })`
(the injected shim's global; see the
[`slimbridge` package](https://github.com/ProjectFlora/SlimBridge/blob/main/js/README.md)). The app
sends events with `bridge.Emit` and calls the page with `bridge.CallAsync`,
which reach only the origins on the delivery allowlist.
Every bridge method runs on the thread that owns the web view.

## Requirements

- .NET 10 (`net10.0-windows`)
- Windows 10 22H2 or Windows 11
- A WebView2 Runtime. `Bridge.IsSupported` checks only that one is installed;
  it does not probe the interfaces the bridge needs. A Runtime that lacks one
  of them makes `AttachAsync` throw `WebView2NotSupportedException` and attach
  nothing, so handle that exception as well

## Documentation

- [Windows adapter guide](https://github.com/ProjectFlora/SlimBridge/blob/main/windows/README.md):
  origins and frames, native-to-JS delivery, minimums, hosts
- [Example app](https://github.com/ProjectFlora/SlimBridge/tree/main/examples/windows)
- [Changelog](https://github.com/ProjectFlora/SlimBridge/blob/main/CHANGELOG.md)

From 1.0, a breaking change needs a major version.
Licensed under the Apache License 2.0.
