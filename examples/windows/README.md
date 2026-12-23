# Windows example app

A small WinForms app that shows the [Windows adapter](../../windows/) at work:

- **Setup**: create a `Bridge`, register methods, set the allowlists, and
  attach it to the web view
- **Calls, both ways**: the page calls `demo.add` and `demo.status` in C#;
  the app calls `page.getState`, a method the page registered
- **Events**: the app sends `demo.tick` events to the page
- **The origin allowlists**: only the page's origin, `https://app.example`,
  may call the `demo` module, and the app's events and calls are delivered
  only to a page of that origin (the delivery allowlist, spec section 12.1)

The app references the adapter from this repository as a project reference
(see [`ExampleApp.csproj`](ExampleApp.csproj)), so it always builds against
the current sources.

## Run it

Requirements: Windows 10 22H2 or Windows 11, .NET 10 SDK, and the WebView2
Runtime (preinstalled on Windows 11; see
[windows/README.md](../../windows/README.md#minimums)).

```powershell
cd examples/windows
dotnet run --configuration Release
```

CI builds the app (`dotnet build`) but does not run it.

## What to try

The window shows the page on top and the app's side of the demo below: two
buttons and a log.

1. The page's header reads `bridge: connected` once the handshake is done.
2. On the page, tap **Call demo.add**: the app adds the numbers and the page
   shows `2 + 3 = 5`. **Call demo.status** returns the OS, the WebView2
   Runtime version, and the .NET version.
3. In the app, tap **Emit demo.tick**: the page lists each event it receives.
4. In the app, tap **Call page.getState**: the page answers with its state,
   and the app's log shows the result.
5. The app's log shows a `diagnostic:` line for every protocol problem; the
   refused-origin diagnostic appears when a module the page may not call is
   called (see [Origins and frames](../../windows/README.md#origins-and-frames)).

## How it works

| File | Role |
|---|---|
| [`Program.cs`](Program.cs) | The one form: sets up the bridge and the web view, and runs the app's side of the demo |
| [`web/index.html`](web/index.html) | The demo page |
| [`ExampleApp.csproj`](ExampleApp.csproj) | The project: the adapter as a project reference, the WebView2 package, the page copied to the output |

### Setup (`ExampleForm.OnLoadAsync`)

```csharp
await _webView.EnsureCoreWebView2Async();
_webView.CoreWebView2.SetVirtualHostNameToFolderMapping(
    "app.example", webFolder, CoreWebView2HostResourceAccessKind.DenyCors);

_bridge = new Bridge(new Bridge.Options { OnDiagnostic = /* log it */ });
_bridge.Register("demo.add", /* a + b */);
_bridge.Register("demo.status", /* platform info */);
_bridge.SetAllowedOrigins("demo", AllowedOrigins.Origins("https://app.example"));

await _bridge.AttachAsync(_webView.CoreWebView2);   // before loading the page
_webView.CoreWebView2.Navigate("https://app.example/index.html");
```

- The form keeps the bridge in a field and detaches it when it closes. A
  window that closes while startup is still pending stops the startup
  handler at its next checkpoint, so it never navigates on the closing
  control.
- The bridge injects the JS shim into the page (the default), so the page
  needs no build step or npm install: it uses `SlimBridge.bridge`, which the
  shim defines before the page's scripts run.
- Every bridge method runs on the thread that owns the web view: this app
  creates everything on the UI thread and calls the bridge from there.
- `Bridge.IsSupported` is checked before the web view is created: when the
  installed Runtime is missing or lacks an interface the bridge needs, the
  app shows a message instead of crashing (the bridge fails closed; see
  [windows/README.md](../../windows/README.md#webview2-runtime-feature-check-fail-closed)).
  `WebView2NotSupportedException` from `AttachAsync` covers the same case at
  attach time.

### Why a virtual host mapping

The allowlist matches the **origin** of the page's main frame. A page loaded
from `file://` has an opaque origin, which matches no allowlist entry.
`SetVirtualHostNameToFolderMapping` serves the bundled `web/` folder at
`https://app.example`, so the page's origin is a real origin the `demo`
allowlist names, and the app needs no network: the page never leaves the
device. A page on a web server works the same way, with its `https://`
origin. See [Origins and frames](../../windows/README.md#origins-and-frames).

### The page (`web/index.html`)

```js
const sum = await bridge.call('demo.add', { a, b });      // page → app
bridge.on('demo.tick', (data) => { /* show it */ });      // app → page events
bridge.handle('page.getState', () => ({ ticksReceived })); // app → page calls
```

Errors from the app arrive as `SlimBridge.BridgeError`, with the protocol's
`code` and `message`.

### The app's side

```csharp
bridge.Emit("demo.tick", data);                          // fire and forget
JsonValue state = await bridge.CallAsync("page.getState",
    timeout: TimeSpan.FromSeconds(5));                  // the page's answer
```

Both work as soon as the page is loading: messages made before the page's
handshake completes wait in a queue and go out once it connects (spec
section 13.6).

## Not shown

- Events from the page to the app: the adapter has no native-side listener
  API yet, so events the page sends are dropped (see
  [Status](../../windows/README.md#status)).
- The origin allowlist as something to toggle: the `apple/` example shows a
  module the page may not call until you allow it. Here the allowlist is set
  once, for the `demo` module.
- Bundling the `slimbridge` npm package in the page instead of using the
  injected shim (`InjectsShim: false`; see the
  [JS package](../../js/README.md)).
