# js

The web-content side of the bridge: a TypeScript package (npm, Apache-2.0)
that runs inside web content and talks to the native adapter over the
protocol defined in [`spec/protocol.md`](../spec/protocol.md). It has no
runtime dependencies.

Status: the core is in place — calls, events, JS handlers that native code
can call, request correlation, the platform transports with their detection,
timeouts and cancellation, and the JS side of the [handshake](#handshake) —
and is also built into an [injectable shim](#injectable-shim) that starts
the page's bridge automatically ([#28](https://github.com/ProjectFlora/SlimBridge/issues/28)).

Getting started: [docs/guides/getting-started-js.md](../docs/guides/getting-started-js.md).
API reference: [projectflora.github.io/SlimBridge/js/](https://projectflora.github.io/SlimBridge/js/).

Supported protocol versions: **1** (spec §13.2). They are exported as
`PROTOCOL_VERSIONS` and built into the shim.
The package is published on npm as `slimbridge` (see
[Publishing](#publishing)):

```sh
npm install slimbridge
```

## Usage

```ts
import { BridgeError, createBridge, detectTransport } from 'slimbridge';

const transport = detectTransport();
if (!transport) throw new Error('Not running in a SlimBridge app');
const bridge = createBridge({ transport });

// Optional: calls made before the handshake completes wait in a queue, so
// there is no need to wait. Waiting tells a page outside an app early.
await bridge.whenConnected();

// Call a native method.
try {
  const photo = await bridge.call<{ uri: string }>('camera.takePhoto', { quality: 0.8 });
  console.log(photo.uri);
} catch (error) {
  if (error instanceof BridgeError && error.code === 1001) {
    // The app's own error code: for example, permission denied.
  }
}

// Listen for native events.
const off = bridge.on('network.statusChanged', (data) => {
  console.log('online:', (data as { online: boolean }).online);
});
off(); // Stop listening.

// Let native code call a JS method.
bridge.handle('page.getScrollPosition', () => ({ x: window.scrollX, y: window.scrollY }));

// Send an event to native code.
bridge.emit('page.visibilityChanged', { visible: true });
```

If your app injects the [shim](#injectable-shim) instead of bundling the
package, there is no import to write: the shim creates the page's bridge on
injection, so use `SlimBridge.bridge` directly (see
[The page's bridge](#the-pages-bridge)).

## API

### `createBridge(options): Bridge`

Creates a bridge. Create one per page.

| Option | Type | Default | Meaning |
|---|---|---|---|
| `transport` | `Transport` | (required) | How messages reach the native side. See [Transport](#transport) |
| `idPrefix` | `string` | `"js-"` | Prefix of the IDs of requests this bridge sends (spec §7). At most 48 visible ASCII characters |
| `maxMessageSize` | `number` | `1048576` | Size limit in UTF-8 bytes, in both directions (spec §10). At least 1 MiB; configure the native side with the same limit |
| `handshakeTimeout` | `number` | `10000` (`DEFAULT_HANDSHAKE_TIMEOUT`) | How long the [handshake](#handshake) waits for the native side, in milliseconds (spec §13.5). Greater than 0 and at most 2147483647 |
| `onDiagnostic` | `(diagnostic: Diagnostic) => void` | none | Receives protocol problems. See [Diagnostics](#diagnostics) |

It throws a `TypeError` for an invalid `idPrefix`, and a `RangeError` for an
invalid `maxMessageSize` or `handshakeTimeout`. The new bridge sends its first
hello at once (see [Handshake](#handshake)).

### `bridge.call(method, params?, options?): Promise`

Calls a native method and resolves with its result (`null` for a method that
returns nothing).

- `method`: a method name: two or more lowerCamelCase segments, such as
  `camera.takePhoto` (spec §8)
- `params`: named parameters, as an object that serializes to a JSON object.
  Omit it for a method without parameters
- `options.timeout`: how long to wait for the response, in milliseconds.
  Default 30 seconds (`DEFAULT_TIMEOUT`). `0` waits without a timeout. It
  must be a finite number from 0 to 2147483647 (spec §9.3)
- `options.signal`: an `AbortSignal`, for example from an
  `AbortController`. Aborting it cancels the call
- Use the type parameter for the result type: `call<{ uri: string }>(…)`. It
  is not checked at run time

Before the handshake completes, the call waits in the queue and is sent once
the bridge is `connected` (see [Handshake](#handshake)). Its timeout runs from
when it was made, so it can end while the call is queued; a call that times
out or is aborted while queued is never sent.

It rejects with:

| Error | When |
|---|---|
| `BridgeError` with the response's `code`, `message`, and `data` | The native side answered with an error response |
| `BridgeError` -32003 (Message too large) | The request is over the size limit or the depth limit. Nothing is sent |
| `BridgeError` -32001 (Timeout) | No response arrived within the timeout (30 seconds by default) |
| `BridgeError` -32002 (Cancelled) | The signal aborted, or the bridge was closed before the response arrived, or is closed |
| `BridgeError` -32004 (Not connected) | The bridge is or becomes `unavailable`: no native side answered the handshake, or it refused it |
| `BridgeError` -32005 (Unsupported protocol version) | The bridge is or becomes `incompatible`: the two sides have no protocol version in common |
| `RangeError` | `options.timeout` is not a finite number from 0 to 2147483647 milliseconds. Nothing is sent |
| `TypeError` | The method name is invalid or in the reserved `slimbridge` module, `params` is not an object that serializes to a JSON object, or `options.signal` is not an AbortSignal. Nothing is sent |
| The transport's error | `transport.send` threw, or its reply failed (see [Transport](#transport)) |

The bridge matches each response to its request by `id`. Responses may arrive
in any order. A response that matches no outstanding request (unknown, already
answered, timed out, or cancelled) is ignored and reported as
`unknownResponse`.

A call waits for its response until it arrives, the call's timeout ends, or
its signal aborts. When the timeout ends or the signal aborts, the request
stops being outstanding: a response that arrives later is ignored (reported
as `unknownResponse`), and the request's id is never reused, so it can never
settle another call (spec §7).

### `bridge.on(event, listener): () => void`

Listens for an event from the native side, and returns a function that
removes the listener.

- `listener(data)`: `data` is `undefined` when the event carries no payload,
  and `null` when the payload is `null` (spec §6)
- Listeners run in the order they were added. Adding the same listener for the
  same event again has no effect. A listener that throws does not stop the
  others; the error is reported as `listenerError`
- An event without a listener is dropped silently

### `bridge.handle(method, handler): () => void`

Registers a JS method that the native side can call, and returns a function
that unregisters it. Each method has at most one handler; registering a second
one throws an `Error`.

- `handler(params)`: `params` is the request's `params`, or `{}` when it has
  none. The handler may return a value or a Promise
- The return value is the result. `undefined` is sent as `null`
- To answer with an error, throw a `BridgeError`:
  `throw new BridgeError(1001, 'Camera permission denied', { data: { permission: 'camera' } })`.
  Use positive codes for application errors
- Anything else the handler throws, and a result that cannot be serialized as
  JSON, is answered with -32603 (Internal error), without the error's details,
  and reported as `handlerError`
- A request for a method without a handler is answered with -32601 (Method
  not found)
- A request that arrives before the bridge is `connected` is answered with
  -32004 (Not connected), whether or not it has a handler (spec §13.7)
- A result over the size limit or the depth limit is replaced by a -32003
  error response (spec §10.1), and reported as `responseTooLarge`

### `bridge.emit(event, data?): void`

Sends an event to the native side. Omit `data` (or pass `undefined`) to send
no payload; `null` is sent as a `null` payload.

Before the handshake completes, the event waits in the queue, in order with
calls, and is sent once the bridge is `connected`. While the bridge is
`unavailable` or `incompatible`, the event is dropped and reported as
`eventDropped`, without throwing.

It throws a `BridgeError` -32003 if the event is over the size limit or the
depth limit (and reports `eventTooLarge`), a `BridgeError`
-32002 if the bridge is closed, a `TypeError` for an invalid or reserved name
or `data` that cannot be serialized as JSON, and the transport's error if
`transport.send` throws.

### `bridge.close(): void` and `bridge.closed`

Stops the bridge: it stops listening to the transport, rejects outstanding
and queued calls and `whenConnected()` with -32002 (Cancelled), drops queued
events, removes every listener, handler, and state listener, and no longer
answers requests whose handlers finish later. `bridge.state` keeps its last
value. Calling it again has no effect. `bridge.closed` tells whether it was
called.

### Handshake

Every bridge runs the JS side of the handshake (spec §13): it agrees on the
protocol version with the native side before it sends any application
message. `createBridge` sends `slimbridge.hello` with the supported versions
at once, and sends a new one each time the native side's `slimbridge.ready`
arrives while the bridge is `connecting` or `unavailable`.

`bridge.state` is one of:

| State | Entered when | Calls and events |
|---|---|---|
| `connecting` | The bridge is created, or `slimbridge.ready` arrives while `unavailable` (a new wait starts) | Queued, in order |
| `connected` | A hello result with a version this package offered arrives | Sent. The queue is sent first, before state listeners run |
| `unavailable` | The handshake wait (`handshakeTimeout`, 10 seconds by default) ends without a hello result, or the native side answers the hello with an error other than -32005 | Queued and new calls reject with -32004; queued and new events are dropped and reported as `eventDropped` |
| `incompatible` | The native side answers the hello with -32005, or with a result that is not an object with an offered version | Queued and new calls reject with -32005; queued and new events are dropped and reported as `eventDropped` |

`connected` and `incompatible` last for the life of the bridge. A hello result
that arrives after the wait ended still connects. Requests received before
`connected` are answered with -32004, and events are dropped and reported as
`receivedBeforeHandshake`. A `slimbridge.hello` request from the native side
is answered with -32601 in every state.

| Member | Meaning |
|---|---|
| `bridge.state` | The current state |
| `bridge.onStateChange(listener)` | Calls `listener(state)` after each change, and returns a function that removes only this registration. A listener that throws is reported as `listenerError` |
| `bridge.whenConnected()` | Resolves once `connected` (at once if it is). Rejects with -32004 when `unavailable`, -32005 when `incompatible`, and -32002 when the bridge is closed. After `unavailable`, call it again once a `slimbridge.ready` has started a new handshake |
| `bridge.protocolVersion` | The protocol version chosen by the handshake, once `connected`; otherwise `undefined` |
| `bridge.nativeVersions` | The native side's versions from a well-formed -32005 answer (`error.data.versions`, frozen); otherwise `undefined`. A -32005 without a valid list is reported as `handshakeError` |

### `BridgeError`

`class BridgeError extends Error`, with:

| Member | Meaning |
|---|---|
| `code` | A 32-bit signed integer. Decide what to do from `code`, never from `message` |
| `message` | A human-readable description, for logs |
| `data` | Extra information, or `undefined` |
| `hasData` | Whether the error object has `data`; tells absent `data` from `null` |

`new BridgeError(code, message, { data })` throws a `RangeError` if `code` is
not a 32-bit signed integer. `data` must not contain secrets: the other side
receives it.

### `ErrorCode`

The codes reserved by the protocol (spec §9.2):

| Name | Code | Produced by this package |
|---|---|---|
| `ParseError` | -32700 | Reported to `onDiagnostic` only |
| `InvalidMessage` | -32600 | Sent in answer to an invalid request |
| `MethodNotFound` | -32601 | Sent in answer to a request without a handler |
| `InvalidParams` | -32602 | Sent in answer to a request whose `params` is not an object |
| `InternalError` | -32603 | Sent when a handler fails |
| `OriginNotAllowed` | -32000 | Never; only the native side produces it |
| `Timeout` | -32001 | Locally, when a call's timeout ends |
| `Cancelled` | -32002 | Locally, when a call's signal aborts or the bridge is closed |
| `MessageTooLarge` | -32003 | Locally for requests and events; sent in place of an oversized result |
| `NotConnected` | -32004 | Locally, for calls while `unavailable`; sent in answer to a request received before `connected` |
| `UnsupportedProtocolVersion` | -32005 | Locally, for calls while `incompatible` |

Reserved codes not in this list are passed on unchanged.

### Transport

```ts
interface Transport {
  send(message: string): unknown;
  onMessage(listener: (message: string) => void): () => void;
}
```

A transport carries the JSON text of one message per `send` and per delivery,
and nothing else: the bridge builds, checks, and correlates every message, so
a transport that only sends messages (such as Android or WebView2) still gives
Promise results. `onMessage` returns a function that stops the delivery; the
bridge calls it on `close()`.

**Replies (optional).** A platform that can answer a message directly, such
as a WKWebView handler registered with reply, returns a thenable from `send`:

| The thenable | The bridge |
|---|---|
| Resolves with a string | Handles it as a message received through `onMessage`. A response settles its call |
| Resolves with `null` or `undefined` | Nothing: there is no reply, and the answer (if any) comes through `onMessage` |
| Rejects | Rejects the call that sent the message, if it is still waiting, with the same error. Otherwise reports `replyError` |

Anything that arrives after `close()` is ignored. A `send` that returns
nothing, or anything that is not a thenable (such as the result of
`queue.push(message)`), has no replies.

### Built-in transports

| Function | `kind` | Platform | Web content → native | Native → web content |
|---|---|---|---|---|
| `createWebKitTransport()` | `webkit` | WKWebView (iOS, iPadOS, macOS) and WebKitGTK | `window.webkit.messageHandlers.slimbridge.postMessage(text)`. With a handler registered with reply (`WKScriptMessageHandlerWithReply`, or `register_script_message_handler_with_reply` on WebKitGTK), the reply is the [transport reply](#transport) | The native side calls `window.__slimbridgeReceive(text)`, for example with `callAsyncJavaScript` and the text as an argument. The function exists while a bridge uses the transport. Only one transport can use it at a time: creating a second bridge on the same page with the same `receiveName` throws an `Error` |
| `createAndroidTransport()` | `android` | Android, with `WebViewCompat.addWebMessageListener` and the JS object name `slimbridge` | `window.slimbridge.postMessage(text)` | `JavaScriptReplyProxy.postMessage(text)`, received as `message` events of `window.slimbridge` |
| `createWebView2Transport()` | `webview2` | WebView2 (Windows) | `window.chrome.webview.postMessage(text)`; read it with `TryGetWebMessageAsString` | `PostWebMessageAsString(text)`, received as `message` events of `window.chrome.webview`. A message sent with `PostWebMessageAsJson` is not a string, and is dropped as `parseError` |

Each function takes options:

| Option | Default | Meaning |
|---|---|---|
| `name` | `"slimbridge"` | The script message handler name (WebKit) or JS object name (Android) the native side registered. WebView2 ignores it |
| `receiveName` | `"__slimbridgeReceive"` | WebKit only: the global function the native side calls |
| `global` | `globalThis` | Where to find the platform API. Tests pass a stub object |

They throw a `TypeError` for an empty or non-string name, and an `Error` when
the platform API is missing. Each native channel serves one bridge at a time:
`createBridge` throws an `Error` for a transport whose channel another open
bridge uses, whether through the same transport, another transport for that
channel (such as a second `detectTransport()` result), or another copy of the
library in the page (the shim and a bundled copy), because both bridges would
receive every response. Request IDs are numbered per channel for the lifetime
of the page, also across copies, so a bridge created after another one closed
never reuses an ID (spec §7). Every message is sent as a string; the native
side must also send strings.

### `detectTransport(options?): PlatformTransport | undefined`

Creates the transport of the platform API present in the page, checked in the
order WebKit, Android, WebView2, and returns `undefined` when there is none
(for example in a browser outside an app). It takes the options above and
only looks at the globals present when it is called.

### Diagnostics

`onDiagnostic` receives `{ kind, message, code?, error? }` for problems that
are never sent to the other side (spec §1). Exceptions it throws are ignored.

| `kind` | When |
|---|---|
| `parseError` | A received message is not valid JSON, or not a string (`code` -32700) |
| `duplicateMember` | A received message has duplicate member names in some object (spec §2) |
| `notAnObject` | A received message's top-level value is not an object |
| `messageTooLarge` | A received message is over the size limit (dropped without parsing; `code` -32003) |
| `tooDeep` | A received message nests deeper than the depth limit (dropped without parsing; no code, mirroring the Apple adapter's `.tooDeep` diagnostic) |
| `missingId` | A received request has a missing or invalid `id`, so it cannot be answered |
| `invalidMessage` | A received message matches no message kind |
| `unknownResponse` | A received response matches no outstanding request, such as a late response to a call that timed out or was aborted |
| `listenerError` | An event listener threw (`error`) |
| `handlerError` | A handler threw something other than a `BridgeError`, or returned a result that is not JSON (`error`) |
| `responseTooLarge` | A response was over the size limit or the depth limit, and was replaced with -32003 (`code` -32003) |
| `eventTooLarge` | An emitted event was over the size limit or the depth limit, and was not sent (`code` -32003) |
| `deliveryError` | The transport threw while sending a response, a hello, or a queued event (`error`) |
| `replyError` | A transport reply failed, and no call was waiting for it (`error`) |
| `handshakeError` | The native side answered the hello with an error other than -32005, with a result that is not an object with an offered version, or with -32005 without a valid `error.data.versions` (`code`) |
| `eventDropped` | An event was not sent because the bridge is `unavailable` (`code` -32004) or `incompatible` (`code` -32005) |
| `receivedBeforeHandshake` | An application event arrived before `connected`, and was dropped (`code` -32004) |

A bad message never throws out of the bridge or stops later messages from
being handled (spec §11).

## Injectable shim

Native adapters inject the package into the WebView as one script, so that
every platform ships the same code. `npm run build` (or `npm run build:shim`)
bundles it into `dist/slimbridge.js`: a single IIFE with no `import`,
`require`, or other runtime dependency, minified for ES2022, with a header
naming the package version and the supported protocol versions. The build
fails if the shim is over its size budget (`SHIM_SIZE_BUDGET` in
[`scripts/shim-build.ts`](scripts/shim-build.ts), 22 KiB). #27 raised it from
16 KiB to 24 KiB for the handshake (19,508 bytes) and #28 (21,244 bytes with
the automatic bridge). #62 then shrank the shim to 20,398 bytes and lowered
the budget to 22 KiB. The build also shortens a list of internal property
names (`MANGLED_PROPERTIES` in the same file); a name that web content or
another copy of the package can see must never be on it.

The shim defines a read-only `globalThis.SlimBridge`:

| Member | Same as |
|---|---|
| `bridge` | The page's bridge, created by the shim on injection. See [The page's bridge](#the-pages-bridge) |
| `createBridge` | [`createBridge`](#createbridgeoptions-bridge) |
| `BridgeError` | [`BridgeError`](#bridgeerror) |
| `ErrorCode` | [`ErrorCode`](#errorcode) |
| `DEFAULT_MAX_MESSAGE_SIZE` | `DEFAULT_MAX_MESSAGE_SIZE` |
| `DEFAULT_TIMEOUT` | `DEFAULT_TIMEOUT`: the default call timeout (30 seconds, in milliseconds) |
| `DEFAULT_HANDSHAKE_TIMEOUT` | `DEFAULT_HANDSHAKE_TIMEOUT`: the default handshake wait (10 seconds, in milliseconds) |
| `protocolVersions` | `PROTOCOL_VERSIONS`: the supported protocol versions, frozen |
| `detectTransport` | [`detectTransport`](#detecttransportoptions-platformtransport--undefined) |
| `createWebKitTransport`, `createAndroidTransport`, `createWebView2Transport` | The [built-in transports](#built-in-transports) |

### The page's bridge

On injection, the shim detects the platform transport (in the order WebKit,
Android, WebView2) and creates the page's bridge on it, exposed as
`SlimBridge.bridge`. It starts the [handshake](#handshake) at once, as the
spec requires of the JS side on initialization (spec §13.4), so a page needs
no bootstrap code:

```js
await SlimBridge.bridge.whenConnected(); // resolves once the app is reachable
const photo = await SlimBridge.bridge.call('camera.takePhoto', { quality: 0.8 });
```

The bridge is created with the default [`createBridge`](#createbridgeoptions-bridge)
options (10-second handshake wait, 1 MiB message limit, `"js-"` ID prefix)
and has no `onDiagnostic` hook. To use custom options or diagnostics, create a
bridge on a separate channel registered by the native side. On Android, set
`name` to the second channel's name. On WebKit, set both `name` and
`receiveName`, and have the native side call that separate receive function.
WebView2 has a single channel. To use custom options there, call
`SlimBridge.bridge.close()` before creating a replacement on that channel.

**When no transport is found** (a browser outside an app, or an app that has
not registered its channel yet), the shim still creates `bridge`: it is
already `unavailable`, without the 10-second handshake wait, because no
native side can answer without a transport (spec §13.5 allows ending the wait
early in that case). `whenConnected()` and `call` reject at once with -32004,
events are dropped, and `on`/`handle`/`onStateChange` registrations never
fire, because there is no channel to receive on. Arguments are still checked
as on any other bridge, so mistakes show up in a plain browser too: an invalid
or reserved name, invalid call `options` or `params`, a listener or handler
that is not a function, or event data that cannot be serialized as JSON
throws (or rejects the call with) the same `TypeError` or `RangeError`, and
registering a second handler for a method throws an `Error`.

The automatic bridge supports one startup order: the platform transport
present when the shim is injected, that is, the native side registers its
channel before the shim runs (spec §13.4). The shim detects the transport
once, at injection, and does not re-detect. If the platform API appears only
after injection, `bridge` stays `unavailable` and never reconnects by itself:
without a channel it cannot receive the `slimbridge.ready` that would start
a new handshake (spec §13.4). A page whose platform API may appear after
injection creates its bridge itself, once the API is present:

```js
const transport = SlimBridge.detectTransport();
if (transport !== undefined) {
  const bridge = SlimBridge.createBridge({ transport });
  await bridge.whenConnected(); // resolves once the app is reachable
}
```

The native side answers that bridge's hello as it answers any other, so the
bridge connects even when the native side attached late.

**When the channel is already in use** (for example, a bundled copy of this
package created a bridge on the default channel before the shim was
injected), the shim defines the API with `bridge` as `undefined` and logs a
console error instead of throwing. The page keeps the other copy's bridge;
the exported `createBridge` and transports remain available for a different
channel.

If `SlimBridge` is already defined (for example, the shim was injected
twice), the shim leaves it as it is, bridge included: the first shim's bridge
keeps the channel, and a second injection starts no bridge of its own.

The same build copies the shim into each native package. The copies are
committed, and are listed in `SHIM_COPIES` in
[`scripts/shim-build.ts`](scripts/shim-build.ts):

| Package | Copy |
|---|---|
| apple | [`apple/Sources/SlimBridge/Resources/slimbridge.js`](../apple/Sources/SlimBridge/Resources/slimbridge.js) (a SwiftPM resource) |
| android | [`android/slimbridge/src/main/assets/slimbridge/slimbridge.js`](../android/slimbridge/src/main/assets/slimbridge/slimbridge.js) (an Android asset) |
| windows | [`windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js`](../windows/dotnet/src/SlimBridge.Core/Resources/slimbridge.js) (an embedded resource) |
| linux | [`linux/src/resources/slimbridge.js`](../linux/src/resources/slimbridge.js) (a GResource) |

After changing `js/`, run `npm run build:shim` and commit the updated
copies. `npm run check:shim` (run by CI, and also by a test) fails if any copy
is missing or differs from a fresh build.

### Supported engines

The shim is built for ES2022 (`target: 'es2022'` in
[`scripts/shim-build.ts`](scripts/shim-build.ts)), matching the package's
[`tsconfig.json`](tsconfig.json), which sets `"target": "ES2022"` and
`"lib": ["ES2022"]`.

The supported engines are the JavaScript engines of the minimum supported
WebViews:

- WKWebView on the minimum iOS / macOS (iOS 18 / macOS 15, decided in
  [#12](https://github.com/ProjectFlora/SlimBridge/issues/12)), which is the
  Safari 18 WebKit
- Android System WebView on Android 10 (API level 29, decided in
  [#34](https://github.com/ProjectFlora/SlimBridge/issues/34)) or later, that
  supports the WebView features the adapter needs
- WebView2 Runtime on Windows 10 22H2 / Windows 11 (decided in
  [#41](https://github.com/ProjectFlora/SlimBridge/issues/41)), that passes
  the adapter's feature check
- WebKitGTK 2.52 or later on Linux (decided in
  [#48](https://github.com/ProjectFlora/SlimBridge/issues/48)), with either
  the `webkitgtk-6.0` or the `webkit2gtk-4.1` API

An engine name does not fix a version floor, so the target is justified only
against the decided minimums. Apple's WKWebView is the Safari 18 WebKit, which
supports all of ES2022, and the shim's source uses nothing beyond ES2022. The
Android minimum fixes no WebView version: the adapter checks the WebView's
features at run time instead (see
[Minimums](../android/README.md#minimums)). That check sets the shim's engine
floor: the oldest Android System WebView that passes it is Chromium 101
([#121](https://github.com/ProjectFlora/SlimBridge/issues/121)).
`androidx.webkit` checks the feature strings `WEB_MESSAGE_LISTENER` and
`DOCUMENT_START_SCRIPT:1`, and no WebView before 101 reports
`DOCUMENT_START_SCRIPT:1`. The factory WebView of Android 10 (Chromium 74) fails
the feature check and is refused before the shim runs. The floor follows the
feature check: recheck it when Chromium or `androidx.webkit` changes those
feature strings. The Windows minimum also fixes no WebView2 Runtime version
(see [Minimums](../windows/README.md#minimums)): the oldest Runtime that passes
the adapter's feature check is Chromium 86, the first GA Runtime
([#181](https://github.com/ProjectFlora/SlimBridge/issues/181)).

The shim's engine floor is Chromium 85, set by its newest syntax, the logical
nullish assignment `??=`. Its newest built-in was `Object.hasOwn` (93), which
the shim no longer uses: `Object.hasOwn` needs Chromium 93, above the Windows
feature-check floor of 86, so the shim uses
`Object.prototype.hasOwnProperty.call` instead, with the same own-property
semantics (#181). Every WebView or Runtime that passes a feature check can run
the shim — 85 ≤ 101 on Android, 85 ≤ 86 on WebView2 — so no adapter needs a
separate engine version floor. The Linux minimum is WebKitGTK 2.52 (see
[Minimums](../linux/README.md#minimums)), which the adapter checks at build
time and at run time. Its JavaScriptCore is built from a newer WebKit than the
Safari 18 WebKit (WebKitGTK 2.52 was released in March 2026, Safari 18 in
September 2024), so it supports all of ES2022, including `??=`, and needs no
separate engine floor either. When a minimum changes, verify both the
generated syntax and the built-ins used by the shim. Lower the build target for unsupported syntax. For a missing
built-in, replace or polyfill it, or raise the WebView minimum.

A build check for out-of-target built-ins is not needed. The
[`tsconfig.json`](tsconfig.json) sets `"lib": ["ES2022"]`, so `npm run
typecheck` fails if the source references a standard-library member that is
newer than ES2022 and absent from the loaded declarations: TypeScript does
not declare later members such as `Object.groupBy` or
`Array.prototype.findLast`, so a use of one is a type error. That coverage
stops at the loaded declarations, though: the configuration also sets
`"types": ["node"]` so that `scripts/` and `test/` can use Node APIs, and
`src/` and `shim/` share it, so a direct reference to a Node global such as
`setImmediate` type-checks although it would fail at runtime in a WebView,
and the bundle freshness check (`npm run check:shim`) compares esbuild output
without running it, so it would not catch one either. The `src/` and `shim/`
sources are written against the web platform only, so the gap does not open
in practice, and the package build of `src/` loads no Node types at all
(`tsconfig.build.json` sets `"types": []`), so a Node-global reference in
`src/` fails the build even if it passed the type check. The exception is the
`slimbridge-generate` command (`src/generate/cli.ts` and `bin.ts`): it runs in
Node.js, builds separately with the Node types (`tsconfig.cli.json`), and is
never loaded by the library entry point. esbuild does not
polyfill built-ins at any target, so an out-of-target built-in that did
reach a bundle would fail at runtime on the affected engines.

## Generating types from method definitions

The [method definition format](../spec/method-definitions.md) describes one
native module — its methods, their params and results, its events — as a JSON
file per module, emitted by the native tools at build time. The package's
`slimbridge-generate` command, available from 0.7.0
([`src/generate/cli.ts`](src/generate/cli.ts)), reads a definitions directory
and writes one typed TypeScript wrapper per module: the named types from the
file's `$defs`, a facade interface with one typed method per native method
and one typed listener per event, and a factory that wraps a bridge with
them — the typed wrappers for `bridge.call` and `bridge.on` the format
foresees.

```sh
npx slimbridge-generate --definitions <dir> --out <dir> [--check] [--import-source <spec>]
```

Run it in a project that has `slimbridge` installed. Without it, `npx` looks for
a package named `slimbridge-generate` on npm, which is not part of SlimBridge.

- `--definitions`: the directory with the `{module}.json` files (spec §10's
  recommended `slimbridge/` directory of an app; one file per module).
- `--out`: where the `{module}.ts` wrappers are written.
- `--check`: writes nothing and fails if a checked-in wrapper is stale, or a
  file in the output directory no longer has a definition file behind it.
  This is the staleness check the spec asks of the generator: regenerate and
  diff in CI (in this repository, `npm run check:generate`).
- `--import-source`: the module specifier the wrappers import the library
  types from; `slimbridge`, the published package, by default.

A generated wrapper for a `demo` module with an `add` method and a `tick`
event is used like this:

```ts
import { createDemo } from './generated/demo.js';

const demo = createDemo(bridge);
const sum: number = await demo.add({ a: 1, b: 2 }); // typed params and result
demo.onTick((data) => console.log(data.count));     // typed event data
demo.onActive(() => {});                            // an event without a payload takes no argument
```

Output is deterministic: every list is sorted, so regenerating produces the
same text for the same definitions, whatever order the native tools emitted
their members in. An event without `data` gets a listener that takes no
argument, and an event whose `data` is the null type gets
`(data: null) => void` — the two are never collapsed (spec §5). A method
named like the listener an event generates — `onTick` for an event `tick` —
is rejected with an error naming both members: the facade cannot hold two
members under one name. The names a wrapper needs — the library types it
imports (`Bridge`, `CallOptions`, `EventListener`) and the built-ins it
references (`Promise`, `Record`) — are reserved: a `$defs` entry or a module
whose facade takes one of them is rejected with an error naming the member. A
definition file the generator cannot fully validate is an error naming the
file and the member path, and a file with an unsupported `format` is
reported, never processed (spec §11).

This repository generates the wrappers for the example apps' surfaces under
[`test/fixtures/`](test/fixtures/): `npm run generate` regenerates them from
the definitions that mirror `examples/apple` and `examples/android`, and
[`test/fixtures/sample-page.ts`](test/fixtures/sample-page.ts) shows the
wrappers in use and is type-checked with the rest of the package.

## Development

Requires Node.js 24 or later.

```sh
cd js
npm ci
npm run typecheck     # tsc over src/, test/, and conformance/reference/
npm test              # node --test, running the TypeScript tests directly
npm run check:shim    # fails if a native copy of the shim is stale
npm run check:generate # fails if the generated types under test/fixtures/generated are stale
npm run build         # emits dist/ with type declarations, then builds and copies the shim
npm run check:bin     # after a build: installs the package and runs slimbridge-generate
npm run check:api     # after a build: fails if the public API differs from api/slimbridge.api.txt
npm run conformance # runs the conformance suite against the Node reference native side
```

The tests run on an in-memory transport ([`test/mock-transport.ts`](test/mock-transport.ts))
that plays the native side, and also check every message in
[`spec/examples/`](../spec/examples/). They also run the conformance runner
page with the shim against the Node reference native side (see
[Running the suite](../conformance/README.md#running-the-suite)).

The `overrides` in [`package.json`](package.json) pin `glob` and `minimatch`
to fixed versions in the coverage tool's dev-only dependency chain: `c8`
pulls in `test-exclude@8.0.0`, which requires `glob` `^13` and `minimatch`
`^10`, and no release within those majors carries the security fixes
(Dependabot alerts #1–#3; issue #267). New advisories later covered the
versions #267 chose, so the overrides were raised to `glob` `^15.0.14` and
`minimatch` `^11.0.25` (Dependabot alerts #5, #6, and #9; issue #354).
The packages never ship in the published package (`files: ["dist"]`).
Remove the overrides once `test-exclude` or `c8` releases a version that
requires fixed `glob` and `minimatch`.

## Publishing

The package is published to npm as `slimbridge`. The name is unscoped by
decision in [#11](https://github.com/ProjectFlora/SlimBridge/issues/11): it
matches the product and the SwiftPM package name, and the name was unclaimed
on npm when it was decided. The first release is 0.1.0 (milestone M1).

From 0.3.0 on, this package is released together with every other package of
this repository, with the same version number. The version, the release
order, and the tags each release puts on one commit are set in
[Versioning and releases](../CONTRIBUTING.md#versioning-and-releases). For
this package:

1. The release's version bump sets the version in `package.json` and
   `package-lock.json` (`npm version {version} --no-git-tag-version`, run in
   `js/`), and rebuilds the shim copies (`npm run build:shim`).
2. The merge commit gets the tag `js-v{version}`, for example `js-v0.3.0`,
   next to the tags of the other packages. The `js-` prefix separates this
   package's tags from theirs.
3. The [`release-js.yml`](../.github/workflows/release-js.yml) workflow
   verifies that the tag matches the version in `package.json`, runs the
   type check, tests, shim check, and build, checks the files the package
   would contain (`npm run check:pack`), runs the installed generator command
   (`npm run check:bin`), and publishes through npm trusted
   publishing, with provenance.
4. Once the package is on npm, the same workflow creates the GitHub Release
   `slimbridge {version} (JS)` for the tag, with notes generated from the
   pull requests merged since the previous `js-v*` tag and a link to the
   version on npm. A version with a pre-release part, such as
   `0.2.0-beta.1`, becomes a GitHub pre-release. Re-running the workflow
   skips a release that already exists, so edit its notes on GitHub
   instead.

The workflow publishes through
[trusted publishing](https://docs.npmjs.com/trusted-publishers): npm
exchanges the job's OIDC token for a short-lived publish token, so the
repository stores no npm token. This needs:

- A trusted publisher on the `slimbridge` package on npmjs.com (package
  settings): GitHub Actions, the repository `ProjectFlora/SlimBridge`, and
  the workflow file `release-js.yml`, allowed to publish directly (not
  only to stage). npm does not check these values when they are saved; a
  mismatch shows up as an authentication error (`ENEEDAUTH`) at publish
  time
- The `id-token: write` permission that the workflow requests
- npm 11.5.1 or later on the runner (the workflow checks it)
- `repository.url` in `package.json` matching this repository

The workflow chooses the dist-tag from the version: a version with a
pre-release part, such as `0.2.0-beta.1`, is published under the `next`
dist-tag, and a stable version is published under the default `latest`
dist-tag. Versions with build metadata (such as `0.2.0+build.123`) are
treated as stable releases. npm 11 rejects publishing a prerelease version
without an explicit `--tag`, so the workflow passes `--tag next` for
prereleases.

The package's publishing access is set to "Require two-factor
authentication and disallow tokens", so the workflow is the only way to
publish.

A newly saved trusted publisher must complete its first successful publish
within two days, or npm drops it. If a release fails with `ENEEDAUTH`,
check on npmjs.com that the trusted publisher still exists and matches the
values above, recreate it if needed, and re-run the failed release workflow
run for the same tag.

0.1.0, the first version, was published with a short-lived token, because
npm can add a trusted publisher only to a package that already exists. The
js CI job checks the package contents on every change with
`npm pack --dry-run`, which needs no credentials. It does not use
`npm publish --dry-run`, which fails once the version in `package.json` is
on npm.

The package ships the license text that Apache-2.0 Section 4(a) asks
redistributors to provide. The root [`LICENSE`](../LICENSE) is the only copy
in the repository: the `prepack` script
([`scripts/license.ts`](scripts/license.ts)) copies it to `js/LICENSE`
(gitignored) before `npm pack` and `npm publish` list the files, and npm
always packs a `LICENSE` in the package root. `npm run check:pack`
([`scripts/check-pack.ts`](scripts/check-pack.ts)) runs
`npm pack --dry-run --json` and fails if `LICENSE`, `package.json`,
`README.md`, `dist/index.js`, or the `slimbridge-generate` command would be
missing. `npm run check:bin` ([`scripts/check-bin.ts`](scripts/check-bin.ts))
installs the packed tarball into an empty project and runs the command. The
js CI job and the release workflow run both after the build.
