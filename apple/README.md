# apple

The Swift adapter for iOS, iPadOS, and macOS, built on WKWebView.

The root [`Package.swift`](../Package.swift) manifest declares the
`SlimBridge` target with its sources under `apple/` — SwiftPM only reads the
manifest at the repository root, so the manifest lives at the root while the
sources live here. The minimum supported OS versions are iOS/iPadOS 18 and
macOS 15; see [Supported platforms](../README.md#supported-platforms) for the
rationale.

## Status

The bridge core works for JS → native calls: the page calls methods that the
app registers in Swift, following [the protocol spec](../spec/protocol.md).
Not yet available:

- No public native → JS API (events and calls into the page)
  ([#16](https://github.com/ProjectFlora/SlimBridge/issues/16)). Events that
  the page sends to the native side are dropped, as events with no listener.

## Protocol versions

This package supports SlimBridge protocol version **1** (`Bridge.protocolVersions`
is `[1]`). See [Protocol versions and package versions](../spec/protocol.md#132-protocol-versions-and-package-versions).

## Usage

```swift
import SlimBridge
import WebKit

struct AddParams: Decodable { var a: Int; var b: Int }
struct DeviceInfo: Encodable { var model: String }

let bridge = Bridge(options: .init(onDiagnostic: { print("SlimBridge:", $0.kind, $0.message) }))
try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
try bridge.register("device.getInfo") { () async throws -> DeviceInfo in DeviceInfo(model: "x") }
// Nothing is callable until its module allows the page's origin.
try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "math")
try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "device")

let configuration = WKWebViewConfiguration()
bridge.attach(to: configuration)          // before creating the web view
let webView = WKWebView(frame: .zero, configuration: configuration)
```

In the page:

```js
const sum = await SlimBridge.bridge.call('math.add', { a: 1, b: 2 }); // 3
```

`attach(to: webView)` attaches to a web view that already exists: the page
already loaded gets the shim and the ready signal at once, and later pages get
them at document start.

Keep a strong reference to the bridge for as long as the web view uses it.
WebKit holds the bridge only weakly, so a bridge that is local to a setup
function is released when the function returns, and the page's bridge never
connects. Store it next to the web view instead:

```swift
@MainActor
final class BrowserController {
    let bridge = Bridge()   // keeps the bridge alive while the web view uses it
    let webView: WKWebView

    init() throws {
        try bridge.register("math.add") { (p: AddParams) async throws -> Int in p.a + p.b }
        try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "math")
        let configuration = WKWebViewConfiguration()
        bridge.attach(to: configuration)
        webView = WKWebView(frame: .zero, configuration: configuration)
    }
}
```

A released bridge leaves its handler names registered on the configuration.
If the configuration will be reused, call `detach()` before releasing the
bridge; otherwise attaching the next bridge to it raises an exception in
WebKit.

### API

- `Bridge(options:)`, on the main actor. One bridge serves one web view, and
  is attached once.
  - `maxMessageSize`: the size limit in UTF-8 bytes, at least 1 MiB (the
    default). Use the same limit on the page's bridge.
  - `injectsShim`: `true` (the default) injects the JS shim into every page.
    Set it to `false` for pages that bundle the `slimbridge` npm package.
    A reused configuration keeps the shim once injected: a later bridge with
    `injectsShim: false` does not remove it.
  - `onDiagnostic`: receives protocol problems (`Diagnostic`, with a `kind`,
    a `message`, and the underlying `error`). Nothing reported there reaches
    the page.
- `register(_:handler:)`: registers the handler for a method name
  (`module.member`, lowerCamelCase segments, at most 128 characters). It
  throws `BridgeRegistrationError` for an invalid name, a name in the reserved
  `slimbridge` module, or a name that already has a handler. Overloads:
  - `(P) async throws -> R`: `params` are decoded into `P: Decodable`, and the
    result is encoded from `R: Encodable`.
  - `(P) async throws -> Void`, `() async throws -> R`, and
    `() async throws -> Void`. A handler that returns nothing answers `null`.
    Handlers that take no parameters ignore any `params` sent.
  - Give the closure's parameter and return types, as above, so that the
    right overload is chosen.
  - Handlers run off the main actor.
  - `JSONValue` can be used as `P` or `R` to read or return JSON of any shape.
    It is passed and written as is, so its numbers keep their exact text.
- `unregister(_:)`: removes a handler. Later requests get -32601.
- `setAllowedOrigins(_:forModule:)`: sets which origins may call a module's
  methods (see [Origins and frames](#origins-and-frames)). `.origins([...])`
  lists exact origins; `.anyOrigin` allows every origin. It replaces the
  module's previous allowlist. It throws `BridgeRegistrationError` for a
  module name that is not one lowerCamelCase segment (`invalidModule`), for
  `slimbridge` (`reservedName`), or for an entry that is not an origin
  (`invalidOrigin`); the allowlist does not change then.
- `removeAllowedOrigins(forModule:)`: removes a module's allowlist, so that
  no origin may call it.
- `attach(to:)`: a `WKWebViewConfiguration` or a `WKWebView`. Keep a strong
  reference to the bridge while the web view uses it: WebKit holds it only
  weakly.
- `detach()`: removes the bridge's script message handlers (`slimbridge` and
  `__slimbridgePage`) from the page content world, so the page's bridge can no
  longer reach the native side. The bridge's user scripts stay registered but
  inert: the page-start script no-ops when its handler is gone, and a later
  page's shim finds no transport and becomes an unavailable bridge. The app's
  own handlers and scripts on the same controller are untouched. A detached
  bridge cannot be re-attached; calling `detach()` twice is a no-op. A new
  bridge attached to the same web view reaches only pages loaded after it
  attaches: the page that was connected to the detached bridge does not
  reconnect, so load a page after attaching the new bridge.

### Origins and frames

The bridge is closed by default. A request reaches a handler only when all of
the following hold:

- It comes from the **main frame**. Requests from subframes are refused
  whatever their origin, the main frame's own origin included: the shim runs
  in the main frame only, and the handshake state belongs to the page.
- The main frame's **origin** (`WKScriptMessage.frameInfo.securityOrigin`)
  is on the allowlist of the method's **module**, the first segment of its
  name (`math` for `math.add`).
  - A module without an allowlist, or with an empty one, is not callable from
    any origin.
  - Entries are exact origins, written `scheme://host` or
    `scheme://host:port` (a trailing `/` is accepted). There are no
    wildcards: `https://app.example` does not allow `http://app.example`,
    `https://www.app.example`, or `https://app.example:8443`. Scheme and host
    are compared in lowercase, and the scheme's default port (80 for `http`,
    443 for `https`) may be written or left out. Custom schemes served by a
    `WKURLSchemeHandler` (such as `app://local`) work the same way: WebKit
    reports their hosts in lowercase too, so a page at `app://Local/` has
    the origin `app://local`. A page whose URL has an explicit `:0` port
    (such as `app://local:0/`, or a `blob:app://local:0/…` URL it
    creates) is a different origin, which no entry matches. Give
    internationalized host names in their ASCII (`xn--`) form. IP addresses
    are compared in the form WebKit reports them, so `http://127.1` matches
    `http://127.0.0.1` and `http://[0:0:0:0:0:0:0:1]` matches `http://[::1]`.
  - Opaque origins (a page loaded with `loadHTMLString(_:baseURL: nil)`,
    `about:blank`, `data:`, `file:`, sandboxed frames) match no entry. They
    are reported as `null`.
  - `.anyOrigin` opts a module out of the check: any origin, opaque ones
    included, may call it. Use it only for modules that are safe to expose
    to any web content, never for modules that handle credentials or tokens.

A refused request is answered with -32000 (`Origin not allowed: <origin>`, or
`Origin not allowed: only the main frame may use the bridge`) and reported to
`onDiagnostic` (`originNotAllowed` or `notMainFrame`). The handler never runs.
The check comes before the method lookup, so a refused page gets -32000 for
methods that do not exist too, and cannot learn which ones do.

The handshake (`slimbridge.hello`) is not subject to allowlists: the main
frame of any origin connects, and then gets -32000 for each module that does
not allow it. A request before the handshake completes gets -32004, whatever
its origin.

### Errors

| What happens | The page receives |
|---|---|
| The handler throws a `BridgeError` | That error object (`code`, `message`, `data`) as is |
| `params` do not decode into `P`, or an object in them has two names that are the same Swift `String` (such as `"\ud800"` and `"\ufffd"`, or `"\u00e9"` and `"e\u0301"`), which `JSONDecoder` would merge | -32602 `Invalid params`, with `data: { "path": "<coding path>" }` (for two such names, the path of the later one in UTF-16 order). A `JSONValue` handler gets both members |
| The handler throws any other error, throws a `BridgeError` whose `data` has a number that is not valid JSON number text, or the result cannot be encoded | -32603 `Internal error`, without details; the error goes to `onDiagnostic` (`handlerError`) |
| The response is larger than the size limit | -32003 `Message too large` |
| No handler for the method, or a `slimbridge.*` method | -32601 `Method not found` |
| A request before the page's handshake completes | -32004 `Not connected` |
| A request from a frame other than the main frame | -32000 `Origin not allowed: only the main frame may use the bridge` |
| A request for a module whose allowlist does not include the main frame's origin, or that has no allowlist | -32000 `Origin not allowed: <origin>` (`null` for an opaque origin) |

`BridgeError.message` and `data` reach the web content, so they must not
contain secrets. Use codes outside -32768...-32000 for application errors
(positive codes are recommended); `ErrorCode` lists the reserved ones.

### How it works

- JS → native: the shim's bridge posts each message to the `slimbridge`
  script message handler (`WKScriptMessageHandlerWithReply`, page content
  world). A request is answered with the text of its response as the reply.
  Every other message gets no reply.
- Native → JS: the adapter calls `window.__slimbridgeReceive(text)` with
  `callAsyncJavaScript`, passing the message as an argument.
- Pages: a script injected at document start, before the shim, posts to the
  `__slimbridgePage` handler. The adapter then starts the page's handshake
  state and sends `slimbridge.ready`. A page that posts to `__slimbridgePage`
  itself only resets its own handshake: its next requests get -32004 until
  it sends a new hello.
- Lifecycle: the script message handlers hold the bridge weakly, so a
  configuration that outlives the bridge does not keep it alive; the app
  keeps the bridge alive (see [Usage](#usage)). `detach()` removes the
  bridge's two named handlers; the bridge's user scripts stay registered but
  inert (see [the API](#api)). A bridge released without `detach()` leaves
  both names registered.
- Messages are parsed by a strict JSON parser that detects duplicate member
  names at any depth (spec §2), comparing names by their exact Unicode
  scalars as JavaScript does, and limits nesting to 512 levels.
- Integer fields (hello `versions`, error `code`) are read by value, as
  `Number.isInteger` does: `1.0` and `1e0` are the integer 1.

## Development

```sh
swift build
swift test                                                       # macOS
xcodebuild build -scheme SlimBridge -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

`swift test` runs the unit tests and a WKWebView-backed integration test
(macOS only). CI runs all three commands on macOS.

## JS shim

[`Sources/SlimBridge/Resources/slimbridge.js`](Sources/SlimBridge/Resources/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
It is declared as a resource of the `SlimBridge` target in
[`Package.swift`](../Package.swift), so it ships in `Bundle.module`.
