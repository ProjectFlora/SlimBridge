# Apple example app

A small iOS and macOS app that shows the [Apple adapter](../../apple/) at work:

- **Setup**: create a `Bridge`, register methods, set allowlists, and attach it
  to the web view
- **Calls, both ways**: the page calls `demo.add` in Swift; the app calls
  `page.getState`, a method the page registered
- **Events**: the app sends `demo.tick` events to the page
- **The origin allowlist**: the page may call the `demo` module, but not the
  `secret` module until you allow it in the app

The app links the adapter from this repository as a local Swift package (the
root [`Package.swift`](../../Package.swift)), so it always builds against the
current sources.

## Run it

Requirements: Xcode 26 or later, iOS 18 or macOS 15.

1. Open `examples/apple/ExampleApp.xcodeproj` in Xcode.
2. Pick the `ExampleApp-macOS` scheme and "My Mac", or the `ExampleApp-iOS`
   scheme and an iOS Simulator.
3. Run (⌘R).

On a real iPhone or iPad, set your team in the target's Signing & Capabilities
first.

From the command line, without signing:

```sh
xcodebuild build -project examples/apple/ExampleApp.xcodeproj -scheme ExampleApp-macOS \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO
xcodebuild build -project examples/apple/ExampleApp.xcodeproj -scheme ExampleApp-iOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

CI runs both commands.

## What to try

The window shows the app's controls and log next to the page (above it on an
iPhone).

1. The page's header reads `bridge: connected` once the handshake is done.
2. On the page, tap **Call demo.add**: the app adds the numbers and the page
   shows `2 + 3 = 5`. **Call demo.status** returns the platform and the time.
3. On the page, tap **Call secret.key**: it fails with
   `error -32000: Origin not allowed: example://local`, and the app's log shows
   the `originNotAllowed` diagnostic. The handler never ran.
4. In the app, turn on **Allow the page to call secret.\*** and tap
   **Call secret.key** again: now it answers. Turn it off, and it fails again.
5. In the app, tap **Emit demo.tick**: the page lists each event it receives.
6. In the app, tap **Call page.getState**: the page answers with its state,
   and the app's log shows the result.
7. **Reload page**: the bridge reconnects to the new page by itself.

## How it works

| File | Role |
|---|---|
| [`Sources/BridgeController.swift`](Sources/BridgeController.swift) | Sets up the bridge and the web view, and runs the app's side of the demo |
| [`Sources/LocalContentServer.swift`](Sources/LocalContentServer.swift) | Serves the `web/` folder at `example://local/` |
| [`Sources/ContentView.swift`](Sources/ContentView.swift) | The SwiftUI controls and the web view, shared by both platforms |
| [`Sources/ExampleApp.swift`](Sources/ExampleApp.swift) | The app's entry point |
| [`web/index.html`](web/index.html) | The demo page |

### Setup (`BridgeController.init`)

```swift
bridge = Bridge(options: .init(onDiagnostic: { diagnostic in /* log it */ }))

try bridge.register("demo.add") { (params: AddParams) async throws -> Int in
    // Throw an application error instead of trapping on overflow; the page
    // receives it as a BridgeError. Use codes outside the protocol's
    // reserved range (-32768...-32000).
    let (sum, overflow) = params.a.addingReportingOverflow(params.b)
    guard !overflow else {
        throw BridgeError(code: 1, message: "The sum is outside the supported integer range")
    }
    return sum
}
try bridge.setAllowedOrigins(.origins(["example://local"]), forModule: "demo")
// Delivery is closed by default: the app's events and calls reach the
// page only while its origin is on the delivery allowlist.
try bridge.setDeliveryAllowedOrigins(.origins(["example://local"]))

let configuration = WKWebViewConfiguration()
configuration.setURLSchemeHandler(contentServer, forURLScheme: "example")
bridge.attach(to: configuration)          // before creating the web view
webView = WKWebView(frame: .zero, configuration: configuration)
webView.load(URLRequest(url: URL(string: "example://local/index.html")!))
```

- The controller keeps the bridge in a stored property. WebKit holds the
  bridge only weakly, so a bridge that is local to a setup function is
  released when the function returns, and the page never connects.
- The bridge injects the JS shim into the page (`injectsShim` is on by
  default), so the page needs no build step or npm install: it uses
  `SlimBridge.bridge`, which the shim defines before the page's scripts run.

### Why a custom scheme

The allowlist matches the **origin** of the page's main frame. A page loaded
from `file://`, or with `loadHTMLString(_:baseURL: nil)`, has an opaque
origin, which matches no allowlist entry. `LocalContentServer` is a
`WKURLSchemeHandler` that serves the bundled `web/` folder at
`example://local/`, so the page's origin is `example://local`, and
`setAllowedOrigins(.origins(["example://local"]), forModule:)` matches it. A
page on a web server works the same way, with its `https://` origin. See
[Origins and frames](../../apple/README.md#origins-and-frames).

### The allowlist

Each module (the first segment of a method name) has its own allowlist, and a
module without one is closed:

- `demo` allows `example://local` from the start.
- `secret` has no allowlist, so the page gets -32000 for `secret.key`. The
  toggle calls `setAllowedOrigins(_:forModule:)` to allow the page, and
  `removeAllowedOrigins(forModule:)` to close the module again. The change
  applies to the next request; the page does not reload.

Delivery is closed by default too: the app's `emit` and `call` reach the page
only while the page's origin is on the **delivery allowlist**
(`setDeliveryAllowedOrigins(_:)`, the same entry rules). The example allows
`example://local`, so **Emit demo.tick** and **Call page.getState** deliver.
Without it, a refused event is dropped and a refused call fails with -32004
(`Not connected`), both reported to the diagnostics log. See
[Delivery to the page](../../apple/README.md#delivery-to-the-page).

### The page (`web/index.html`)

```js
const bridge = SlimBridge.bridge;

const sum = await bridge.call('demo.add', { a, b });       // page → app
bridge.on('demo.tick', (data) => { /* show it */ });        // app → page events
bridge.handle('page.getState', () => ({ ticksReceived }));  // app → page calls
```

Errors from the app arrive as `SlimBridge.BridgeError`, with the protocol's
`code` and `message`.

### The app's side

```swift
try bridge.emit("demo.tick", data: ["count": .number(String(tickCount))])
let state: JSONValue = try await bridge.call("page.getState", timeout: .seconds(5))
```

Both work as soon as the page is loading: messages made before the page's
handshake completes wait in a queue and go out once it connects.

### macOS sandbox

The macOS app is sandboxed with the outgoing network entitlement
(`ENABLE_OUTGOING_NETWORK_CONNECTIONS`). A sandboxed `WKWebView` needs it
even for a page served from a custom scheme: without it, the page never
loads.

## Not shown

- Events from the page to the app: the adapter has no native-side listener
  API yet, so events the page sends are dropped (see
  [Status](../../apple/README.md#status)).
- Bundling the `slimbridge` npm package in the page instead of using the
  injected shim (`injectsShim: false`; see the [JS package](../../js/README.md)).
