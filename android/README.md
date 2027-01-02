# android

The Android adapter, built on the platform WebView through
[`androidx.webkit`](https://developer.android.com/jetpack/androidx/releases/webkit)
(Kotlin, Gradle build).

The minimums and the project layout below were decided in
[#34](https://github.com/ProjectFlora/SlimBridge/issues/34); the adapter's
core was added in [#35](https://github.com/ProjectFlora/SlimBridge/issues/35).

Getting started: [docs/guides/getting-started-android.md](../docs/guides/getting-started-android.md).
API reference: [projectflora.github.io/SlimBridge/android/](https://projectflora.github.io/SlimBridge/android/).

## Status

The page calls methods that the app registers in Kotlin, and the app sends
events and calls to the page (`Bridge.emit` and `Bridge.call`), following
[the protocol spec](../spec/protocol.md). The [conformance suite](../conformance/README.md)
runs against this adapter in a real WebView on an emulator
([Conformance](#conformance)). The package is on Maven Central as
`net.project-flora:slimbridge` from 0.4.0
([Publishing](#publishing)). Not yet available:

- A native-side listener API for events the page sends. Events that the page
  sends to the native side are dropped, as events with no listener

## Example app

[`examples/android/`](../examples/android/) is a small app that shows the
adapter at work: a call from the page, an event to the page, and a call the
app makes to a method the page registered, in one activity with a WebView.
Its Gradle build includes this build through a composite build, so it always
compiles against these sources, and CI assembles it on every change.

## Protocol versions

This package supports SlimBridge protocol version **1**
(`Bridge.protocolVersions` is `[1]`). See
[Protocol versions and package versions](../spec/protocol.md#132-protocol-versions-and-package-versions).

## Usage

```kotlin
import net.projectflora.slimbridge.AllowedOrigins
import net.projectflora.slimbridge.Bridge
import net.projectflora.slimbridge.BridgeError
import net.projectflora.slimbridge.ErrorCode
import net.projectflora.slimbridge.JsonNumber
import net.projectflora.slimbridge.JsonObject
import net.projectflora.slimbridge.JsonString

class BrowserActivity : AppCompatActivity() {
    // Keep the bridge next to the web view, for as long as the web view uses it.
    private val bridge = Bridge(
        Bridge.Options.Builder()
            .setOnDiagnostic { Log.w("SlimBridge", it.toString()) }
            .build(),
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val webView = WebView(this)
        webView.settings.javaScriptEnabled = true
        setContentView(webView)

        if (!Bridge.isSupported()) {
            // The installed WebView is too old: show a fallback instead.
            return
        }
        bridge.register("math.add") { params ->
            val a = (params["a"] as? JsonNumber)?.toIntOrNull()
            val b = (params["b"] as? JsonNumber)?.toIntOrNull()
            if (a == null || b == null) throw BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: a and b must be integers")
            JsonNumber.of(a + b)
        }
        bridge.register("device.getInfo") { JsonObject("model" to JsonString(Build.MODEL)) }
        bridge.setAllowedOrigins("math", AllowedOrigins.Origins(setOf("https://app.example")))
        bridge.setAllowedOrigins("device", AllowedOrigins.Origins(setOf("https://app.example")))
        bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://app.example")))
        bridge.attach(webView, setOf("https://app.example"))   // before loading the page
        webView.loadUrl("https://app.example/")
    }

    override fun onDestroy() {
        bridge.detach()
        super.onDestroy()
    }
}
```

In the page:

```js
const sum = await SlimBridge.bridge.call('math.add', { a: 1, b: 2 }); // 3
```

The app can also send events to the page and run methods the page registers,
once the page has connected and while its origin is on the [delivery
allowlist](#delivery-to-the-page). `emit` is fire and forget; `call` is
`suspend` and main-thread only, so it runs in a coroutine:

```kotlin
bridge.emit("network.statusChanged", JsonObject("online" to JsonBool.TRUE))
lifecycleScope.launch { // on the main thread
    val position = bridge.call("page.getScrollPosition") // -32001 after 30 s
}
```

```js
SlimBridge.bridge.handle('page.getScrollPosition', () => ({ y: window.scrollY }));
SlimBridge.bridge.on('network.statusChanged', (data) => console.log(data.online));
```

The bridge injects the [JS shim](#js-shim), so the page needs no npm package.

### API

Every method must be called on the main thread; the others throw
`IllegalStateException`.

The bridge parses the page's messages on a background thread of its own, and
then handles them, in order, on the main thread. If more wait than the limit
allows (16 MiB in total, or `maxMessageSize` if that is larger, and 65,536
messages), the next message is dropped and reported to `onDiagnostic`
(`PARSE_QUEUE_FULL`, spec §10.2).

- `Bridge(options)`. One bridge serves one web view, and is attached once.
  `Bridge()` uses the defaults. To change an option, build a `Bridge.Options`
  with `Bridge.Options.Builder()`, one `set` method per option (such as
  `setMaxMessageSize`), and `build()`:
  - `maxMessageSize`: the size limit in UTF-8 bytes, at least 1 MiB (the
    default, `Bridge.DEFAULT_MAX_MESSAGE_SIZE`). Use the same limit on the
    page's bridge.
  - `injectsShim`: `true` (the default) injects the JS shim into every page
    the origin rules match. Set it to `false` for pages that bundle the
    `slimbridge` npm package.
  - `onDiagnostic`: receives protocol problems (`Diagnostic`, with a `kind`,
    a `message`, and the underlying `cause`), on the main thread. Nothing
    reported there reaches the page. A `RuntimeException` it throws is
    ignored, so that message handling always continues.

  **Upgrading from 0.7.0 or earlier**: this is a breaking change.
  `Bridge.Options` has no public constructor anymore, so that a later version
  can add an option without breaking compiled apps. Replace
  `Bridge.Options(injectsShim = false)` with
  `Bridge.Options.Builder().setInjectsShim(false).build()`, and the other
  options in the same way. The defaults did not change.
- `register(method) { params -> result }`: registers the handler for a
  method name (`module.member`, lowerCamelCase segments, at most 128
  characters). It throws `BridgeRegistrationException` (with a `reason` of
  `INVALID_NAME`, `RESERVED_NAME`, or `ALREADY_REGISTERED`) for an invalid
  name, a name in the reserved `slimbridge` module, or a name that already
  has a handler.
  - The handler is a `suspend (JsonObject) -> JsonValue`. It receives
    `params`, an empty `JsonObject` when the page sent none, and returns the
    result; return `JsonNull` for a method that returns nothing.
  - It starts on the main thread. Move blocking work off it, for example
    with `withContext(Dispatchers.IO)` if the app uses kotlinx.coroutines
    (the library itself depends only on the Kotlin standard library, so it
    starts handlers with `startCoroutine`, not in a `CoroutineScope`). The
    response is sent from the main thread when the handler returns, wherever
    it resumed.
- `unregister(method)`: removes a handler. Later requests get -32601.
- `emit(event, data)`: sends an event to the page (spec §6). Fire and forget:
  it returns when the event is queued or handed to the page, not when the page
  received it. An event made before the page is known to be connected waits in
  the queue and is sent, in order, once it is (see
  [How it works](#how-it-works)). Omit
  `data` for no `data` member, or pass `JsonNull` for an explicit `null`. It
  throws `IllegalArgumentException` for an invalid or reserved event name, and
  `BridgeError` -32003 when the event is over the size or depth limit (it is
  then not sent, and reported to `onDiagnostic` as `EVENT_TOO_LARGE`). An event
  to a page whose origin is not on the
  [delivery allowlist](#delivery-to-the-page) is dropped and reported
  (`DELIVERY_ORIGIN_NOT_ALLOWED`).
- `call(method, params, timeout)`: runs a method the page registered (with
  `SlimBridge.bridge.handle`) and returns its result (spec §9.3). It is
  `suspend`. The request is sent when the page is known to be connected; a call
  made before that waits in the queue and is sent, in order, once it is (see
  [How it works](#how-it-works)). The timeout runs from when the call was made, even while it is
  queued: `null` is the 30 second default, `Duration.ZERO` disables it. It is
  settled by the page's response, by the timeout (-32001), or with -32004 when
  the page goes away, the bridge detaches, or the page's origin is not on the
  [delivery allowlist](#delivery-to-the-page). It throws `IllegalArgumentException`
  for an invalid or reserved method name, a `params` that is not an object, or a
  negative `timeout`, and `BridgeError` for -32003, the page's error object,
  -32001, or -32004. Cancelling the calling coroutine does not settle the call;
  bound the wait with `timeout` instead.
- `setAllowedOrigins(module, allowed)`: sets which origins may call a module's
  methods (see [Origins and frames](#origins-and-frames)).
  `AllowedOrigins.Origins(setOf(...))` lists exact origins;
  `AllowedOrigins.AnyOrigin` allows every origin. It replaces the module's
  previous allowlist. It throws `BridgeRegistrationException` for a module
  name that is not one lowerCamelCase segment (`INVALID_MODULE`), for
  `slimbridge` (`RESERVED_NAME`), or for an entry that is not an origin
  (`INVALID_ORIGIN`); the allowlist does not change then.
- `removeAllowedOrigins(module)`: removes a module's allowlist, so that no
  origin may call it. Returns whether the module had one.
- `setDeliveryAllowedOrigins(allowed)`: sets the origins of the pages that
  `emit` and `call` deliver to (see
  [Delivery to the page](#delivery-to-the-page)). It is closed by default:
  until an allowlist is set, no event or call reaches the page. It takes the
  same `AllowedOrigins` values as `setAllowedOrigins` and replaces the previous
  delivery allowlist. It throws `BridgeRegistrationException` for an entry that
  is not an origin (`INVALID_ORIGIN`); the allowlist does not change then.
- `removeDeliveryAllowedOrigins()`: removes the delivery allowlist, so that no
  event or call reaches the page until one is set again. Returns whether there
  was one.
- `attach(webView, allowedOriginRules)`: adds the `slimbridge` web message
  listener (`window.slimbridge` in the page) and the shim, as a
  document-start script, for the pages whose origin matches the rules (see
  [Origins and frames](#origins-and-frames)). Pages that start loading after
  the call get the shim; reload a page that is already loaded. It throws
  `WebViewNotSupportedException` (with `missingFeatures`) when the installed
  WebView lacks a [required feature](#required-webview-features),
  `IllegalArgumentException` for an empty or invalid set of rules or when
  the web view already has a `slimbridge` listener (another bridge), and
  `IllegalStateException` when the bridge was attached before. Nothing is
  attached when it throws.
- `detach()`: removes the bridge's listener and its shim script from the web
  view, so pages can no longer reach the native side. A page that is already
  loaded keeps its shim, which no longer gets answers. A request whose
  handler is still running gets no reply. A detached bridge cannot be
  attached again; calling `detach()` twice is a no-op. Detach before
  destroying the web view, or before attaching another bridge to it.
- `pageStarted()`: tells the bridge that a new main-frame page began. Call it
  from your `WebViewClient.onPageStarted`, which the platform calls once for
  each main frame load. The previous page is then gone as far as the protocol
  is concerned
  (spec §13.6): its outstanding and queued calls are rejected with -32004
  (Not connected), and its queued events are dropped and reported as
  `EVENT_DROPPED`. The bridge otherwise learns of a new page only when it
  posts a message on the channel, so a navigation or reload to a page without
  one (an origin outside the `attach` rules, a page that does not use the
  shim, an error page) would leave the previous page's calls waiting for
  their timeout; without this call, the call's `timeout` remains the backstop.
  Calling it before any page has posted, or after `detach()`, does nothing.
  `onPageStarted` and a page's first channel message have no documented
  order, so a page (including the first one) may post before this call
  announces it. To tell that page from the previous one, the call reads the
  web view's current URL and matches it against the `attach` rules: a page
  outside them gets neither the shim nor the channel, so it never posts. When
  the previous call announced such a page and a page posted since, the posted
  page is the page being announced, and the call leaves it alone with its
  channel. The call also does nothing on its first call, or when two or more
  pages posted since the previous call. A page inside the rules that never
  posted (one without the shim, an error page) stays ambiguous: the call
  cannot tell it from the page being announced, and retires the page that
  posted. Calls made before such a hook then fail with -32004, calls made
  after it wait for their timeout, and the page's own messages stay
  unanswered until it reloads. In the normal order, the call retires the
  previous page.
- `Bridge.isSupported()`: whether the installed WebView has every required
  feature. Check it before attaching to choose a fallback.
- `Bridge.protocolVersions`: the protocol versions the package supports.

`JsonValue` is the JSON type of `params`, results, and `BridgeError.data`:
`JsonNull`, `JsonBool`, `JsonNumber`, `JsonString`, `JsonArray` (a `List`),
and `JsonObject` (a `Map`, in insertion order). Numbers keep their JSON text
(`JsonNumber.text`), so no precision is lost; read them with `toIntOrNull()`,
`toLongOrNull()`, `toDouble()`, or `toBigDecimal()`, and make them with
`JsonNumber.of(...)`. `JsonValue.parse(text)` and `toJsonText()` read and
write JSON text with the bridge's own rules. To use typed classes, convert
between `JsonValue` and your types in the handler, or go through the JSON
text with the serialization library of your choice.

### Origins and frames

The bridge is closed by default. A request reaches a handler only when all of
the following hold:

- It comes from the **main frame**. The shim is injected into every frame
  whose origin matches the platform rules (the platform API has no
  main-frame-only option), but every request from a subframe, the handshake
  included, is answered with -32000
  (`Origin not allowed: only the main frame may use the bridge`) and reported
  to `onDiagnostic` (`NOT_MAIN_FRAME`). The handler never runs, and the
  subframe's bridge becomes `unavailable`.
- Its origin passes two origin checks:
  - The platform rules given to `attach`. They use the syntax of
    `WebViewCompat.addWebMessageListener`: a scheme and a host, with an
    optional port (`https://app.example`, `https://app.example:8443`), where
    a host may start with `*.` to match its subdomains. Pages from other
    origins get neither the shim nor `window.slimbridge`, so nothing they do
    reaches the native side. Avoid `"*"`, which opens the bridge to any
    content the web view loads: native functionality is then reachable from
    every page, including pages the user navigates to.
  - The per-module allowlist set with `setAllowedOrigins`. The main frame's
    origin must be on the allowlist of the method's **module**, the first
    segment of its name (`math` for `math.add`).
    - A module without an allowlist, or with an empty one, is not callable
      from any origin.
    - Entries are exact origins, written `scheme://host` or
      `scheme://host:port` (a trailing `/` is accepted). There are no
      wildcards: `https://app.example` does not allow `http://app.example`,
      `https://www.app.example`, or `https://app.example:8443`. Scheme and
      host are compared in lowercase, and the scheme's default port (80 for
      `http`, 443 for `https`) may be written or left out. Custom schemes
      (such as `app://local`) work the same way: the platform reports their
      hosts in lowercase too, so a page at `app://Local/` has the origin
      `app://local`. A page whose URL has an explicit `:0` port is a
      different origin, which no entry matches. Give internationalized host
      names in their ASCII (`xn--`) form. IP addresses are compared in the
      form the URL Standard serializes them, so `http://127.1` matches
      `http://127.0.0.1` and `http://[0:0:0:0:0:0:0:1]` matches
      `http://[::1]`.
    - Opaque origins (a page loaded without a base URL, `about:blank`,
      `data:`, `file:`) match no entry. They are reported as `null`.
    - `AllowedOrigins.AnyOrigin` opts a module out of the check: any origin,
      opaque ones included, may call it. Use it only for modules that are safe
      to expose to any web content, never for modules that handle credentials
      or tokens.

A refused request is answered with -32000 (`Origin not allowed: <origin>`, or
`Origin not allowed: only the main frame may use the bridge`) and reported to
`onDiagnostic` (`ORIGIN_NOT_ALLOWED` or `NOT_MAIN_FRAME`). The handler never
runs. The origin check comes before the method lookup, so a refused page gets
-32000 for methods that do not exist too, and cannot learn which ones do.

The handshake (`slimbridge.hello`) is not subject to allowlists: the main
frame of any origin connects, and then gets -32000 for each module that does
not allow it. A request before the handshake completes gets -32004, whatever
its origin.

### Delivery to the page

The other direction is closed by default too (spec §12.1). `emit` and `call`
reach the page only while the origin of the page in the main frame is on the
**delivery allowlist**, set with `setDeliveryAllowedOrigins`. The `attach`
rules say which pages may use the bridge; the delivery allowlist says which of
them may receive the app's data. The two are separate because the `attach`
rules may have wildcards: with `https://*.example.com`, a page on any subdomain
connects, and can listen for events and register handlers.

- The entries follow the same rules as a module's allowlist
  ([Origins and frames](#origins-and-frames)): exact origins without
  wildcards, or `AllowedOrigins.AnyOrigin`. An opaque origin matches only
  `AnyOrigin`.
- A refused event is dropped. A refused call fails with -32004
  (`Not connected`), and its request is never sent. Both are reported to
  `onDiagnostic` (`DELIVERY_ORIGIN_NOT_ALLOWED`). A message that `onDiagnostic`
  sends while it handles that report is refused without another report.
- The check runs when a message is sent. A queued message is checked when the
  queue is sent, so a change of the allowlist applies to it too.
- The handshake and the responses to the page's requests are not restricted.
- The `attach` rules stay the outer limit: a page outside them has no channel,
  so nothing reaches it, even with `AnyOrigin`.

**Upgrading from 0.7.0 or earlier**: this is a breaking change. Those versions
delivered events and calls to every page that matches the `attach` rules. An
app that uses `emit` or `call` must now set the allowlist. Name the origins
that need the app's data, or keep the earlier behavior with:

```kotlin
bridge.setDeliveryAllowedOrigins(AllowedOrigins.AnyOrigin)
```

### Errors

When the page calls the app, the page receives:

| What happens | The page receives |
|---|---|
| The handler throws a `BridgeError` | That error object (`code`, `message`, `data`) as is |
| The handler throws any other exception | -32603 `Internal error`, without details; the exception goes to `onDiagnostic` (`HANDLER_ERROR`) |
| The response is larger than the size limit, or nested deeper than 512 levels | -32003 `Message too large` |
| No handler for the method, or a `slimbridge.*` method | -32601 `Method not found` |
| `params` is present but not an object | -32602 `Invalid params` |
| The `method` is not a valid name, or the request has members of several kinds | -32600 `Invalid message` |
| A request before the page's handshake completes | -32004 `Not connected` |
| A request from a frame other than the main frame | -32000 `Origin not allowed: only the main frame may use the bridge` |
| A request for a module whose allowlist does not include the main frame's origin, or that has no allowlist | -32000 `Origin not allowed: <origin>` (`null` for an opaque origin) |

A handler that rejects its parameters throws
`BridgeError(ErrorCode.INVALID_PARAMS, ...)` itself. `BridgeError.message`
and `data` reach the web content, so they must not contain secrets. Use
codes outside -32768..-32000 for application errors (positive codes are
recommended); `ErrorCode` lists the reserved ones.

### How it works

- JS → native: the shim's bridge posts each message with
  `window.slimbridge.postMessage(text)`, which reaches the bridge's
  `WebMessageListener` on the main thread with the sender's origin, whether
  it is the main frame, and the frame's `JavaScriptReplyProxy`.
- Native → JS: the response to a request goes back over the reply proxy of
  the frame that sent it (`replyProxy.postMessage(text)`), which the page
  receives as a `message` event of `window.slimbridge`. The message is
  passed as data, never as script source. Events and calls the app starts
  (`Bridge.emit`, `Bridge.call`) reach the page the same way: the bridge
  keeps the current main-frame page's reply proxy and posts to it. A message
  made before the page is known to be connected waits in a queue and is sent,
  in order, once it is (spec §13.6).
- The connection check (spec §13.4): after every hello result, the bridge
  sends the page a `slimbridge.ping` request. The page is known to be
  connected when it answers with anything but -32004 (the page's bridge
  answers -32601), or sends a request or an event of its own from the main
  frame. After a -32004 answer, the bridge asks the page to start its
  handshake again, at most 3 times; then queued and new calls fail with
  -32004, and events are dropped and reported (`EVENT_DROPPED`), until the
  page shows that it is connected.
- Calls the app makes (`Bridge.call`) are settled by the page's response, by
  their timeout (30 seconds by default, spec §9.3), or with -32004 (Not
  connected) when the page goes away or the bridge detaches. Cancelling the
  calling coroutine does not settle the call: the platform coroutine API
  offers no cancellable suspension, so bound the wait with the call's
  `timeout` instead.
- Pages: each JavaScript context has its own reply proxy, and a navigation
  or a reload makes a new one. The bridge keeps the handshake state (the
  version fixed by the first hello result, spec §13.4) per main-frame proxy,
  so a new page starts a new handshake. When a page goes away, its outstanding
  and queued calls are rejected with -32004 and its queued events are dropped
  and reported (spec §13.6). A page whose successor posts on the channel is
  seen to go away by that first message; a page whose successor has no channel
  is seen only by the host, which reports the new page's start with
  `pageStarted()` (see [API](#api)).
- `slimbridge.ready` (spec §13.4): the native side can reach a page only
  through a reply proxy, which it gets with the page's first message. It
  sends `slimbridge.ready` once per page, right after answering that first
  message. A page whose first message was its hello is already connected
  and ignores it.
- Messages are parsed by a strict JSON parser that detects duplicate member
  names at any depth (spec §2), comparing names by their exact UTF-16 code
  units (lone surrogates included) as JavaScript does, and limits nesting to
  512 levels (the minimum the protocol requires, spec §10). A message larger
  than `maxMessageSize` is dropped before it is parsed.
- Integer fields (hello `versions`) are read by value, as `Number.isInteger`
  does: `1.0` and `1e0` are the integer 1.
- The protocol logic (`BridgeCore`) has no Android types, so the JVM unit
  tests cover it without a device.

### Why the host reports page changes

`pageStarted()` stays the way the bridge learns that a page began. The
adapter does not use `NavigationListener`
(`WebViewCompat.addNavigationListener`). This was decided in
[#257](https://github.com/ProjectFlora/SlimBridge/issues/257), for these
reasons:

- It would not replace an undocumented order with a documented one. Its
  reference does not say how its callbacks are ordered relative to web
  messages, and a `JavaScriptReplyProxy` does not tell which `Page` it
  belongs to
- It was no better in tests. On WebView 149, the first message of a new page
  always came after both `onPageStarted` and `onNavigationCompleted`. With a
  direct executor, messages from the previous page also came after
  `onNavigationCompleted`
- It needs WebView 146 or later, so `pageStarted()` would have to stay as the
  fallback, and there would be two mechanisms to maintain

The order seen in those tests is the behavior of one WebView version, not a
promise, so `pageStarted()` keeps its rules for a page that posts first.

Reopen the decision if `androidx.webkit` ties a web message to its `Page` or
documents the order, or if a page is seen to post before `onPageStarted`.

## Declaring modules with annotations

Instead of registering handlers by hand, an app can declare a module with
annotations, and a KSP processor generates the registration code and the
module's method definition file
([spec/method-definitions.md](../spec/method-definitions.md)) (#55):

```kotlin
@SlimBridgeModule("sensor")
object SensorModule {
    enum class Unit { CELSIUS, FAHRENHEIT }
    data class Reading(val value: Double, val unit: Unit)

    @SlimBridgeMethod
    fun reading(params: Reading): String = ...      // registered as sensor.reading

    @SlimBridgeMethod("ping")
    fun ping()                                      // void: answers null

    @SlimBridgeEvent("calibrationFailed")
    fun calibrationFailed() {}                      // never called; an emit helper is generated
}
```

The processor generates one object per module, named `{TypeName}Slimbridge`,
in the module's package, with the module type's visibility:

- `register(bridge: Bridge)` registers every method, all-or-nothing: if the
  bridge refuses a name (one already has a handler), the handlers this call
  installed are unregistered before the exception propagates, so the caller's
  own handler stays and a retry after the conflict clears succeeds. The
  generated handlers decode `params` with the safe-cast pattern the [API](#api)
  docs show by hand: a missing or mistyped member answers -32602 carrying the
  member's path, a void method answers `null`, and a no-param method ignores
  `params`.
- One `emit{Member}(bridge, ...)` helper per event sends the encoded payload;
  an event without a payload omits the `data` member. The helper's visibility
  is the narrower of the generated object's and the payload type's: an
  internal payload type (directly, or nested in a type argument) keeps the
  helper `internal`, so its signature never exposes an internal type.

The module must be an `object` that is not `private` or local (the generated
handlers capture no instance, and the generated file must be able to name the
module), and methods and events are its member functions; a method must not be
`private` or `protected`, which the generated file cannot call, nor a member
extension, whose receiver the generated handler cannot supply. A method takes
no parameter or exactly one — a record (a `data class`) or a map; an event
function returns `Unit` and takes no parameter or one payload. A record's
members must not be `private` or `protected`, and its primary constructor must
not be `private` or `protected`: the generated encoder reads the members, and
the decoder constructs the record, from its own file. Member names follow the
protocol's rules, and a type the method
definition format cannot describe is a compile-time error, so a malformed
declaration never reaches the wire. Two modules in one package may not
generate the same registration name: the name comes from the module object's
own name, so two same-named nested objects (`First.Api` and `Second.Api` in
one package) collide, and both declarations are a compile-time error.

### Enum wire values

KSP2 cannot read an enum entry's constructor arguments, so an enum's wire
values come from per-entry annotations: `@SlimBridgeEnumValue("celsius")`
marks a string enum — an entry without the annotation is named by its own
entry name — and `@SlimBridgeEnumIntValue(0)` marks an integer enum, which
needs the annotation on every entry. Every entry of one enum carries the same
kind, values are unique within the enum, and integer values stay within the
safe-integer range (2^53−1).

### Applying the processor in an app build

The annotations ship in the `slimbridge` library. The processor
(`slimbridge-processor`) is a build-time tool — it is never in the AAR or an
app's runtime — and runs over the app's sources with
[KSP](https://kotlinlang.org/docs/ksp-overview.html):

```kotlin
// app/build.gradle.kts
plugins {
    id("com.android.application")
    id("com.google.devtools.ksp")
}

dependencies {
    implementation("net.project-flora:slimbridge:1.0.0")
    ksp("net.project-flora:slimbridge-processor:1.0.0")
}
```

The processor is on Maven Central from 0.7.0. Use the same version for both
dependencies: the processor generates code against the library of its own
release. To build against a checkout of this repository instead, add
`includeBuild("path/to/slimbridge/android")` to `settings.gradle.kts`; Gradle
then substitutes its projects for these coordinates.

The generated registration object is compiled with the app; call
`SensorModuleSlimbridge.register(bridge)` where the hand-registered module
would be registered, and use the `emit` helpers to send events.

### The emitted method definitions

For each module the processor emits `{module}.json` into the KSP generated
resources directory (`build/generated/ksp/.../resources/slimbridge/{module}.json`).
By the convention of
[spec §10](../spec/method-definitions.md#10-placement-in-an-apps-build), copy
the emitted files into a definitions directory under source control — `slimbridge/`
at the repository root, by convention — which is the TypeScript generator's
input. The files are build-time artifacts: they are never bundled into web
content or sent over the bridge.

## Minimums

| Requirement | Minimum |
| --- | --- |
| Android | 10 (API level 29, `minSdk = 29`) |
| `androidx.webkit` | 1.18.0 |
| WebView features | `WEB_MESSAGE_LISTENER` and `DOCUMENT_START_SCRIPT` |
| Android System WebView | Chromium 101 or later — the oldest release that passes the feature check ([#121](https://github.com/ProjectFlora/SlimBridge/issues/121)) |

### Android 10 (API level 29)

- Chromium 139 set its minimum to Android 10 (API level 29)
  ([chromium-dev announcement](https://groups.google.com/a/chromium.org/g/chromium-dev/c/vEZz0721rUY)),
  and current Android System WebView releases need Android 10 or later. On
  Android 8 and 9 the WebView stopped at Chromium 138 and no longer gets
  security fixes. The bridge exposes native functionality to web content, so
  it does not support Android versions whose WebView no longer gets security
  fixes. This is the same rule as the Apple minimums
  (see [Supported platforms](../README.md#supported-platforms))
- The API floor does not decide the minimum: `androidx.webkit` 1.16 and later
  need only API level 24
- Rejected: API level 24 (the `androidx.webkit` floor) and API level 26. Both
  reach more devices, but include WebViews without security fixes, and widen
  the range of JavaScript engines the [`js/`](../js/) shim must run on

Like the Apple minimums, this is a deployment minimum, not a security patch
level. The WebView updates through Google Play independently of the OS, so a
device on Android 10 or later can still run an outdated WebView. Keep the
Android System WebView up to date.

The minimum follows Chromium's supported Android versions, so it is rechecked
before each major or minor release and whenever Chromium drops another Android version.

### `androidx.webkit` 1.18.0

The library depends on `androidx.webkit` 1.18.0, the current stable release
(its own `minSdk` is 24, below the library's). The APIs the adapter needs are
older (`WEB_MESSAGE_LISTENER` was added in 1.3.0, `DOCUMENT_START_SCRIPT` in
1.9.0), but depending on an older release would only widen the range to test.
Gradle resolves the highest version that any dependency requests, so this is a
floor for apps, not a pin.

`androidx.webkit` and the Kotlin standard library are the only runtime
dependencies. Both are part of Android's standard WebView and Kotlin stack, as
the "no third-party runtime dependencies" rule allows.

### Required WebView features

The adapter needs two features of the installed WebView:

- `WEB_MESSAGE_LISTENER` (`WebViewCompat.addWebMessageListener`): carries
  messages from the page, with the sender's origin and a reply proxy for the
  sending frame. The per-module origin allowlist depends on that origin
- `DOCUMENT_START_SCRIPT` (`WebViewCompat.addDocumentStartJavaScript`):
  registers the shim to run before page scripts in frames that match the
  injection origin rules and begin loading after registration. Attach before
  navigating, or reload an already loaded page to make the shim available there

The WebView updates independently of the OS, so the adapter checks the
features at run time, with `WebViewFeature.isFeatureSupported`, instead of
relying on the API level.

The check also fixes the shim's engine floor
([#121](https://github.com/ProjectFlora/SlimBridge/issues/121)): the oldest
WebView that passes it is Chromium 101. `androidx.webkit` checks
the feature strings `WEB_MESSAGE_LISTENER` and `DOCUMENT_START_SCRIPT:1`, and
no WebView before 101 reports `DOCUMENT_START_SCRIPT:1` — it is absent,
carries a `:dev` suffix, or goes by another name. The shim's newest
requirement is the `??=` syntax (Chromium 85); its former newest built-in,
`Object.hasOwn` (Chromium 93), was replaced for the WebView2 floor
([#181](https://github.com/ProjectFlora/SlimBridge/issues/181)), so every
WebView the adapter accepts can run the shim, and no separate
WebView version floor is needed. The factory WebView of Android 10
(Chromium 74) fails the check and is refused before the shim runs. Recheck
this floor when Chromium or `androidx.webkit` changes those feature strings.

### When a feature is missing

The adapter fails closed:

- Attaching the bridge to a WebView that lacks either feature throws a
  dedicated exception. The bridge is never half attached
- A static support check (`isSupported()`) lets the app find this out before
  attaching, and choose its own fallback (for example, a page without native
  features, or a prompt to update the WebView)
- The adapter never falls back to `addJavascriptInterface` or to injecting the
  shim with `evaluateJavascript`. They do not tell the native side which origin
  sent a message, so the origin allowlist could not be enforced

The exception is `WebViewNotSupportedException`, and the check is
`Bridge.isSupported()` (see [API](#api)).

## Project layout

```
android/
├── settings.gradle.kts         # the Gradle build root for the adapter
├── build.gradle.kts
├── gradle/
│   ├── libs.versions.toml      # AGP, Kotlin, and dependency versions
│   └── wrapper/
├── gradlew, gradlew.bat
├── slimbridge/                 # the library module (an Android library, AAR)
│   ├── build.gradle.kts
│   └── src/
│       ├── main/
│       │   ├── assets/slimbridge/slimbridge.js   # the JS shim (generated)
│       │   └── kotlin/
│       ├── test/               # unit tests
│       └── androidTest/        # instrumented WebView tests
└── slimbridge-processor/       # the annotation processor (#55): a KSP processor,
    ├── build.gradle.kts        # a build-time tool, never in the AAR
    └── src/
        ├── main/               # analyzer, type resolver, code generators
        └── test/               # kctfork golden and diagnostic tests
```

- `android/` is a Gradle build root of its own, so the Android build stays out
  of the other platforms' way (the repository root already holds the SwiftPM
  manifest). Build from `android/`: `./gradlew build`
- One library module, `slimbridge`, and one build-time module,
  `slimbridge-processor` (#55, "Declaring modules with annotations")
- The Kotlin package and the Android namespace are `net.projectflora.slimbridge`
  (#35), following the convention of other Project Flora libraries
  (`net.project-flora` has a `-`, which a package name cannot contain)
- The Maven coordinates are `net.project-flora:slimbridge` (#177), matching
  the Maven group of the other Project Flora libraries and the verified
  Central Portal namespace. The first decision (#39) used `net.projectflora`;
  nothing had shipped, so the group changed before the first publish
  (see [Publishing](#publishing))

### Toolchain

| Tool | Version |
| --- | --- |
| Android Gradle Plugin (AGP) | 9.5 (9.5.3, the current stable release) |
| Kotlin | AGP 9's built-in Kotlin support, so the compiler is the Kotlin Gradle Plugin version AGP depends on |
| Kotlin language and API version | 2.2 |
| JDK | 17 (Gradle toolchain) |
| `compileSdk` | The highest stable API level that the AGP release supports (37 for AGP 9.5) |
| Gradle | 9.9.4 (the wrapper in `android/`) |
| Javadoc jar | AGP's built-in Dokka, via `withJavadocJar()` ([Publishing](#publishing)) |

- AGP 9 builds Kotlin itself, so the module does not apply the separate
  `org.jetbrains.kotlin.android` plugin
- The Kotlin language and API version are set to 2.2, the oldest Kotlin Gradle
  Plugin that AGP 9 supports, so that apps on Kotlin 2.2 or later can use the
  library
- `libs.versions.toml` holds every version, so that updates touch one file

## Development

```sh
cd android
./gradlew build                      # compile, lint, JVM unit tests, AAR
./gradlew connectedDebugAndroidTest  # instrumented WebView test (emulator or device)
```

`./gradlew build` also compares the public API of both modules with the
committed listings in `*/api/`. After an intended change, run
`./gradlew updateApiListing` and commit the result
([docs/public-api.md](../docs/public-api.md)).

The instrumented test (`src/androidTest/`) loads pages from the test APK's
assets through `WebViewAssetLoader`, at `https://appassets.androidplatform.net`,
so it needs no network. It needs a device whose Android System WebView passes
the adapter's feature check (Chromium 101 or later); the factory WebView of
the API 29 image (Chromium 74) fails it (see
[#121](https://github.com/ProjectFlora/SlimBridge/issues/121)). The
`ci-android` workflow runs `./gradlew build` and the instrumented test on an
API 35 emulator.

### Coverage

The JVM unit tests are measured with
[Kover](https://kover.io), and the debug variant's report is uploaded to
Codecov with the `android` flag (#188). To generate the reports locally, run
the report task of the same Gradle invocation that runs the tests; it reuses
their results instead of running the suite twice:

```sh
cd android
./gradlew :slimbridge:koverHtmlReportDebug   # HTML report under slimbridge/build/reports/kover/htmlDebug/
./gradlew :slimbridge:koverXmlReportDebug    # the XML report CI uploads (slimbridge/build/reports/kover/xml/report-debug.xml)
```

What the measurement covers, the instrumented-test decision, and the measured
CI overhead are recorded in [docs/coverage.md](../docs/coverage.md).

## Conformance

[`ConformanceTests`](slimbridge/src/androidTest/kotlin/net/projectflora/slimbridge/ConformanceTests.kt)
runs the shared [conformance suite](../conformance/README.md) against this
adapter: the runner page (`conformance/runner/`) in a real WebView, with the
adapter and the [native test API](../conformance/README.md#native-test-api)
(`ConformanceNative`) as the native side. It needs a device or emulator whose
Android System WebView can run the shim (API 35 in CI).

```sh
cd android
# Every instrumented test, the conformance suite included:
./gradlew connectedDebugAndroidTest
# Just the conformance suite:
./gradlew connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=net.projectflora.slimbridge.ConformanceTests
```

The harness (`ConformanceHarness`) bundles the runner and the case files into
the test APK's assets and serves them through `WebViewAssetLoader`, at
`https://appassets.androidplatform.net`. On Android the platform channel only
exists for a page loaded after the web message listener is registered, so for
an `afterLoad` case it registers the listener — with the native side's
`slimbridge.ready` held back (`Bridge.attachForConformance` and
`sendReadyForConformance`, test-only hooks) — before the load, waits for the
case transport to find the channel, and then releases the ready signal. That
is the Android analogue of the Apple adapter's ready hold.

The suite offers neither the `nativeEvents` nor the `nativeVersions`
[capability](../conformance/README.md#capabilities): the adapter has no native
event listener and a fixed `[1]` version list, so the cases that require them
are reported `skipped`.

The `ci-conformance` workflow runs the suite on an API 35 emulator. The test
writes its report to `files/conformance-report.json` on the device; because the
emulator has its own file system and the app is uninstalled after a run, CI
pulls the report while the app is still installed, validates it, uploads it as
`conformance-report-android.json`, and fails on any failed case.

## Publishing

The library publishes to Maven Central as `net.project-flora:slimbridge`, and
the [annotation processor](#applying-the-processor-in-an-app-build) as
`net.project-flora:slimbridge-processor` from 0.7.0 (#308). Both go up in one
deployment, with one version, so a release never publishes only one of them.
The library's coordinates were decided in #177, replacing the first decision in
[#39](https://github.com/ProjectFlora/SlimBridge/issues/39). The Maven group
`net.project-flora` matches the other Project Flora libraries and the
verified Central Portal namespace; the Kotlin package and Android namespace
stay `net.projectflora.slimbridge` (see
[Project layout](#project-layout)); the artifact name matches the other
packages (`slimbridge` on npm, `SlimBridge` in SwiftPM). The package is on
Maven Central from 0.4.0 (milestone M4), and every release publishes it with
the repository version, per
[Versioning and releases](../CONTRIBUTING.md#versioning-and-releases). For
this package:

1. The release's version bump sets `slimbridge.version` in
   [`gradle.properties`](gradle.properties), together with the other
   packages' versions.
2. The merge commit gets the tag `maven-v{version}`, for example
   `maven-v0.4.0`, next to the tags of the other packages. The `maven-` prefix
   separates this package's tags from theirs.
3. The
   [`release-android.yml`](../.github/workflows/release-android.yml) workflow
   verifies that the tag matches the recorded version, builds and tests the
   library and the processor, signs the release variant — the AAR, its POM, the
   Gradle module metadata, the sources jar, and a javadoc jar generated from the
   KDoc — and the processor's jar with the same companion files, and uploads
   them to Maven Central through the
   [Central Portal Publisher API](https://central.sonatype.org/publish/publish-portal-api/),
   then creates the GitHub Release `slimbridge {version} (Android)`.
4. The [`ci-android.yml`](../.github/workflows/ci-android.yml) workflow
   dry-runs the publish on every change: it stages the artifacts with a
   throwaway signing key and verifies every file the release would upload. No
   credentials are involved. The upload and polling script itself
   ([`scripts/publish-maven-central.sh`](../scripts/publish-maven-central.sh))
   is exercised against a local API stub on every change
   ([`scripts/test_publish_maven_central.py`](../scripts/test_publish_maven_central.py),
   in the "Shell scripts and CI paths" check).

The AAR, the processor's jar, and the sources and javadoc jars each carry the
repository's root [`LICENSE`](../LICENSE) under `META-INF/`, as Apache-2.0 Section 4(a)
asks (#241). The build packs the root file, so there is no copy to keep in
sync; the dry-run and the release workflow fail if an archive lacks it or
carries a different text.

### Before the first publish

The first `maven-v*` tag needs, once:

- A [Central Portal](https://central.sonatype.com) account with the
  `net.project-flora` namespace verified (verified before the 0.4.0 release)
- These organization-level Actions secrets (the release workflow maps them
  to the environment variables the build and the upload script read):
  - `GPG_PRIVATE_KEY`: the ASCII-armored PGP private key the artifacts
    are signed with (Maven Central requires every artifact to be signed),
    passed to the build as `SLIMBRIDGE_SIGNING_KEY`. The key has no
    passphrase and there is a single signing key, so the build's optional
    `SLIMBRIDGE_SIGNING_KEY_ID` and `SLIMBRIDGE_SIGNING_PASSWORD` stay unset
  - `MAVEN_USER` and `MAVEN_PASSWORD`: a
    [user token](https://central.sonatype.org/publish/generate-portal-token/)
    from the Portal account, passed to the upload script as
    `CENTRAL_PORTAL_TOKEN_USER` and `CENTRAL_PORTAL_TOKEN_PASSWORD`

### Staging the artifacts locally

The signing environment variables configure the build's signing
([`slimbridge/build.gradle.kts`](slimbridge/build.gradle.kts) and
[`slimbridge-processor/build.gradle.kts`](slimbridge-processor/build.gradle.kts)):

```sh
cd android
SLIMBRIDGE_SIGNING_KEY="$(cat signing-key.asc)" \
  ./gradlew :slimbridge:publishAllPublicationsToStagingRepository \
  :slimbridge-processor:publishAllPublicationsToStagingRepository
```

The artifacts land in `build/staging-repo/`, in the Maven repository
layout the Central Portal upload expects. Without the signing variables the
build still produces them, unsigned.

### If a publish fails

The publish job fails when the deployment fails validation or the wait times
out. Those are different situations: with `publishingType=AUTOMATIC`, a
deployment Central has already accepted can finish publishing after the job
stopped, and rerunning the workflow would upload the same immutable coordinates
again, which then fails validation
([immutability policy](https://central.sonatype.org/publish/requirements/immutability/)).
So check the deployment before rerunning anything:

1. Find the deployment id in the failed job's log: the script prints it as
   `Deployment id: ...`.
2. Check its state on the [Central Portal](https://central.sonatype.com)
   Deployments page, or with the status endpoint (POST, as the script uses):

   ```sh
   curl --silent --show-error --request POST \
     --header "Authorization: Bearer $(printf '%s:%s' "$TOKEN_USER" "$TOKEN_PASSWORD" | base64 | tr -d '\n')" \
     "https://central.sonatype.com/api/v1/publisher/status?id=$DEPLOYMENT_ID"
   ```

3. If it reports `PUBLISHED`, both artifacts are on Maven Central: do not rerun
   the workflow. Create the GitHub Release by hand, with the title and notes
   the workflow would have used (for a version with a pre-release part, pass
   `--prerelease --latest=false` instead of `--latest`, as the workflow does):

   ```sh
   gh release create "maven-v{version}" --verify-tag \
     --title "slimbridge {version} (Android)" --generate-notes --latest \
     --notes "Maven Central: slimbridge {version}: https://central.sonatype.com/artifact/net.project-flora/slimbridge/{version} and slimbridge-processor {version}: https://central.sonatype.com/artifact/net.project-flora/slimbridge-processor/{version}"
   ```

4. If it reports `FAILED`, fix the cause (the job log and the Portal show
   why), discard the failed deployment on the Portal, and rerun the workflow.

## JS shim

[`slimbridge/src/main/assets/slimbridge/slimbridge.js`](slimbridge/src/main/assets/slimbridge/slimbridge.js)
is the injectable JS shim, generated from [`js/`](../js/) — do not edit
it by hand. After changing `js/`, run `npm run build:shim` (or
`npm run build`) in `js/` and commit the updated copies; CI fails when a copy
is stale. See [Injectable shim](../js/README.md#injectable-shim).

The shim is packaged as an asset of the library (AAR), and the adapter reads it
from there for `addDocumentStartJavaScript`. The `slimbridge/` directory inside
`assets/` keeps it from clashing with the app's own assets, which are merged
with the library's when the app is built. The path is the Android entry in
`SHIM_COPIES` in [`js/scripts/shim-build.ts`](../js/scripts/shim-build.ts).
