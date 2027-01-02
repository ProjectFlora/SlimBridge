# apple

The Swift adapter for iOS, iPadOS, and macOS, built on WKWebView.

The root [`Package.swift`](../Package.swift) manifest declares the
`SlimBridge` target with its sources under `apple/` — SwiftPM only reads the
manifest at the repository root, so the manifest lives at the root while the
sources live here. The minimum supported OS versions are iOS/iPadOS 18 and
macOS 15; see [Supported platforms](../README.md#supported-platforms) for the
rationale.

Getting started: [docs/guides/getting-started-apple.md](../docs/guides/getting-started-apple.md).
API reference: [projectflora.github.io/SlimBridge/apple/](https://projectflora.github.io/SlimBridge/apple/).

## Status

The bridge works in both directions: the page calls methods that the app
registers in Swift, and the app sends events and runs methods that the page
registers, following [the protocol spec](../spec/protocol.md). Not yet
available:

- A native-side listener API for events the page sends (`on(event, listener)`
  in Swift). Events that the page sends to the native side are dropped, as
  events with no listener.

## Installation

Add the package with Swift Package Manager. In `Package.swift`:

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

In Xcode, choose File > Add Package Dependencies, enter
`https://github.com/ProjectFlora/SlimBridge.git`, and add the `SlimBridge`
library to your app target. `from: "1.0.0"` accepts every version up to the
next major one, which has no breaking changes.

The page's bridge comes with the package: the adapter injects the
[JS shim](#js-shim), so the page needs no npm package.

An app that declares its modules with the macros
([Declaring modules with macros](#declaring-modules-with-macros)) adds the
`SlimBridgeMacros` product to the target as well; the macros are a compiler
plugin, and only that target's dependencies build swift-syntax, never the
`SlimBridge` library itself.

### Supported Xcode versions

Xcode 26 or later (today, Xcode 26 and Xcode 27). These are the versions that
App Store Connect accepts: since April 28, 2026, apps uploaded to it must be
built with Xcode 26 or later
([SDK minimum requirements](https://developer.apple.com/news/upcoming-requirements/?id=04282026a)),
so an app that embeds this package cannot ship from an older Xcode. CI builds
and tests the package on both the latest and the minimum Xcode. When Apple
raises that requirement, the minimum here rises with it.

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

// The app talks to the page, too: fire a page event, and run a method the
// page registered with `SlimBridge.bridge.handle` (once it is connected).
try bridge.emit("page.changed", data: ["reason": "updated"])
let state: JSONValue = try await bridge.call("app.state", timeout: .seconds(5))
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

### Declaring modules with macros

Instead of registering handlers one by one, an app can declare a module as an
annotated type. The `SlimBridgeMacros` product provides the
`@SlimBridgeModule`, `@SlimBridgeMethod`, and `@SlimBridgeEvent` macros, which
generate the typed registration, the typed event helpers, and the module's
method definition file from the declaration:

```swift
import SlimBridge
import SlimBridgeMacros

@SlimBridgeModule("sensor")
struct Sensor: SlimBridgeModule {
    // The types the declaration uses must be declared inside the module
    // type: a macro only sees the declaration it is attached to.
    struct Reading: Codable, Sendable {
        var value: Double
        var unit: Unit
        var quality: Quality? // an optional member: absent when nil (§7)
    }
    enum Unit: String, Codable { case celsius, fahrenheit }
    enum Quality: Int, Codable { case q0 = 0, q1 = 1 }
    struct Tick: Codable, Sendable { var count: Int }

    // A method: at most one parameter (the Codable params value) and a
    // Codable result or nothing. It must be static: the generated handler is
    // a `@Sendable` closure and captures no instance.
    @SlimBridgeMethod
    static func reading(_ params: Reading) async throws -> String { "ok" }

    @SlimBridgeMethod
    static func ping() async throws {}

    // An event: the function name is the event member name (or the explicit
    // argument), and its single parameter is the payload. The declared
    // function is never called; the macro generates the typed helper instead.
    @SlimBridgeEvent
    static func tick(_ data: Tick) {}

    @SlimBridgeEvent("calibrationFailed")
    static func calibrationFailed() {}
}

// Setup, as with hand registration:
try Sensor.register(on: bridge)
try bridge.setAllowedOrigins(.origins(["https://app.example"]), forModule: "sensor")

// Emitting is typed by the generated helpers:
try Sensor.emitTick(on: bridge, Sensor.Tick(count: 1))
try Sensor.emitCalibrationFailed(on: bridge)
```

The macros report what they cannot generate as compile-time diagnostics: a
module or member name that is not one lowerCamelCase segment (protocol §8),
the reserved `slimbridge` module, a name over 128 characters, duplicate names,
a method or event that is not a static function, a declaration wrapped in a
conditional compilation (`#if`) block — the macros cannot evaluate them, and
wire members that would differ between build configurations cannot be
described by the one fixed definition — a use of a `typealias` declared inside
the module (the macros cannot resolve what the alias names), and types the
definition format cannot describe — `JSONValue`, `Date`, a type declared
outside the module, or a record cycle whose every edge embeds its target by
value (one `final class` or array/map indirection breaks the cycle;
[spec/method-definitions.md](../spec/method-definitions.md) §8).

A generated emit helper carries the narrower of the module's own access and
the payload type's access — Swift rejects a signature that exposes a less
visible type — so a helper with a `private` payload is `private`, reachable
only from inside the module.

The generated `methodDefinitionJSON` is the module's method definition file
([spec/method-definitions.md](../spec/method-definitions.md), format 1), which
the TypeScript generator (#56) reads to type the page's `call` and `on`. A
macro cannot write files — expansion is a pure syntax transformation whose
results the compiler caches — so the app emits the file from a build step or a
test, into the definitions directory the generator reads (spec §10):

```swift
try Sensor.writeMethodDefinitions(to: URL(filePath: "slimbridge")) // writes slimbridge/sensor.json
```

`SlimBridgeMacros` is a compiler plugin built on
[swift-syntax](https://github.com/swiftlang/swift-syntax): a build-time
dependency only, never linked into the app or the `SlimBridge` library. The
package accepts swift-syntax `"600.0.0" ..< "602.0.0"` (the 600.x and 601.x
majors), so it resolves together with other packages that use any of those
majors; the CI runs the macro tests at both ends of the range
(`.github/workflows/ci-swift-syntax.yml`). Macros need a toolchain with macro
support; the minimum Xcode this package builds with (26) has it.

### API

- `Bridge(options:)`, on the main actor. One bridge serves one web view, and
  is attached once. A message from a web view other than the one the bridge
  serves — a second web view created from the same configuration, such as a
  popup — is dropped and reported to `onDiagnostic`, without touching the
  served web view's state. This holds also after the served web view is
  released: the bridge never serves another web view. Give each web view its
  own `WKWebViewConfiguration` and its own bridge.

  The bridge parses the page's messages on a background thread of its own, and
  then handles them, in order, on the main actor. If more wait than the limit
  allows (16 MiB in total, or `maxMessageSize` if that is larger, and 65,536
  messages), the next message is dropped and reported to `onDiagnostic`
  (`parseQueueFull`, spec §10.2).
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
  - Handlers run off the main actor, and `P` and `R` are decoded and encoded
    there, so both must also conform to `SendableMetatype`. Ordinary
    `Codable` types do so implicitly; a type whose `Decodable` or `Encodable`
    conformance is isolated to the main actor cannot be used.
  - `JSONValue` can be used as `P` or `R` to read or return JSON of any shape.
    It is passed and written as is, so its numbers keep their exact text.
- `emit(_ event:data:)`: sends an event to the page, fire and forget. `data`
  is a `JSONValue?`: `nil` omits the `data` member, `.null` sends an explicit
  `null`. It throws `BridgeValidationError` for an invalid or reserved event
  name, or for `data` that holds a number that is not valid JSON number text,
  and a `BridgeError` with -32003 (`Message too large`) when the event
  exceeds `maxMessageSize`. It returns when the event is queued or handed to
  the transport, not when the page received it. Events made before the
  page is known to be connected wait in the queue and go out, in order, once
  it is (see [How it works](#how-it-works)); a queued event whose page goes
  away, or does not turn out to be connected, is dropped and reported to
  `onDiagnostic` (`eventDropped`). The event is delivered only while the page's origin is on
  the delivery allowlist (see
  [Origins and frames](#origins-and-frames)): a refused event is dropped and
  reported (`deliveryOriginNotAllowed`).
- `call(_:params:timeout:)`: runs a method the page registered (with
  `SlimBridge.bridge.handle` in the page) and returns its result, which may be
  `null`. `params` is a `JSONValue?` (`nil` omits the `params` member); the
  typed overloads take a `Codable` value and decode the page's result:
  - `(params: JSONValue?, timeout:) -> JSONValue` (the base form),
    `(params: P, timeout:) -> R` with `P: Encodable, R: Decodable`,
    `(params: P) -> Void`, `(timeout:) -> R`, and `(timeout:) -> Void`.
  - `timeout` is a `Duration?`: `nil` uses the 30 second default, `.zero`
    disables the timeout. It runs from when the call was made, even while
    the request is still queued.
  - Calls made before the page is known to be connected wait in the queue and
    are sent, in order, once it is (see [How it works](#how-it-works)). If the
    page does not turn out to be connected, they fail with -32004.
  - Cancelling the calling task ends the call with -32002 (`Cancelled`), the
    Swift counterpart of the page's `AbortSignal`.
  - It throws a `BridgeValidationError` before anything is sent for an
    invalid or reserved method name, for `params` that are not a JSON object
    or that cannot be encoded, and for a negative `timeout`; it throws one
    with the coding path when the page's result does not decode into `R`,
    like the handler side's -32602 answers with its `data.path`.
  - It throws a `BridgeError` with the page's error object when the page
    answers with one (for a method the page did not register, -32601
    `Method not found: <method>`), with -32001 (`Timeout`) when the timeout
    ends, with -32002 (`Cancelled`) when the calling task is cancelled, and
    with -32004 (`Not connected`) when the page goes away, the request was
    not delivered to it, or the page's origin is not on the delivery
    allowlist (see [Origins and frames](#origins-and-frames)).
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
- `setDeliveryAllowedOrigins(_:)`: sets the origins that `emit` and `call`
  deliver to (see [Origins and frames](#origins-and-frames)). It is closed by
  default: until an allowlist is set, no event or call reaches the page. The
  handshake is not subject to it. It throws `BridgeRegistrationError` for an
  entry that is not an origin (`invalidOrigin`); the allowlist does not change
  then.
- `removeDeliveryAllowedOrigins()`: removes the delivery allowlist, so that no
  event or call is delivered until one is set again.
- `attach(to:)`: a `WKWebViewConfiguration` or a `WKWebView`. Keep a strong
  reference to the bridge while the web view uses it: WebKit holds it only
  weakly.
- `detach()`: removes the bridge's script message handlers (`slimbridge` and
  `__slimbridgePage`) from the page content world, so the page's bridge can no
  longer reach the native side. The bridge's user scripts stay registered but
  inert: the page-start script no-ops when its handler is gone, and a later
  page's shim finds no transport and becomes an unavailable bridge. The app's
  own handlers and scripts on the same controller are untouched. Nothing is
  sent to the page after a detach: queued and outstanding `call`s fail with
  -32004 (`Not connected`) and queued events are dropped (reported as
  `eventDropped`); later `call`s fail with -32004 and later `emit`s are
  dropped without a diagnostic. A page request whose handler is still running
  when the bridge detaches gets no reply. A detached bridge cannot be
  re-attached; calling `detach()` twice is a no-op. A new bridge attached to
  the same web view reaches only pages loaded after it attaches: the page that was connected to the detached bridge does not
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

### Delivery to the page

Delivery is closed by default too: `emit` and `call` deliver to the page only
while the page's main frame's origin is on the **delivery allowlist**
(`setDeliveryAllowedOrigins(_:)`, the same `.origins([...])` / `.anyOrigin`
values and entry rules as a module's allowlist). A web view can navigate to
any origin, and a page it lands on can listen and handle like any other page,
so without this the app's events and calls would reach a page the app does
not control:

- A refused `call` throws -32004 (`Not connected`): the request is never sent
  to the page.
- A refused `emit` is dropped: the event never reaches the page.
- Both are reported to `onDiagnostic` (`deliveryOriginNotAllowed`).

The check applies where a message is sent: a queued message is checked when
the queue flushes, so an allowlist set later still covers it, and changing the allowlist applies to the next message
sent. A navigation gives the page a new origin: the messages queued for the
old page settle or drop as it goes away, and delivery to the new page follows
its own origin.

The handshake is not gated: the `slimbridge.hello` result and
`slimbridge.ready` are delivered for any origin, so a page of any origin can
complete the handshake and use the modules whose allowlists allow it, while
the app's own events and calls stay out of its reach. Responses to the page's
requests are not gated either.

One limitation, which the spec permits where a transport cannot bind a
delivery to a document (spec §12.1): the check uses the origin the bridge
recorded for the page, and the bridge learns of a navigation from the page's
page-start message, which arrives after the navigation has committed. An app
that sends in the moment between a navigation committing and that message
being processed is still checked against the page it left, and WebKit has no
API that pins a delivery to a document, so the message can reach the new
page's receive function there. The new page's bridge drops application events
it receives before its handshake completes, and answers such calls with
-32004, so a page whose handshake is not complete never runs its listeners
and handlers for them; in that moment only the message's text can reach such
a page. A page restored from the back/forward cache keeps its connected
shim, so a restored page can dispatch such a message to its own code; the
spec permits that exposure for transports that cannot bind a delivery to a
document (§12.1).

### Errors

When the **page** calls the app, the page receives:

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

When the **app** calls the page, the `call` throws:

| What happens | The call throws |
|---|---|
| The page answers with an error object | That `BridgeError` (`code`, `message`, `data`) as is (for a method the page did not register: -32601 `Method not found: <method>`) |
| The `timeout` ends without a response | -32001 `Timeout` |
| The calling task is cancelled | -32002 `Cancelled` |
| The page goes away, or the request was not delivered to it | -32004 `Not connected` |
| The page's origin is not on the delivery allowlist | -32004 `Not connected` (reported to `onDiagnostic` as `deliveryOriginNotAllowed`; the request is never sent) |
| The request exceeds `maxMessageSize` | -32003 `Message too large` |
| The name is invalid or reserved, `params` are not a JSON object or cannot be encoded, or the `timeout` is negative | A `BridgeValidationError`, before anything is sent |
| The page's result does not decode into `R` | A `BridgeValidationError` with the coding path, like the handler's -32602 `data.path` |

`BridgeError.message` and `data` reach the web content, so they must not
contain secrets. Use codes outside -32768...-32000 for application errors
(positive codes are recommended); `ErrorCode` lists the reserved ones.
`BridgeValidationError` is a local validation failure of the caller's own
inputs, like the `TypeError`s the `slimbridge` npm package throws; nothing
reaches the page for it.

### How it works

- JS → native: the shim's bridge posts each message to the `slimbridge`
  script message handler (`WKScriptMessageHandlerWithReply`, page content
  world). A request is answered with the text of its response as the reply.
  Every other message gets no reply.
- Native → JS: the adapter calls `window.__slimbridgeReceive(text)` with
  `WKWebView.callAsyncJavaScript` in the page content world of the main
  frame, passing the message as an argument, never spliced into the script
  source. WebKit runs these jobs in the order they are issued, which keeps
  messages in order on the page.
- The queue (spec §13.6): the bridge has one FIFO queue of calls and events
  per page. Messages wait in it until the page is known to be connected, and
  are then sent in order. A message made while the queue is being sent joins
  it, keeping its place.
- The connection check (spec §13.4): after every hello result, the adapter
  sends the page a `slimbridge.ping` request. The page is known to be
  connected when it answers with anything but -32004 (the page's bridge
  answers -32601), or sends a request or an event of its own. After a -32004
  answer, the adapter asks the page to start its handshake again, at most 3
  times; then queued and new calls fail with -32004, and events are dropped
  and reported (`eventDropped`), until the page shows that it is connected.
- The hello result, once (spec §4): a hello result is sent through the
  delivery channel, ahead of the ping, which keeps the two in order. The
  adapter waits for that delivery, then answers the page's
  `postMessage` promise with no reply, which the page's bridge treats as no
  reply. Only when the delivery does not reach the page (no receive
  function, or a failed delivery, reported as `deliveryError`) does the
  result go back as the reply instead. If the page is left (a new page, a
  restore, or `detach()`) before that delivery finishes, the wait ends with
  no reply, since no reply can reach that page.
- Pages: a script injected at document start, before the shim, makes a
  random token for the page and posts it to the `__slimbridgePage` handler.
  The adapter then starts the page's handshake state and sends
  `slimbridge.ready`. A page that posts to `__slimbridgePage` itself only
  resets its own handshake: its next requests get -32004 until it sends a
  new hello. When a new page starts, the old page's queued and outstanding
  calls are rejected with -32004 (`Not connected`), its queued events are
  dropped (reported as `eventDropped`), and the new page's request-ID
  counter starts over (spec §7).
- Back/forward cache: user scripts do not run again when WebKit restores a
  page from its back/forward cache, so the page-start script also listens
  for `pageshow` with `persisted` set and posts the page's token again. The
  adapter keeps the handshake state of the pages it left (the fixed version
  and the request-ID counter, for the 32 most recent pages), and the restored
  page gets its own state back: it stays connected with the version it
  already uses, without a new hello (spec §13.4), and its request IDs
  continue. A page that was not yet known to be connected when it was left is
  checked again. A page that was already loaded when the bridge attached to its
  web view gets a token too.
- Lifecycle: the script message handlers hold the bridge weakly, so a
  configuration that outlives the bridge does not keep it alive; the app
  keeps the bridge alive (see [Usage](#usage)). `detach()` removes the
  bridge's two named handlers; the bridge's user scripts stay registered but
  inert (see [the API](#api)). A bridge released without `detach()` leaves
  both names registered.
- Messages are parsed by a strict JSON parser that detects duplicate member
  names at any depth (spec §2), comparing names by their exact UTF-16 code
  units (lone surrogates included) as JavaScript does, and limits nesting to
  512 levels (the minimum the protocol requires, spec §10).
- Integer fields (hello `versions`, error `code`) are read by value, as
  `Number.isInteger` does: `1.0` and `1e0` are the integer 1.

## Development

```sh
swift build
swift test                                                       # macOS
xcodebuild build -scheme SlimBridge -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

`swift test` runs the unit tests and a WKWebView-backed integration test
(macOS only). CI runs all three commands on macOS, once with Xcode 27 and
once with Xcode 26 (see [Supported Xcode versions](#supported-xcode-versions)),
with `swift test --skip ConformanceTests`.

The Xcode 27 run also compares the public API with the committed listing,
`apple/api/slimbridge.api.txt` ([docs/public-api.md](../docs/public-api.md)).

### Conformance suite

`ConformanceTests` runs the shared [conformance suite](../conformance/README.md)
in a real WKWebView, with this adapter as the native side: it serves
`conformance/runner/` from the repository through a `slimbridge-test://conformance`
scheme handler, registers the native test API (`ConformanceNative.swift`), and
fails once per failed case, and once per case that does not have exactly one
result in the report. Set `SLIMBRIDGE_CONFORMANCE_REPORT` to a file path
to write the report there.

```sh
SLIMBRIDGE_CONFORMANCE_REPORT=conformance-report-apple-macos.json swift test --filter ConformanceTests
TEST_RUNNER_SLIMBRIDGE_CONFORMANCE_REPORT="$PWD/conformance-report-apple-ios-simulator.json" \
  xcodebuild test -scheme SlimBridge -destination 'platform=iOS Simulator,name=iPhone 17' \
  -only-testing:SlimBridgeTests/ConformanceTests \
  -only-testing:SlimBridgeTests/ConformanceHarnessVisibilityTests
```

On iOS, each harness page shows its web view in a window of its own: a web
view in no window is a hidden page, which WebKit may suspend.
`ConformanceHarnessVisibilityTests` (iOS only) checks that the pages are
visible.

The `ci-apple-conformance` workflow runs both, uploads each report, and fails on any
failed case. Cases that need the `nativeEvents` or `nativeVersions`
capability are reported `skipped`: this adapter has no native event listener
and a fixed version list.

For cases whose native side attaches after the page has loaded, the adapter
has a test-only hook, `@_spi(Conformance)` `attach(to:sendsReady:)` and
`sendReady()`: it attaches to a loaded web view without sending
`slimbridge.ready`, and sends it later (conformance/README.md, "Late
attachment"). Apps use `attach(to:)`.

## JS shim

[`Sources/SlimBridge/Resources/slimbridge.js`](Sources/SlimBridge/Resources/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).
It is declared as a resource of the `SlimBridge` target in
[`Package.swift`](../Package.swift), so it ships in `Bundle.module`.

## Releasing

SwiftPM resolves versions from the repository's semantic-version tags, so a
tag is the release; there is no registry to publish to. SwiftPM accepts only a
bare version or one with a `v` prefix, so this package's tags are
`v{version}`, while the other packages of this repository use their own
prefixes (`js-v*` for npm, see [Publishing](../js/README.md#publishing)).

From 0.3.0 on, this package is released together with every other package of
this repository, with the same version number, even when it has no changes
since the previous release. The version, the release order, and the tags each
release puts on one commit are set in
[Versioning and releases](../CONTRIBUTING.md#versioning-and-releases). For
this package:

1. The package has no version number in its sources, so the release's version
   bump changes nothing here.
2. The merge commit on `main` gets the tag `v{version}`, for example `v0.3.0`,
   next to the tags of the other packages.
3. The [`release-apple.yml`](../.github/workflows/release-apple.yml) workflow
   checks that the tag is a semantic version, builds and tests the package on
   macOS, builds it for iOS, and creates the GitHub Release
   `SlimBridge {version} (Swift)`, with notes generated from the pull
   requests merged since the previous `v*` tag. A version with a pre-release
   part, such as `0.3.0-beta.1`, becomes a GitHub pre-release.

A pushed tag is what SwiftPM resolves even if the workflow fails, so check the
package before tagging, and do not move or delete a tag once it is pushed:
SwiftPM caches resolved versions, and apps pin them in `Package.resolved`.
Fix a bad release with a new version instead.

## Third-party notices

The macro target (`SlimBridgeMacroImplementation`) contains tables derived
from the Unicode Character Database. The Unicode license notice is in
[THIRD-PARTY-NOTICES.md](../THIRD-PARTY-NOTICES.md). The macro target is a
compiler plugin that runs at build time, and it is not linked into apps.
