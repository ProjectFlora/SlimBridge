# SlimBridge Protocol v1

This document defines the messages that web content (the JavaScript side) and
the host app (the native side) exchange through SlimBridge. Every
implementation — the [`js/`](../js/) package and each platform adapter — follows
it. A native adapter only carries these messages over its platform's WebView
API; it does not change them.

The key words "MUST", "MUST NOT", "SHOULD", "SHOULD NOT", and "MAY" are to be
interpreted as described in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119)
and [RFC 8174](https://www.rfc-editor.org/rfc/rfc8174) when, and only when,
they appear in all capitals.

Status: version 1, final. What a later change may do is in
[Protocol versions and package versions](#132-protocol-versions-and-package-versions).

## Contents

1. [Terms](#1-terms)
2. [Framing](#2-framing)
3. [Message kinds](#3-message-kinds)
4. [Requests](#4-requests)
5. [Responses](#5-responses)
6. [Events](#6-events)
7. [IDs](#7-ids)
8. [Method and event names](#8-method-and-event-names)
9. [Errors](#9-errors)
10. [Size limits](#10-size-limits)
11. [Malformed and unexpected messages](#11-malformed-and-unexpected-messages)
12. [Both directions](#12-both-directions)
13. [Handshake and versioning](#13-handshake-and-versioning)
14. [JSON Schemas and examples](#14-json-schemas-and-examples)
15. [Open questions](#15-open-questions)

## 1. Terms

- **Side**: one end of the bridge — the **JS side** (web content in the
  WebView) or the **native side** (the host app's adapter).
- **Sender** and **receiver**: the side that sends and the side that receives a
  given message.
- **Caller**: the side that sends a request. **Callee**: the side that receives
  it and sends the response.
- **Outstanding request**: a request the caller has sent and for which it has
  not yet received a response, timed out, or been cancelled.
- **Page**: one JavaScript context in the WebView. A reload or a navigation
  starts a new page.
- **Handshake**: the exchange at the start of each page in which the JS side
  learns that the native side is there and the two sides agree on a protocol
  version (see [Handshake and versioning](#13-handshake-and-versioning)).
  **Handshake messages** are the messages it uses; every other message is an
  **application message**.
- **Diagnostics hook**: an implementation-defined way to report protocol
  problems locally (for example a log line or a callback). Nothing reported to
  it is sent to the other side.

## 2. Framing

- Each message is a single JSON text ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259)) whose top-level value is an object.
- A message is encoded as UTF-8 when its size is measured (see
  [Size limits](#10-size-limits)). Transports MAY carry it as a native string
  type, as long as the JSON text is unchanged.
- Member names are case-sensitive. A message MUST NOT contain duplicate member
  names, in the top-level object or in any object nested in it.
- Receivers MUST detect duplicate member names while parsing. A parser that
  silently keeps one of the values (as `JSON.parse` keeps the last) is not
  enough on its own, because the receiver would then handle a message that
  other receivers may read differently. A message with duplicate member names
  is dropped (see [Malformed and unexpected messages](#11-malformed-and-unexpected-messages)).
- One transport delivery carries exactly one message. There is no batching.
- How the JSON text is carried (for example `window.webkit.messageHandlers` on
  WKWebView or `postMessage` on WebView2) is defined by each platform adapter,
  not by this spec.

## 3. Message kinds

There are three kinds of messages. The receiver tells them apart by which
members are present:

| Kind | Required members | Optional members | Members that MUST NOT be present |
|---|---|---|---|
| Request | `id`, `method` | `params` | `result`, `error`, `event` |
| Response | `id`, and exactly one of `result` or `error` | — | `method`, `event` |
| Event | `event` | `data` | `id`, `method`, `result`, `error` |

- A message that has `method` is a request; one that has `event` is an event;
  one that has `result` or `error` is a response. A message that matches no
  kind, or more than one, is invalid (see
  [Malformed and unexpected messages](#11-malformed-and-unexpected-messages)).
- **Unknown members**: receivers MUST ignore top-level members not listed
  above, so that later protocol versions can add members. Senders MUST NOT add
  members other than those listed above unless a later version of this spec
  defines them.

## 4. Requests

A request asks the other side to run a method and answer with one response.

| Member | Type | Required | Meaning |
|---|---|---|---|
| `id` | string | Yes | Correlates the response with this request. See [IDs](#7-ids) |
| `method` | string | Yes | The method to run. See [Method and event names](#8-method-and-event-names) |
| `params` | object | No | Named parameters. Absent means the method takes no parameters |

- `params`, when present, MUST be a JSON object. Positional parameters (arrays)
  and `null` are not allowed: named parameters map directly onto every
  platform's method signatures and stay readable when a parameter is added.
- A callee MUST treat an absent `params` and an empty object `{}` the same way.
- The callee MUST send exactly one response for each valid request it
  receives, unless the request is dropped for one of the reasons in
  [Malformed and unexpected messages](#11-malformed-and-unexpected-messages).
- The callee MAY answer requests in any order. Callers MUST NOT rely on
  responses arriving in the order the requests were sent.

A call from the JS side to a native method, with parameters:

```json
{ "id": "js-1", "method": "camera.takePhoto", "params": { "quality": 0.8 } }
```

A call without parameters:

```json
{ "id": "js-2", "method": "device.getInfo" }
```

## 5. Responses

A response answers one request. It is either a success response, with
`result`, or an error response, with `error` — never both.

| Member | Type | Required | Meaning |
|---|---|---|---|
| `id` | string | Yes | The `id` of the request being answered |
| `result` | any JSON value | One of `result` or `error` | The method's return value. `null` is a valid result |
| `error` | object | One of `result` or `error` | Why the request failed. See [Errors](#9-errors) |

- A method that returns nothing MUST answer with `"result": null`, so that
  success is always explicit.
- A response is sent only by the callee, and only for a request it received.

A success response:

```json
{ "id": "js-1", "result": { "uri": "file:///tmp/photo-0001.jpg" } }
```

A success response for a method that returns nothing:

```json
{ "id": "js-3", "result": null }
```

An error response from the application, with extra `data`:

```json
{ "id": "js-1", "error": { "code": 1001, "message": "Camera permission denied", "data": { "permission": "camera" } } }
```

## 6. Events

An event is a one-way message. It has no `id`, and it is never answered.

| Member | Type | Required | Meaning |
|---|---|---|---|
| `event` | string | Yes | The event name. See [Method and event names](#8-method-and-event-names) |
| `data` | any JSON value | No | The payload. Absent means the event carries no payload |

- Absent `data` and `"data": null` are different: the first carries no
  payload, the second carries the payload `null`. Implementations MUST pass
  the difference on to the application if their API can express it.
- A receiver that has no listener for an event MUST drop it silently. This is
  not an error, and it is not reported to the sender.
- Events are delivered in the order they were sent, as far as the transport
  preserves order. All transports in scope preserve the order of messages
  sent in one direction.
- An event from the native side is delivered only to a page whose origin the
  implementation's delivery configuration allows
  ([Origin rules for delivery](#121-origin-rules-for-delivery)); a refused
  event is dropped.

An event from the native side to the JS side:

```json
{ "event": "network.statusChanged", "data": { "online": false } }
```

An event without a payload:

```json
{ "event": "app.didBecomeActive" }
```

## 7. IDs

- An `id` is a string of 1 to 64 characters, each in the visible ASCII range
  U+0021 (`!`) to U+007E (`~`). Spaces and control characters are not allowed,
  so IDs can be logged and compared safely.
- IDs are strings, not numbers, because JSON numbers lose precision above
  2^53 in JavaScript and map to different integer types on each platform.
- The **caller** generates the ID of each request.
- A caller MUST NOT reuse an ID for as long as a response to the earlier
  request with that ID could still arrive: the lifetime of the page (one
  JavaScript context) that the request was exchanged with. Being unique among
  outstanding requests is not enough. A request that timed out or was
  cancelled stops being outstanding, but the callee may still answer it, and
  under [Both directions](#12-both-directions) that late response would
  settle a new request that reused the ID.
- A caller MAY start its IDs over (for example, reset its counter) only after
  the page the earlier requests were exchanged with is gone, such as after a
  reload or a navigation, and after it has settled every request sent to that
  page and stopped accepting responses from it. A per-side counter with a
  fixed prefix (such as `js-1`, `js-2`, …) that is never reset within a page
  satisfies these rules.
- **ID spaces are per caller.** Each side matches responses only against its
  own outstanding requests, so the JS side and the native side MAY use the
  same ID at the same time without conflict. Implementations SHOULD still use
  different prefixes on each side (such as `js-` and `native-`), which makes
  logs easier to read.
- A callee MUST copy the `id` of the request into its response unchanged.
- Callees are not required to detect a reused ID. If a caller breaks the
  rules above, which response it matches to which request is undefined.

## 8. Method and event names

- Method names and event names follow the same rule: two or more segments
  separated by `.`, each segment in lowerCamelCase — it starts with a
  lowercase ASCII letter, followed by ASCII letters and digits. The usual form
  is `module.member`, such as `camera.takePhoto` or `network.statusChanged`.
  - As a regular expression that must match the whole name:
    `^[a-z][a-zA-Z0-9]*([.][a-z][a-zA-Z0-9]*)+(?![\s\S])`. The final
    `(?![\s\S])` is used instead of `$` because `$` in some regular
    expression engines (such as Python's) also matches before a trailing
    newline. The schemas use the same form for the `id` rule.
- A name is at most 128 characters long.
- The first segment names the **module** that owns the method or event. A
  module is the unit for registration and for access control (such as the
  per-module origin allowlist,
  [#15](https://github.com/ProjectFlora/SlimBridge/issues/15)).
- **Reserved names**: the module `slimbridge` (every name that starts with
  `slimbridge.`) is reserved for the protocol itself, such as the handshake
  messages ([Handshake messages](#133-handshake-messages)). Applications
  MUST NOT register methods or events in it.
- Method names and event names are separate namespaces: a module MAY have a
  method and an event with the same name.

## 9. Errors

### 9.1 Error object

| Member | Type | Required | Meaning |
|---|---|---|---|
| `code` | integer | Yes | What went wrong. A 32-bit signed integer, from -2147483648 to 2147483647 |
| `message` | string | Yes | A short, human-readable description for logs and debugging. Programs MUST NOT parse it |
| `data` | any JSON value | No | Extra information, such as which parameter was invalid |

- Programs decide what to do from `code`, never from `message`.
- `message` and `data` MUST NOT contain secrets, because the web content
  receives them.

### 9.2 Reserved codes

Codes from -32768 to -32000 are reserved for the protocol. The codes from
-32700 to -32600 have the same meaning as in
[JSON-RPC 2.0](https://www.jsonrpc.org/specification#error_object), so they are
familiar; the codes from -32099 to -32000 are SlimBridge-specific.

| Code | Name | Meaning | Who produces it |
|---|---|---|---|
| -32700 | Parse error | The message is not valid JSON | Reported to the diagnostics hook only; never sent, because the request's `id` cannot be read |
| -32600 | Invalid message | The message is JSON but not a valid request (bad `method` name, or members of several kinds) | The callee, in a response, when the `id` is valid |
| -32601 | Method not found | No method with this name is registered | The callee |
| -32602 | Invalid params | `params` is not an object, or the method rejected the parameters | The callee (the method itself for parameter checks) |
| -32603 | Internal error | The callee failed while running the method, for example an uncaught exception in the handler | The callee |
| -32000 | Origin not allowed | The origin of the web content is not allowed to use this method's module | The native side, as callee |
| -32001 | Timeout | No response arrived within the caller's timeout | The caller, locally; never sent ([Call timeout and cancellation](#93-call-timeout-and-cancellation)) |
| -32002 | Cancelled | The caller cancelled the request, for example with an `AbortSignal` | The caller, locally; never sent ([Call timeout and cancellation](#93-call-timeout-and-cancellation)) |
| -32003 | Message too large | A message exceeded the size limit or the depth limit | The caller, locally, for a request; the callee, in a response, for a result |
| -32004 | Not connected | The handshake has not completed, or it ended without a native side | The caller, locally, for a call it cannot send ([Before the handshake completes](#136-sending-before-the-handshake-completes)); the callee, in a response, for a request received before its handshake completed ([Receiving before the handshake completes](#137-receiving-before-the-handshake-completes)) |
| -32005 | Unsupported protocol version | The two sides have no protocol version in common, or a later hello in a page does not offer the version already fixed for it | The native side, in its response to `slimbridge.hello`; the JS side, locally, for calls it cannot send because of that ([JS side states](#135-js-side-states)) |

- Codes in the reserved range that are not listed above are reserved for later
  versions. Applications MUST NOT produce them. A receiver that gets one MUST
  pass it on unchanged, as an error with an unknown code.
- Applications MAY use any code outside the reserved range. Positive codes are
  RECOMMENDED for application errors, so they never collide with codes added
  to this spec later.
- The native side MUST check the origin before it looks up the method, so
  that web content from an origin that is not allowed cannot learn which
  methods exist from the difference between -32000 and -32601.
- **Local errors**: an implementation reports errors it produces itself
  (Timeout, Cancelled, Message too large for an outgoing request, Not
  connected, and Unsupported protocol version for a call it cannot send) to its
  caller with the same error object, so the application handles local and
  remote failures the same way. A message over the depth limit is rejected
  locally the same way as one over the size limit.

Examples of reserved codes in error responses:

```json
{ "id": "js-4", "error": { "code": -32601, "message": "Method not found: camera.zoom" } }
```

```json
{ "id": "js-5", "error": { "code": -32602, "message": "Invalid params: quality must be a number", "data": { "param": "quality" } } }
```

```json
{ "id": "js-8", "error": { "code": -32000, "message": "Origin not allowed: https://evil.example" } }
```

```json
{ "id": "native-2", "error": { "code": -32004, "message": "Not connected: the handshake is not complete" } }
```

### 9.3 Call timeout and cancellation

- Every request the caller sends has a timeout. **The default timeout is
  30 seconds**, decided in
  [#9](https://github.com/ProjectFlora/SlimBridge/issues/9). Implementations
  MAY let the application change it per call, including disabling it.
- The timeout runs from when the application made the call, so it can end
  while the request is still queued
  ([Sending before the handshake completes](#136-sending-before-the-handshake-completes)).
- When the timeout ends, the request stops being outstanding
  ([Terms](#1-terms)) and the call fails with -32001 (Timeout), reported
  locally to its caller. Nothing is sent to the other side.
- The caller MAY let the application cancel a request before its response
  arrives, for example with an `AbortSignal` in the JavaScript package. A
  cancelled request stops being outstanding, and the call fails with
  -32002 (Cancelled), reported locally. Nothing is sent to the other side.
- v1 has no message that tells the callee a request was cancelled or timed
  out: the callee MAY run the method and answer it, and the late response is
  handled as a response that matches no outstanding request
  ([Malformed and unexpected messages](#11-malformed-and-unexpected-messages)).
  The request's `id` is never reused for the life of the page ([IDs](#7-ids)),
  so a late response can never settle another request.

## 10. Size limits

- The size of a message is the length in bytes of its JSON text encoded as
  UTF-8.
- **Limit**: every implementation MUST accept messages up to 1 MiB
  (1,048,576 bytes). An implementation MAY let the app configure a larger
  limit; both sides of a bridge SHOULD then be configured with the same limit.
  An implementation MUST NOT use a limit below 1 MiB.
- The bridge is meant for control messages, not bulk data. Apps that need to
  move large data SHOULD pass a reference (such as a URL the WebView can
  load) instead of the data.
- **Nesting depth**: every implementation MUST accept messages whose arrays
  and objects nest at least 512 levels deep. An implementation MAY enforce a
  deeper limit of its own; both sides of a bridge SHOULD then use the same
  limit. An implementation MUST NOT enforce a limit below 512 levels.
- A message nested deeper than an implementation's limit is dropped like an
  oversized message ([10.2 Receiving](#102-receiving)): the receiver stops
  processing it when it detects the excessive nesting, drops it without
  completing the parse, and reports it to the diagnostics hook. It does not
  answer, because it cannot read the `id` without completing the parse; a
  caller whose request is dropped this way receives -32001 (Timeout) when
  its configured timeout expires ([9.3 Call timeout and
  cancellation](#93-call-timeout-and-cancellation)). RFC 8259 §9 allows
  implementations to set nesting limits, so this limit is part of the
  protocol for interoperability: a message within the size limit but deeper
  than an implementation's limit is not "not valid JSON", and receivers
  MUST NOT report it as a parse error (-32700).

### 10.1 Sending

Senders MUST check the size and the depth before sending, because the receiver
cannot answer a message it does not parse.

| Message over the limit | What the sender does |
|---|---|
| Request | Do not send it. Reject the call locally with -32003 (Message too large) |
| Success response | Do not send it. Send an error response with the same `id` and -32003 instead |
| Error response | Do not send it. Send an error response with the same `id`, code -32003, and no `data` instead |
| Event | Do not send it. Report it to the diagnostics hook, and, if the API that emits events can return an error, return -32003 there |

The same rules apply to a message over the depth limit: the sender does not
send it, and rejects the call locally with -32003, or, for an event, reports it
to the diagnostics hook and returns -32003 there.

An error response sent in place of an oversized result:

```json
{ "id": "js-9", "error": { "code": -32003, "message": "Message too large: the result exceeds 1048576 bytes" } }
```

### 10.2 Receiving

- A receiver that gets a message above its size limit, or nested deeper than
  its depth limit, MUST drop it without parsing it, and report it to the
  diagnostics hook. It does not answer, because it cannot read the `id`
  without parsing; a caller whose request is dropped this way sees a timeout
  (-32001).
- A receiver MAY handle a message some time after it received it, for example
  to parse it on another thread. It MUST then still handle the messages of a
  page in the order they arrived, and it MUST bound the messages that wait:
  - A message waits from when it is received until the receiver has applied it
    (the table in
    [Malformed and unexpected messages](#11-malformed-and-unexpected-messages))
    or discarded it. A message that is parsed but not applied yet still waits.
  - The bound on the total size of the waiting messages MUST NOT be lower than
    the larger of 16 MiB (16,777,216 bytes) and the receiver's message size
    limit, so that a message within the size limit always fits when nothing
    waits. A receiver MAY also bound their number, at 65,536 messages or more.
    The bounds are not configurable in v1.
  - A message that does not fit is dropped and reported to the diagnostics
    hook. The messages that already wait are kept. It is not answered, for the
    same reason as a message over the size limit, and its caller sees a
    timeout (-32001). This applies to every message, also one from an origin
    that is allowed.
  - When a page is gone, the receiver discards the messages of that page that
    still wait. A native side that cannot tell which page a message from a
    frame other than the main frame belongs to handles that message as usual:
    it is refused or dropped on every page
    ([Malformed and unexpected messages](#11-malformed-and-unexpected-messages)).

## 11. Malformed and unexpected messages

Receivers MUST NOT throw, crash, or stop processing later messages because
of a bad message. What they do depends on how much of the message they can
read. The receiver checks the rows of this table in order and applies the
first row that matches, so a message that matches several rows gets exactly
one outcome. A message that matches no row is a valid message that the
receiver can handle (a request for a registered method, a response that
matches an outstanding request, or an event with a listener). It continues
through normal processing: the request is dispatched to its handler, the
response settles its request, and the event is delivered to its listeners.
The size limit, the depth limit, and the bound on waiting messages
([Size limits](#10-size-limits)) apply before this table.
Handshake messages count as a registered method or an event with a listener
on the side that handles them ([Handshake messages](#133-handshake-messages)).
On the native side, a request that reaches the Method not found row is first
checked against the origin rule ([Reserved codes](#92-reserved-codes)), so a
request from an origin that is not allowed gets -32000 (Origin not allowed)
whether or not its method is registered.

| Received | What the receiver does |
|---|---|
| Not valid JSON | Drop it; report Parse error (-32700) to the diagnostics hook |
| Valid JSON, but an object in it, at any depth, has duplicate member names | Drop it; report it to the diagnostics hook. It is not answered, even if it has an `id`, because receivers that keep different values of a duplicated member would disagree on what the message says |
| Valid JSON, but the top-level value is not an object | Drop it; report it to the diagnostics hook |
| An object with `method` and a valid `id`, but a `method` that is not a valid name, or members of several kinds | Answer with an error response, Invalid message (-32600) |
| A request that passes the row above (a valid `id`, a valid `method` name, and members of only one kind), but `params` that is present and not an object | Answer with an error response, Invalid params (-32602) |
| An object with `method` but a missing or invalid `id` | Drop it; report it to the diagnostics hook. There is no `id` to answer to, and the protocol never sends a response without a valid `id` |
| A valid request other than `slimbridge.hello`, received before the receiver's handshake is complete | Answer with Not connected (-32004). See [Receiving before the handshake completes](#137-receiving-before-the-handshake-completes) |
| A valid request for a method that is not registered | Answer with Method not found (-32601) |
| An object that matches no kind and has no `method` (for example an invalid response or event) | Drop it; report it to the diagnostics hook |
| A valid response whose `id` matches no outstanding request (unknown, already answered, timed out, or cancelled) | Drop it silently. It MAY be reported to the diagnostics hook |
| A valid event other than `slimbridge.ready`, received before the receiver's handshake is complete | Drop it; report it to the diagnostics hook |
| A valid event with no listener | Drop it silently (see [Events](#6-events)) |

- For example, `{ "id": "js-1", "method": "device.getInfo", "params": [], "event": "device.changed" }`
  has members of several kinds and a `params` array. The -32600 row comes
  first, so the answer is Invalid message (-32600), not Invalid params
  (-32602).
- Error responses are never answered, so a malformed response can never start
  a loop of errors between the two sides.
- An invalid request that the receiver can answer (with -32600 or -32602)
  still settles the caller's request, so it does not have to wait for its
  timeout.

An error response to a request whose `method` is not a valid name:

```json
{ "id": "js-6", "error": { "code": -32600, "message": "Invalid message: method is not a valid name" } }
```

Examples of messages that are not valid (they appear in the schema checks as
invalid examples):

| Message | Why it is invalid |
|---|---|
| `{ "id": 1, "method": "device.getInfo" }` | `id` is a number |
| `{ "id": "js-1", "method": "getInfo" }` | `method` has only one segment |
| `{ "id": "js-1", "method": "camera.takePhoto", "params": [0.8] }` | `params` is an array |
| `{ "id": "js-1", "result": 1, "error": { "code": -32603, "message": "Internal error" } }` | Both `result` and `error` |
| `{ "id": null, "error": { "code": -32700, "message": "Parse error" } }` | `id` is `null`; responses always carry a valid `id` |
| `{ "id": "native-1", "event": "network.statusChanged", "data": { "online": true } }` | An event with an `id` |

## 12. Both directions

The protocol is symmetric: every message kind can flow in both directions.

| Direction | Requests and responses | Events |
|---|---|---|
| JS → native | The JS side calls a method the native side registered | The JS side notifies the native side, for example of a page state change |
| Native → JS | The native side calls a method the JS side registered | The native side pushes an event into the page |

- The same rules apply in both directions: the caller generates the `id`, the
  callee answers once, and each side matches responses only against its own
  outstanding requests.
- Each side's public API decides which of these it exposes. This spec only
  fixes what goes on the wire.

A call from the native side to the JS side, and its response:

```json
{ "id": "native-1", "method": "page.getScrollPosition" }
```

```json
{ "id": "native-1", "result": { "x": 0, "y": 480 } }
```

An event from the JS side to the native side:

```json
{ "event": "page.visibilityChanged", "data": { "visible": true } }
```

### 12.1 Origin rules for delivery

A web view can navigate to any origin: after a navigation, the page in the
main frame may be one the application does not control, and its JS side can
register handlers and listeners like any other page. An implementation MUST
NOT deliver an **application-level** message — an event the application
sends, or a call it makes — to a page whose main frame's origin is not allowed
by the implementation's **delivery configuration**. The configuration is the
implementation's own (an allowlist the application sets, or origins fixed
when the implementation attaches), but it MUST refuse by default: with no
origin allowed, no application-level message is delivered.

- A refused call is settled locally with -32004 (Not connected): the request
  is never sent to the page.
- A refused event is dropped. An implementation whose API has a diagnostics
  hook reports the drop there.

These messages are not application-level, and are not subject to the rule:

- The result of `slimbridge.hello` and `slimbridge.ready`, which complete the
  handshake ([Handshake and versioning](#13-handshake-and-versioning)). The
  handshake itself is not restricted by the delivery configuration.
- `slimbridge.ping`, which checks that the page is connected
  ([Connection check](#connection-check)). It carries nothing of the
  application. The queue that its answer releases is application-level, so the
  rule applies to each message of it.
- A response to a request from the page, which goes back to the frame that
  sent it.

An implementation enforces the rule against the origin it has recorded for
the page it delivers to, and a delivery runs in the main frame's current
document. A transport that cannot bind a delivery to a specific document
leaves one window: between a navigation committing and the implementation
learning of the new page, a message the application makes in that window is
still checked against the page it left, and can reach the successor page. An
implementation whose transport has this limitation MAY deliver in that
window. What such a delivery can reach depends on the successor page. A page
whose handshake is not complete is protected: per
[Receiving before the handshake completes](#137-receiving-before-the-handshake-completes),
its receiving side drops the application events it receives and answers the
calls with -32004, so its application code does not run for them. A page
restored from the back/forward cache is not protected that way: it keeps its
JavaScript context, including a shim whose handshake is complete, and can
dispatch a message of the window to the application code of the page it
restored.

## 13. Handshake and versioning

At the start of each page, the two sides run a handshake: the JS side learns
that a native side is there, and the two sides agree on the protocol version
they use for the rest of the page. Until the handshake completes, neither side
sends application messages. The handshake uses ordinary messages in the
reserved `slimbridge` module ([Method and event names](#8-method-and-event-names)),
so it needs no new top-level members.

### 13.1 Protocol versions

- This document defines protocol version **1**.
- A protocol version is a positive integer. A new version is defined only for
  a change that a side implementing an earlier version would misread or
  reject, such as changing the meaning of a member, making an optional member
  required, or adding a message kind.
- Changes that sides of the same version already handle correctly stay within
  that version, as revisions of this document: new optional members (ignored
  under the unknown-member rule in [Message kinds](#3-message-kinds)), new
  codes in the reserved range (passed on unchanged under
  [Reserved codes](#92-reserved-codes)), and new `slimbridge.*` methods or
  events that an older side answers with -32601 or drops.
- Each side supports one or more versions. The handshake picks one version
  for the page, and both sides then follow only that version's rules until
  the page is gone.
- The handshake messages ([Handshake messages](#133-handshake-messages)) keep
  the same shape in every protocol version, so that any two sides can always
  find out whether they share a version.
- **No capability flags**: in v1, what a side can do on the wire is fully
  determined by the version. Whether a method exists is learned per call
  (-32601), which keeps the origin rule in [Reserved codes](#92-reserved-codes)
  intact: the handshake never tells the page which methods exist. Flags would
  also multiply the combinations every implementation must test. A later
  version MAY add members to the handshake messages for this.

### 13.2 Protocol versions and package versions

- **Version 1 is final.** A change that lets two sides that both follow
  version 1 stop working together needs a new protocol version. That includes
  a change to the messages, to what a side must accept, and to how it must
  answer. This document can still change without one to clarify a rule, or to
  change what one side does on its own when the other side cannot tell the
  difference.
- The protocol version is independent of the package version. A package
  release does not change the protocol version, and a package's version
  number does not encode it. From 0.3.0 on, every SlimBridge package (the
  npm package, the Swift package, and the other platform packages) is
  released with one shared version number; see
  [Versioning and releases](../CONTRIBUTING.md#versioning-and-releases).
- Every package MUST document the protocol versions it supports, in its
  README and in the release notes of every release that changes them. The JS
  side's list is built into the injected shim
  ([#10](https://github.com/ProjectFlora/SlimBridge/issues/10)).
- Adding support for a protocol version is a minor release (or larger) of a
  package. Dropping support for one is a major release, because a page or
  app that supports only the dropped version stops connecting.
- A JS side and a native side from any two releases work together if and
  only if their lists share a version. The handshake detects the other case
  at the start of the page (-32005), so it never surfaces as a failure of
  some later message.

### 13.3 Handshake messages

| Message | Kind | Sent by | Contents |
|---|---|---|---|
| `slimbridge.hello` | Request | The JS side | `params.versions`: the versions the JS side supports |
| Hello result | Success response to `slimbridge.hello` | The native side | `result.version`: the version chosen for the page |
| Hello version mismatch | Error response to `slimbridge.hello`, code -32005 | The native side | `error.data.versions`: the versions the native side supports, or only the page's fixed version once its handshake is complete ([Starting the handshake](#134-starting-the-handshake)) |
| `slimbridge.ready` | Event | The native side | No `data` |
| `slimbridge.ping` | Request | The native side | No `params`. Checks that the JS side is connected ([Connection check](#connection-check)) |

- `versions` is a non-empty array of unique positive integers (at most
  2147483647), in any order.
- `version` MUST be one of the versions in the `params.versions` of the hello
  it answers, and one the native side supports. Until its handshake is
  complete, the native side chooses the highest version in both lists. After
  that, it answers only with the version already fixed for the page
  ([Starting the handshake](#134-starting-the-handshake)).
- A later protocol version MAY add members to `params`, `result`, and
  `error.data`, and MAY add `data` to `slimbridge.ready`. Receivers MUST ignore
  members they do not know there, and MUST ignore `data` on
  `slimbridge.ready`.
- A hello request follows [IDs](#7-ids) like any other request: its `id`
  comes from the JS side's usual ID sequence.
- The JS side MUST answer every `slimbridge.ping`: with Not connected (-32004)
  while it is not `connected`, and with any other response once it is. In v1 a
  `connected` JS side answers with Method not found (-32601), as it does for
  every other request in the `slimbridge` module, so a JS side needs nothing
  new to be checked. A later version MAY answer with a result. The `id`
  follows [IDs](#7-ids) like that of any other request.
- Only the JS side sends `slimbridge.hello`, and only the native side sends
  `slimbridge.ready` and `slimbridge.ping`. A JS side that receives a `slimbridge.hello` request
  answers it with Method not found (-32601); a native side that receives a
  `slimbridge.ready` event drops it silently, as an event with no listener.
- Other names in the `slimbridge` module are not defined by v1: a request for
  one is answered with Method not found (-32601) (or with Not connected,
  -32004, before the handshake completes; see
  [Receiving before the handshake completes](#137-receiving-before-the-handshake-completes)),
  and an event is dropped silently, as an event with no listener.
- Implementations handle `slimbridge.*` messages themselves and MUST NOT pass
  them to application handlers or listeners.
- The `slimbridge` module is not subject to the per-module origin allowlist
  ([#15](https://github.com/ProjectFlora/SlimBridge/issues/15)). A native side
  that serves no module at all to the page's origin MAY answer
  `slimbridge.hello` with Origin not allowed (-32000), and the JS side then
  treats the native side as missing.

The hello request, and its result:

```json
{ "id": "js-1", "method": "slimbridge.hello", "params": { "versions": [1] } }
```

```json
{ "id": "js-1", "result": { "version": 1 } }
```

A JS side that supports two versions offers both; a native side that supports
only version 1 answers with the same result as above:

```json
{ "id": "js-1", "method": "slimbridge.hello", "params": { "versions": [1, 2] } }
```

The ready event:

```json
{ "event": "slimbridge.ready" }
```

### 13.4 Starting the handshake

- **JS side**: the JS side starts when the shim or library initializes in the
  page, in the `connecting` state ([JS side states](#135-js-side-states)). It
  sends a hello as soon as its transport can send. After that, it sends a new
  hello, with a new `id`, every time it receives `slimbridge.ready` while it
  is `connecting` or `unavailable`.
- **Native side**: the native side sends `slimbridge.ready` at least once in
  each page, as soon as it can both receive a hello from the page and send
  messages to it. It MAY send it again in the same page.
- The native side MUST answer every hello it receives, except one that it
  drops under [Receiving](#102-receiving): it has not read that message, so it
  does not know that it is a hello. A JS side sends its hello before any
  application message, so the hello normally finds room among the waiting
  messages. A JS side whose hello was dropped stays `connecting` until its
  handshake wait ends, and sends a new hello when it receives the next
  `slimbridge.ready`.
- The native side's handshake is **complete** once it has sent a hello result
  in the current page. A hello version mismatch, or any other error response,
  does not complete it. The JS side's handshake is complete in the
  `connected` state.
- A hello result counts as **sent** once the native side has handed it to its
  transport, even if the transport then reports, at once or later, that it
  could not deliver it. After such a failure the native side's handshake
  stays complete and its version stays fixed: it handles the page's requests,
  and answers a later hello as described below. Whether it sends the
  application's own messages is decided by the
  [connection check](#connection-check), not by the handshake.
- **The first hello result fixes the version for the page.** The version in
  the first hello result the native side sends in a page is the page's
  version, and the native side MUST NOT change it until the page is gone, even
  when a later hello would have a higher version in common. It answers every
  later hello in that page as follows:
  - If the hello's `params.versions` contains the fixed version: with a hello
    result whose `version` is the fixed version.
  - Otherwise: with a hello version mismatch (-32005) whose
    `error.data.versions` is an array holding only the fixed version, the
    only version the native side can still use in this page. Its handshake
    stays complete, and its version stays fixed.
- A conforming JS side offers the same list in every hello of a page, and
  sends no hello once `connected`, so a later hello normally gets the same
  result as the first. The rule above keeps the two sides on one version when
  that does not hold, for example when the page starts a second copy of the
  JS side, or when a JS side changes its list in the middle of a page.
- The native side keeps its handshake state for the lifetime of the page. A
  new page starts a new handshake on both sides.

Both signals are needed, because either side can come up first:

| Situation | What starts the handshake |
|---|---|
| The native side is attached before the page loads (for example a handler registered on the WebView configuration) | The JS side's first hello. The `slimbridge.ready` sent at page start arrives before the JS side listens, or while it is already `connected`, and is ignored |
| The native side attaches after the JS side starts (for example a message port delivered after the page loads, or a host handler added late), so the first hello is lost or never sent | `slimbridge.ready`, which makes the JS side send a new hello |

A JS-only hello would be lost when the native side attaches late; a
native-only ready signal would be lost when the JS side is not listening yet.

The recovery by `slimbridge.ready` presumes that the JS side can receive the
signal and send the new hello, that is, that it has a transport channel. A
JS-side implementation that starts with no channel and does not detect one
later (for example, an injected shim on a page whose platform API appears
only after injection) cannot receive `slimbridge.ready` and cannot send a
hello: its handshake wait ends in `unavailable` and stays there. An
application in that situation creates a new bridge once the platform API is
present; the native side answers its hello as it answers any other, so the
new bridge completes the handshake without another `slimbridge.ready`.

#### Connection check

A hello result can be lost, and a transport that reports no failure does not
prove that it arrived. The native side therefore asks the page before it sends
the application's calls and events. For each page it keeps one of these
states, next to its handshake state. The state decides only whether
application-level messages go out. The handshake state alone decides how the
page's requests are answered: the native side MUST NOT refuse a request because
the page is not confirmed.

| State | Application calls and events | Entered when |
|---|---|---|
| `unchecked` | Queued ([Sending before the handshake completes](#136-sending-before-the-handshake-completes)) | The page starts |
| `checking` | Queued, under the same bound | The native side sent a hello result, or a page that was not confirmed is restored after its handshake completed |
| `confirmed` | Sent. The queue is sent first, in order | The page showed that it is connected (rules 3 and 4) |
| `failed` | Not sent. Queued and new calls reject locally with Not connected (-32004); queued and new events are dropped and reported to the diagnostics hook | The check ended without a confirmation (rules 5 and 6) |

1. Right after **every** hello result, also one for a later hello, the native
   side enters `checking` and sends a new `slimbridge.ping`. A conforming JS
   side sends no hello once `connected`, so a later hello means that the page
   now has a JS side that is not connected. A hello version mismatch (-32005)
   does not change the state.
2. Only the response to the **latest** ping counts. A response to an earlier
   one is dropped silently, like any response that matches no outstanding
   request.
3. A response with an error whose `code` is -32004 says that the JS side is not
   connected (rule 5). Any other valid response, a result included, confirms
   the page.
4. A valid request or event from the page's main frame, whose name is not in
   the `slimbridge` module, also confirms the page, from `checking` or
   `failed`: a conforming JS side sends one only once it is `connected`. This
   holds whether or not the request is then refused, for example with -32000.
   The native side sends its queue first and then handles the message. The
   [origin rules for delivery](#121-origin-rules-for-delivery) still apply to
   every message of the queue.
5. On a -32004 answer, the native side sends `slimbridge.ready` and then a new
   ping, after it has handled the messages that it had already received by
   then. It sends neither if one of those messages confirmed the page or
   started a newer check. It does this at most **3 times**, counted until the
   page is confirmed or gone; a hello does not reset the count. The next -32004
   answer makes the page `failed`.
6. If the transport reports that it could not deliver the latest ping, the page
   becomes `failed` at once.
7. There is no time limit for the answer. While none comes, calls end with
   their own timeout, and what is still queued is settled when the page is
   gone.
8. A receiver that bounds its waiting messages
   ([Receiving](#102-receiving)) can drop the answer to a ping unread. A native
   side that drops a message which the page's main frame may have sent, while
   the page is `checking`, sends one new ping once no message of the page
   waits. This is not one of the 3 retries of rule 5.

- The ready signal and the ping of rule 5 belong together. A JS side that is
  `connecting` or `unavailable` sends a new hello when it receives the ready
  signal, and the result of that hello starts a new check. A JS side that
  connected in the meantime ignores the ready signal, and its answer to the
  ping confirms it. An `incompatible` JS side ignores the ready signal and
  answers -32004 until the limit.
- A page that is restored with its JavaScript context, for example from the
  back/forward cache, sends no new hello. An implementation that recognizes
  such a page keeps whether the page was confirmed: a confirmed page stays
  confirmed, and any other page whose handshake was complete starts a new
  check with a new count.
- The check assumes that one JS side at a time answers on a transport. When
  several copies of the JS side share one transport and all answer, the first
  response to the latest ping decides, and v1 does not say which copy that is.
- The check costs one round trip before the native side's queue is sent.
  Responses never wait for it.

The ping, and the answer of a `connected` JS side:

```json
{ "id": "native-ping-1", "method": "slimbridge.ping" }
```

```json
{ "id": "native-ping-1", "error": { "code": -32601, "message": "Method not found: slimbridge.ping" } }
```

### 13.5 JS side states

| State | Entered when | Application messages |
|---|---|---|
| `connecting` | The JS side starts, or it receives `slimbridge.ready` while `unavailable` (a new handshake wait starts) | Queued ([Sending before the handshake completes](#136-sending-before-the-handshake-completes)) |
| `connected` | A hello result arrives whose `version` is one the JS side offered | Sent. The queue is sent first, in order |
| `unavailable` | The handshake wait ends without a hello result, or a hello is answered with an error other than -32005 | Not sent. Queued and new calls reject locally with Not connected (-32004); queued and new events are dropped and reported to the diagnostics hook |
| `incompatible` | A hello is answered with an error response whose `code` is Unsupported protocol version (-32005), whatever its `error.data` (see below), or with a result that is not an object whose `version` is one the JS side offered | Not sent. Queued and new calls reject locally with Unsupported protocol version (-32005); queued and new events are dropped and reported to the diagnostics hook |

- **Native side missing**: the handshake wait starts when the JS side enters
  `connecting`. Its default is 10 seconds; implementations MAY let the
  application change it. An implementation MAY end the wait early when it can
  tell for certain that no native side can answer in this page, for example
  when no transport exists and none can appear later on its platform.
- **A version mismatch is recognized by its code alone.** A conforming native
  side always sends `error.data.versions`, and `handshake.schema.json`
  requires it. The JS side still enters `incompatible` on any error response
  to a hello whose `code` is -32005, even when `error.data` or
  `error.data.versions` is missing or does not follow
  [Handshake messages](#133-handshake-messages). It then behaves exactly as
  after a well-formed mismatch: queued and new calls reject locally with
  -32005, and queued and new events are dropped and reported to the
  diagnostics hook. `error.data.versions` only tells the application and the
  diagnostics hook which versions the native side supports; when it is
  missing or malformed, the JS side reports that to the diagnostics hook
  and exposes no native versions. Treating such a reply as no answer would
  make the handshake wait report a native side that did answer as missing.
- While `connecting` or `unavailable`, every hello response is handled as the
  table says, so a hello result that arrives after the wait ended still
  connects. While `connected` or `incompatible`, the JS side ignores
  `slimbridge.ready` and every further hello response.
- `connected` and `incompatible` last until the page is gone.
- A hello request is not subject to the call timeout
  ([Call timeout and cancellation](#93-call-timeout-and-cancellation)) and is
  never cancelled: it stays outstanding until it is answered or the page is
  gone.
  The handshake wait, not a timeout, decides when the native side counts as
  missing.
- Implementations SHOULD let the application observe the state, for example
  to wait for `connected` or to tell that the page runs outside an app. The
  API for this is defined by each implementation
  ([#7](https://github.com/ProjectFlora/SlimBridge/issues/7)).

### 13.6 Sending before the handshake completes

Before its handshake is complete, a side sends only handshake messages and
responses. It does not send the application's requests and events yet; it
queues them instead. These rules apply to both sides:

- Requests and events go into one first-in, first-out queue, so their order
  is kept. Responses are never queued.
- The size check of [Sending](#101-sending) happens when the application makes
  the call or emits the event, before the message is queued.
- The native side also queues its requests and events after its handshake is
  complete, until the page is confirmed
  ([Connection check](#connection-check)).
- Each side sends the whole queue, in order, before any later request or event:
  the JS side right after it receives the hello result, and the native side
  when the page is confirmed.
- A queued call's own timeout
  ([Call timeout and cancellation](#93-call-timeout-and-cancellation)) runs
  from when the application made the call, so it can end while the call is
  still queued. A call that times out (-32001) or is cancelled (-32002)
  while queued is removed from the queue and never sent.
- Implementations SHOULD bound the queue by the total size of the messages
  it holds: the sum of the sizes ([Size limits](#10-size-limits)) of the
  queued requests and events. The bound is the larger of 16 MiB
  (16,777,216 bytes) and the implementation's message size limit, so that a
  message within the size limit always fits in an empty queue. It is not
  configurable in v1. The bound is checked when a message joins the queue:
  a call that does not fit rejects locally with Not connected (-32004), and
  an event that does not fit is dropped and reported to the diagnostics
  hook. The total goes down as messages leave the queue, whether they are
  sent at the flush, time out, are cancelled, or are dropped when the page
  is gone.
- The JS side empties its queue as the table in
  [JS side states](#135-js-side-states) says when it becomes `unavailable` or
  `incompatible`.
- The native side empties its queue when the connection check fails, as the
  table in [Connection check](#connection-check) says.
- The native side has no handshake wait, because it cannot tell whether a
  page will ever start a handshake. When the page is gone (a navigation, a
  reload, or the WebView is destroyed), it rejects its queued calls, and its
  outstanding requests to that page, with Not connected (-32004), and drops its
  queued events.

### 13.7 Receiving before the handshake completes

A side that follows
[Sending before the handshake completes](#136-sending-before-the-handshake-completes)
does not normally send an application message to a side whose handshake is not
complete. The native side completes its handshake before it sends the hello
result, so it is ready for everything that a `connected` JS side sends. The
native side sends its own application messages only to a page that is confirmed.
These rules, which are also rows of the table in
[Malformed and unexpected messages](#11-malformed-and-unexpected-messages),
keep a receiver safe in the cases that remain, and from a side that does not
follow the sending rules:

- A valid request other than `slimbridge.hello` is answered with Not
  connected (-32004). It is checked before Method not found, so the answer
  tells nothing about which methods exist.
- A valid event other than `slimbridge.ready` is dropped and reported to the
  diagnostics hook.
- Responses are handled as usual: a hello response settles its hello, and any
  other response matches no outstanding request and is dropped silently.

**A hello result that is not delivered.** The native side's handshake is
complete even when its hello result is lost
([Starting the handshake](#134-starting-the-handshake)), but the JS side is
then still `connecting`, or already `unavailable`. The
[connection check](#connection-check) finds this out and starts the handshake
again, and no application message reaches the page meanwhile. What remains:

- A page that never answers a ping, for example because its JS side was closed
  or its answers are lost, stays `checking`. The application's calls then end
  with their timeout, and its events are dropped and reported only when the
  page is gone.
- A confirmed page can start a new copy of the JS side. Until the native side
  handles the hello of that copy, it sends application messages as before, and
  they can reach a copy that is not connected yet. That copy answers the
  requests with Not connected (-32004), and drops the events and reports them
  to its diagnostics hook.

### 13.8 Sequence examples

**Normal start.** The native side is attached before the page loads. The
application on each side makes a call before the handshake completes, and
both calls wait in the queues.

```mermaid
sequenceDiagram
    participant JS as JS side
    participant N as Native side
    N->>JS: slimbridge.ready (sent at page start)
    Note over JS: Ignored: the JS side is not listening yet
    Note over JS: connecting. App calls device.getInfo (queued)
    Note over N: App calls page.getScrollPosition (queued)
    JS->>N: slimbridge.hello, id js-1, versions [1]
    N->>JS: result for js-1, version 1
    N->>JS: slimbridge.ping, id native-ping-1
    Note over N: Handshake complete, checking the connection
    Note over JS: connected on the js-1 result, sends its queue first
    JS->>N: device.getInfo, id js-2
    Note over N: The request confirms the page, sends its queue
    N->>JS: page.getScrollPosition, id native-1
    N->>JS: result for js-2
    JS->>N: error -32601 for native-ping-1 (dropped: already confirmed)
    JS->>N: result for native-1
```

The hello and its result are the first two examples in
[Handshake messages](#133-handshake-messages). The queued calls are then sent
as ordinary requests:

```json
{ "id": "native-1", "method": "page.getScrollPosition" }
```

```json
{ "id": "js-2", "method": "device.getInfo" }
```

In a page that sends nothing of its own, the -32601 answer to the ping confirms
the page, and the native side sends its queue then.

**Lost hello result.** The transport loses the hello result and delivers the
messages after it. The application on the native side has made a call.

```mermaid
sequenceDiagram
    participant JS as JS side
    participant N as Native side
    Note over JS: connecting
    Note over N: App calls page.getScrollPosition (queued)
    JS->>N: slimbridge.hello, id js-1, versions [1]
    N-xJS: result for js-1, version 1 (lost)
    N->>JS: slimbridge.ping, id native-ping-1
    JS->>N: error -32004 for native-ping-1
    Note over N: Not connected: first retry
    N->>JS: slimbridge.ready
    N->>JS: slimbridge.ping, id native-ping-2
    JS->>N: slimbridge.hello, id js-2, versions [1]
    JS->>N: error -32004 for native-ping-2
    N->>JS: result for js-2, version 1
    N->>JS: slimbridge.ping, id native-ping-3
    Note over N: The answer to native-ping-2 is ignored: it is not the latest ping
    Note over JS: connected
    JS->>N: error -32601 for native-ping-3
    Note over N: Confirmed, sends its queue
    N->>JS: page.getScrollPosition, id native-1
```

**Native side attaches late.** The first hello is lost because no native
handler exists yet. The ready event makes the JS side send a new one.

```mermaid
sequenceDiagram
    participant JS as JS side
    participant N as Native side
    Note over JS: connecting
    JS-xN: slimbridge.hello, id js-1 (lost: no handler yet)
    Note over N: Native side attaches
    N->>JS: slimbridge.ready
    JS->>N: slimbridge.hello, id js-2, versions [1]
    N->>JS: result for js-2, version 1
    Note over JS: connected
```

The new hello is the same as the first one except for its `id`. `js-1` stays
outstanding; it is never answered, and it does not matter.

**Native side missing.** The page runs outside an app, or the app never
attaches the native side.

```mermaid
sequenceDiagram
    participant App as Application (JS)
    participant JS as JS side
    participant T as Transport (no native side)
    Note over JS: connecting
    JS-xT: slimbridge.hello, id js-1 (no one answers)
    App->>JS: call device.getInfo (queued)
    Note over JS: Handshake wait ends (10 seconds): unavailable
    JS->>App: reject with Not connected (-32004)
    App->>JS: call device.getInfo
    JS->>App: reject at once with Not connected (-32004)
```

The calls reject locally with the error object
`{ "code": -32004, "message": "Not connected: no native side answered the handshake" }`.
If the native side attaches later in the page, its `slimbridge.ready` moves
the JS side back to `connecting`, as in the previous example.

**Version mismatch.** The JS side supports only version 1; the native side
supports only version 2.

```mermaid
sequenceDiagram
    participant JS as JS side
    participant N as Native side
    Note over JS: connecting. App calls device.getInfo (queued)
    JS->>N: slimbridge.hello, id js-1, versions [1]
    N->>JS: error for js-1, -32005, native versions [2]
    Note over JS: incompatible. The queued call rejects with -32005
```

The hello is the first example in [Handshake messages](#133-handshake-messages),
and the native side answers it with:

```json
{ "id": "js-1", "error": { "code": -32005, "message": "Unsupported protocol version: no version in common", "data": { "versions": [2] } } }
```

The native side's handshake is not complete, so it keeps its own queue and
answers any application request with Not connected (-32004) until the page is
gone.

**Later hellos after the version is fixed.** The native side supports
versions 1 and 2. The page starts a second copy of the JS side after the
first one connected, and the second copy offers a different list.

```mermaid
sequenceDiagram
    participant A as JS side A (first copy)
    participant B as JS side B (second copy)
    participant N as Native side (versions [1, 2])
    A->>N: slimbridge.hello, id a-1, versions [1]
    N->>A: result for a-1, version 1
    Note over N: Handshake complete. Version 1 is fixed for the page
    Note over A: connected, version 1
    B->>N: slimbridge.hello, id b-1, versions [1, 2]
    N->>B: result for b-1, version 1 (not 2: the version is fixed)
    Note over B: connected, version 1
```

Both copies use version 1 for the whole page. If B had offered only `[2]`,
the native side would have answered b-1 with -32005 and
`error.data.versions` set to `[1]`: B would become `incompatible`, while A
and the native side stay on version 1.

## 14. JSON Schemas and examples

The schemas use JSON Schema draft 2020-12:

| Schema | Validates |
|---|---|
| [`schema/message.schema.json`](schema/message.schema.json) | Any message (exactly one of the three kinds). It also defines the shared `id` and name rules |
| [`schema/request.schema.json`](schema/request.schema.json) | A request |
| [`schema/response.schema.json`](schema/response.schema.json) | A success or error response |
| [`schema/event.schema.json`](schema/event.schema.json) | An event |
| [`schema/error.schema.json`](schema/error.schema.json) | The error object |
| [`schema/handshake.schema.json`](schema/handshake.schema.json) | A handshake message ([Handshake messages](#133-handshake-messages)). A handshake message also validates against `message.schema.json` |

- The schemas check the structure of a single message. They cannot check the
  rules that need state or context: the size limit, duplicate member names,
  ID reuse, whether a response matches an outstanding request, and whether a
  response answers a `slimbridge.hello` request.
- The schemas allow unknown top-level members, as [Message kinds](#3-message-kinds)
  requires of receivers. A sender adding them is still not conforming.
- [`examples/valid/`](examples/valid/) holds messages that MUST validate, and
  [`examples/invalid/`](examples/invalid/) holds messages that MUST NOT.
- [`examples/handshake/valid/`](examples/handshake/valid/) holds handshake
  messages, which MUST validate against both `message.schema.json` and
  `handshake.schema.json`.
  [`examples/handshake/invalid/`](examples/handshake/invalid/) holds messages
  that MUST validate against `message.schema.json` but MUST NOT validate
  against `handshake.schema.json`: well-formed messages that are not valid
  handshake messages. A conforming sender never sends them. How a receiver
  handles one is defined in [Handshake and versioning](#13-handshake-and-versioning);
  for example, a -32005 reply without `error.data.versions` still makes the
  JS side `incompatible` ([JS side states](#135-js-side-states)).
- Every JSON example in this document is one of the files in
  `examples/valid/` or `examples/handshake/valid/`.
- To check them, run [`tools/validate_examples.py`](tools/validate_examples.py)
  (see [`spec/README.md`](README.md)).

## 15. Open questions

These are not decided by v1 and are left for later issues or versions:

1. **Cancellation on the wire**: v1 does not define a message that tells the
   callee a request was cancelled or timed out (the default call timeout is
   decided, [Call timeout and cancellation](#93-call-timeout-and-cancellation)).
   A cancel message, if needed, would be a later protocol version.
2. **Binary data**: v1 carries JSON only. Whether a later version adds a
   binary or chunked transfer, or keeps recommending references, is open.
3. **Exposing JS → native events**: the wire allows events in both
   directions. Whether the JS package exposes an API to emit them is decided
   with the TypeScript core ([#7](https://github.com/ProjectFlora/SlimBridge/issues/7)).
