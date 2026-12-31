# Getting started: Windows (.NET)

Connect a [WebView2](https://developer.microsoft.com/microsoft-edge/webview2/)
control in a WPF or WinForms app to native C# code with the
[`SlimBridge.WebView2`](../../windows/) package, and make the first call from
the page.

This guide takes an existing WebView to a working call. The
[example app](../../examples/windows/README.md) shows the same setup running,
with events and the origin allowlists.

## Requirements

| | Minimum |
| --- | --- |
| Windows | 10 22H2 or Windows 11 |
| .NET | 10 |
| WebView2 Runtime | present, and passing the bridge's feature check |

The adapter targets `CoreWebView2`, so WPF and WinForms share one adapter. See
[Minimums](../../windows/README.md#minimums) and
[Hosts](../../windows/README.md#hosts) for the details. The package supports
SlimBridge protocol version **1**.

## Install

Add the package from NuGet. `SlimBridge.WebView2` brings `SlimBridge.Core`:

```sh
dotnet add package SlimBridge.WebView2 --version 1.0.0
```

The page's bridge comes with the package: the adapter injects the
[JS shim](../../js/README.md#injectable-shim), so the page needs no npm package.

## Set up the bridge

Check that a Runtime is installed, create the WebView2 control and its
`CoreWebView2`, register the methods the page may call, set the allowlists,
attach the bridge, and only then navigate. `Bridge.IsSupported` checks Runtime
presence; the interface check happens in `AttachAsync`. This WinForms example
serves a local folder at a real origin so the allowlist can name it; WPF works
the same way with the same `CoreWebView2` calls.

```csharp
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;
using WinFormsWebView2 = Microsoft.Web.WebView2.WinForms.WebView2;

const string PageOrigin = "https://app.example";

// Runtime presence check first, before anything is created: with no Runtime
// installed, EnsureCoreWebView2Async() below fails before the fallback could
// run. The bridge fails closed (windows/README.md, "WebView2 Runtime: feature
// check, fail closed"). Show a message instead of attaching.
if (!Bridge.IsSupported) {
    return;
}

var webView = new WinFormsWebView2 { Dock = DockStyle.Fill };
await webView.EnsureCoreWebView2Async();
CoreWebView2 core = webView.CoreWebView2;

// Serve a local folder at https://app.example, a real origin the allowlist can
// name. A file:// page has an opaque origin and matches no entry.
core.SetVirtualHostNameToFolderMapping("app.example", webFolder, CoreWebView2HostResourceAccessKind.DenyCors);

var bridge = new Bridge(new Bridge.Options {
    OnDiagnostic = diagnostic => Console.WriteLine($"SlimBridge: {diagnostic}"),
});

// A method the page can call. A thrown BridgeException reaches the page as its
// error object; the code is outside the protocol's reserved range.
bridge.Register("math.add", parameters => {
    if (!parameters.TryGetProperty("a", out JsonElement a) || !a.TryGetInt64(out long x) ||
        !parameters.TryGetProperty("b", out JsonElement b) || !b.TryGetInt64(out long y)) {
        throw new BridgeException(1, "a and b must be integers");
    }
    return Task.FromResult<object?>(x + y);
});

// Closed by default: only these origins may call the math module, and only
// these origins receive the app's events and calls.
bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(PageOrigin));
bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(PageOrigin));

// Attach before loading: pages that start loading after this call get the
// shim. Attach is also the interface check: a Runtime that lacks an interface
// the bridge needs throws WebView2NotSupportedException, and nothing is
// attached.
try {
    await bridge.AttachAsync(core);
} catch (WebView2NotSupportedException error) {
    Console.WriteLine($"SlimBridge: cannot attach: {error.Message}");
    return;
}
core.Navigate($"{PageOrigin}/index.html");
```

The two checks cover different failures: `Bridge.IsSupported` is false when no
Runtime is installed, and `AttachAsync` throws `WebView2NotSupportedException`
when the installed Runtime lacks an interface the bridge needs. Either way the
bridge fails closed and nothing attaches
([Windows README](../../windows/README.md#webview2-runtime-feature-check-fail-closed));
the [example app](../../examples/windows/README.md) shows the same checks with
a message box instead of a crash.

Detach the bridge when the window closes (`bridge.Detach()`).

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
- [Native-to-JS calls](native-to-js-calls.md) — calling page methods from C#
- [Errors](errors.md) — error codes and handling
- [Origin allowlist](origin-allowlist.md) — which pages may call which modules
- [API reference](https://projectflora.github.io/SlimBridge/windows/) — the full `SlimBridge.Core` and `SlimBridge.WebView2` API
- [Windows README](../../windows/README.md) — origins and frames, delivery, and more