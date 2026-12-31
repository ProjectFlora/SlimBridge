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
presence; the interface check happens in `AttachAsync`. The app runs from an
explicit `[STAThread]` entry point: WebView2 initialization fails when the UI
thread is MTA, and top-level statements generate an MTA entry point. This
WinForms example serves a local folder at a real origin so the allowlist can
name it; WPF works the same way with the same `CoreWebView2` calls.

```csharp
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;
using WinFormsWebView2 = Microsoft.Web.WebView2.WinForms.WebView2;

// The entry point must run on an STA thread: WebView2 initialization
// (EnsureCoreWebView2Async() below) fails when the UI thread is MTA. Top-level
// statements generate an MTA entry point, so this example declares an explicit
// [STAThread] Main, as examples/windows/Program.cs does.
internal static class Program
{
    [STAThread]
    static void Main()
    {
        const string PageOrigin = "https://app.example";

        // The form hosts the web view: add the control so the page is visible, and
        // run the setup from Load, once the form has a handle, which the control
        // needs to create its CoreWebView2. The example app
        // (examples/windows/Program.cs) shows the same structure as a full app.
        Form form = new() { Text = "SlimBridge guide", Width = 1000, Height = 700 };
        var webView = new WinFormsWebView2 { Dock = DockStyle.Fill };
        form.Controls.Add(webView);

        form.Load += async (_, _) => {
            // Runtime presence check first, before anything is created: with no
            // Runtime installed, EnsureCoreWebView2Async() below fails before the
            // fallback could run. The probe itself throws in that case (it calls
            // GetAvailableBrowserVersionString()), so the catch below handles the
            // missing Runtime, as examples/windows/Program.cs does. The bridge fails
            // closed (windows/README.md, "WebView2 Runtime: feature check, fail
            // closed"); show a message instead of attaching.
            try {
                if (!Bridge.IsSupported) {
                    Console.WriteLine("SlimBridge: the WebView2 Runtime does not support the bridge");
                    return;
                }

                await webView.EnsureCoreWebView2Async();
                CoreWebView2 core = webView.CoreWebView2;

                // Serve a local folder at https://app.example, a real origin the
                // allowlist can name. A file:// page has an opaque origin and matches
                // no entry. The example app serves the same way, from a web/ folder
                // beside the app.
                string webFolder = Path.Combine(AppContext.BaseDirectory, "web");
                core.SetVirtualHostNameToFolderMapping("app.example", webFolder, CoreWebView2HostResourceAccessKind.DenyCors);

                var bridge = new Bridge(new Bridge.Options {
                    OnDiagnostic = diagnostic => Console.WriteLine($"SlimBridge: {diagnostic}"),
                });

                // A method the page can call. A thrown BridgeException reaches the
                // page as its error object; the code is outside the protocol's
                // reserved range.
                bridge.Register("math.add", parameters => {
                    if (!parameters.TryGetProperty("a", out JsonElement a) || !a.TryGetInt64(out long x) ||
                        !parameters.TryGetProperty("b", out JsonElement b) || !b.TryGetInt64(out long y)) {
                        throw new BridgeException(1, "a and b must be integers");
                    }
                    return Task.FromResult<object?>(x + y);
                });

                // Closed by default: only these origins may call the math module, and
                // only these origins receive the app's events and calls.
                bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(PageOrigin));
                bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(PageOrigin));

                // Attach before loading: pages that start loading after this call get
                // the shim. Attach is also the interface check: a Runtime that lacks
                // an interface the bridge needs throws WebView2NotSupportedException,
                // and nothing is attached.
                await bridge.AttachAsync(core);
                core.Navigate($"{PageOrigin}/index.html");
            } catch (WebView2RuntimeNotFoundException error) {
                // No Runtime is installed: the probe and the control's initialization
                // both surface this as the SDK's exception.
                Console.WriteLine($"SlimBridge: the WebView2 Runtime is missing: {error.Message}");
            } catch (WebView2NotSupportedException error) {
                Console.WriteLine($"SlimBridge: cannot attach: {error.Message}");
            }
        };

        Application.Run(form);
    }
}
```

The two checks cover different failures: a missing Runtime surfaces as
`WebView2RuntimeNotFoundException` from the presence probe (it calls
`GetAvailableBrowserVersionString()`, which the SDK documents as throwing when
no Runtime is installed), and the `catch` above handles it; `AttachAsync`
throws `WebView2NotSupportedException` when the installed Runtime lacks an
interface the bridge needs. Either way the bridge fails closed and nothing
attaches ([Windows README](../../windows/README.md#webview2-runtime-feature-check-fail-closed));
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