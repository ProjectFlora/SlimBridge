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

Status: draft for v1. The handshake, ready signal, and protocol versioning are
defined separately ([#6](https://github.com/ProjectFlora/SlimBridge/issues/6)).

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
13. [JSON Schemas and examples](#13-json-schemas-and-examples)
14. [Open questions](#14-open-questions)

## 1. Terms

- **Side**: one end of the bridge — the **JS side** (web content in the
  WebView) or the **native side** (the host app's adapter).
- **Sender** and **receiver**: the side that sends and the side that receives a
  given message.
- **Caller**: the side that sends a request. **Callee**: the side that receives
  it and sends the response.
- **Outstanding request**: a request the caller has sent and for which it has
  not yet received a response, timed out, or been cancelled.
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
  ([#6](https://github.com/ProjectFlora/SlimBridge/issues/6)). Applications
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
| -32001 | Timeout | No response arrived within the caller's timeout | The caller, locally; never sent ([#9](https://github.com/ProjectFlora/SlimBridge/issues/9)) |
| -32002 | Cancelled | The caller cancelled the request, for example with an `AbortSignal` | The caller, locally; never sent ([#9](https://github.com/ProjectFlora/SlimBridge/issues/9)) |
| -32003 | Message too large | A message exceeded the size limit | The caller, locally, for a request; the callee, in a response, for a result |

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
  (Timeout, Cancelled, Message too large for an outgoing request) to its
  caller with the same error object, so the application handles local and
  remote failures the same way.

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

### 10.1 Sending

Senders MUST check the size before sending, because the receiver cannot
answer a message it does not parse.

| Oversized message | What the sender does |
|---|---|
| Request | Do not send it. Reject the call locally with -32003 (Message too large) |
| Success response | Do not send it. Send an error response with the same `id` and -32003 instead |
| Error response | Do not send it. Send an error response with the same `id`, code -32003, and no `data` instead |
| Event | Do not send it. Report it to the diagnostics hook, and, if the API that emits events can return an error, return -32003 there |

An error response sent in place of an oversized result:

```json
{ "id": "js-9", "error": { "code": -32003, "message": "Message too large: the result exceeds 1048576 bytes" } }
```

### 10.2 Receiving

- A receiver that gets a message above its limit MUST drop it without parsing
  it, and report it to the diagnostics hook. It does not answer, because it
  cannot read the `id` without parsing; a caller whose request is dropped
  this way sees a timeout (-32001).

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
The size limit ([Size limits](#10-size-limits)) applies before this table.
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
| A valid request for a method that is not registered | Answer with Method not found (-32601) |
| An object that matches no kind and has no `method` (for example an invalid response or event) | Drop it; report it to the diagnostics hook |
| A valid response whose `id` matches no outstanding request (unknown, already answered, timed out, or cancelled) | Drop it silently. It MAY be reported to the diagnostics hook |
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

## 13. JSON Schemas and examples

The schemas use JSON Schema draft 2020-12:

| Schema | Validates |
|---|---|
| [`schema/message.schema.json`](schema/message.schema.json) | Any message (exactly one of the three kinds). It also defines the shared `id` and name rules |
| [`schema/request.schema.json`](schema/request.schema.json) | A request |
| [`schema/response.schema.json`](schema/response.schema.json) | A success or error response |
| [`schema/event.schema.json`](schema/event.schema.json) | An event |
| [`schema/error.schema.json`](schema/error.schema.json) | The error object |

- The schemas check the structure of a single message. They cannot check the
  rules that need state or context: the size limit, duplicate member names,
  ID reuse, and whether a response matches an outstanding request.
- The schemas allow unknown top-level members, as [Message kinds](#3-message-kinds)
  requires of receivers. A sender adding them is still not conforming.
- [`examples/valid/`](examples/valid/) holds messages that MUST validate, and
  [`examples/invalid/`](examples/invalid/) holds messages that MUST NOT. Every
  JSON example in this document is one of the valid example files.
- To check them, run [`tools/validate_examples.py`](tools/validate_examples.py)
  (see [`spec/README.md`](README.md)).

## 14. Open questions

These are not decided by v1 and are left for later issues or versions:

1. **Handshake and versioning**: how each side learns that the other is ready,
   how the protocol version is exchanged, and what happens to calls made
   before that. Defined in [#6](https://github.com/ProjectFlora/SlimBridge/issues/6),
   which may add top-level members (allowed by the unknown-member rule).
2. **Timeout default and cancellation on the wire**: v1 reserves -32001 and
   -32002 as local errors, but does not define a default timeout or a message
   that tells the callee a request was cancelled. The defaults are decided in
   [#9](https://github.com/ProjectFlora/SlimBridge/issues/9); a cancel message,
   if needed, would be a later protocol version.
3. **Binary data**: v1 carries JSON only. Whether a later version adds a
   binary or chunked transfer, or keeps recommending references, is open.
4. **Exposing JS → native events**: the wire allows events in both
   directions. Whether the JS package exposes an API to emit them is decided
   with the TypeScript core ([#7](https://github.com/ProjectFlora/SlimBridge/issues/7)).
