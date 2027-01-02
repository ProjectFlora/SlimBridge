# conformance

Cross-platform conformance tests: the same protocol-level cases run against
every implementation (the [`js/`](../js/) package and each platform adapter),
so behavior matches across platforms. The cases check the rules of
[`spec/protocol.md`](../spec/protocol.md).

This document is the format every runner follows: how a case is written
([Cases](#cases)), how a case drives the native side
([Native test API](#native-test-api)), and how results are reported
([Results](#results)).

Status: the format and the v1 case set are defined, with the runner page
running them against a reference native side in Node in CI
([Running the suite](#running-the-suite)) and a [Coverage](#coverage) table
mapping each rule of the spec to its cases. The platform runners —
Apple (`apple-macos` and `apple-ios-simulator`) in a real WKWebView,
Android (`android`) in a real WebView on an emulator, Windows (`windows`)
in a real WebView2, and Linux (`linux`) in a real WebKitWebView — run the
page against their adapters ([Platform runners](#platform-runners)).

| Path | Contents |
| --- | --- |
| [`cases/`](cases/) | The cases, one JSON file each, at `cases/{area}/{name}.json` |
| [`schema/case.schema.json`](schema/case.schema.json) | JSON Schema (draft 2020-12) for a case file |
| [`schema/result.schema.json`](schema/result.schema.json) | JSON Schema for a run's report: one result per case |
| [`examples/`](examples/) | Example reports |
| [`runner/`](runner/) | The runner page: `index.html`, `runner.js`, and `cases.js` (generated from `cases/`) |
| [`reference/`](reference/) | The Node reference native side and its harness, which test the runner page in CI |
| [`tools/`](tools/) | Dev-only tools for checking the cases |

## How a run works

```mermaid
sequenceDiagram
    participant H as Platform harness (native test code)
    participant P as Runner page (JS side)
    H->>P: Load the page with the shim, native test API attached
    Note over P: Closes SlimBridge.bridge. For each case: a new bridge on a recording transport, run the steps, record one result
    P-->>H: Native test API calls (conformance.echo, …) over the bridge under test
    H->>P: Read globalThis.__slimbridgeConformance until done
    H->>P: Load the page again for each fresh case
    Note over H: Writes the report, fails on any failed case
```

- **The page runs the cases.** A case is a list of steps the JS side takes,
  with the results and wire messages it expects. The native side does not
  read the cases: every platform implements the same fixed
  [native test API](#native-test-api) instead, and the cases drive the native
  side through it. Only the page needs an interpreter for cases, and it is
  shared by every platform.
- **One harness per platform** (the Node reference side in #31, a Swift test
  target in #33, and so on) creates the WebView, attaches the adapter under
  test with the native test API registered, loads the runner page, and
  collects the report.
- **A new bridge per case.** The page uses only the shim, injected by the
  adapter (or, for a page loaded without the adapter, by the harness; see
  [Late attachment](#late-attachment)). At start,
  it closes the shim's own `SlimBridge.bridge`, so that no other bridge
  answers the native side's messages. A late answer to the shim's own hello
  cannot reach a case's wire log whatever its timing: the case transport
  leaves out of its log any response that answers no message the case itself
  sent ([The wire log](#the-wire-log)). When the platform channel is already
  there, the page also lets the channel go quiet (no message for 200 ms, at
  most 2 s) before the first case. For each case it creates a bridge with
  `SlimBridge.createBridge` on a [case transport](#the-case-transport): a
  wrapper around the platform transport that records every message on the
  wire in both directions, and that also works while the page has no platform
  transport yet. It closes the bridge when the case ends. Each case's bridge
  uses its own ID prefix (such as `c3-`), so no ID is reused within the page.
- **Shared and fresh pages.** Most cases run one after another in the same
  page, with the native side's [default configuration](#native-configurations).
  A case whose `setup.page` is `fresh` gets a page of its own, loaded by the
  harness with the native configuration the case asks for. This is needed for
  the handshake cases: the native side's handshake state lasts for the whole
  page (spec §13.4). A shared case must also leave no native work running
  when it ends, so that a late reply cannot reach the next case (see
  [Native work left at the end of a case](#native-work-left-at-the-end-of-a-case)).

## Cases

A case is a JSON object in its own file, at `cases/{area}/{name}.json`.
Areas group cases by spec topic: `request`, `response`, `event`, `ids`,
`names`, `size`, `malformed`, `timeout`, and `handshake`.

```json
{
  "id": "request/js-to-native-echo",
  "title": "A request from the page reaches the native side and gets one success response",
  "spec": ["§4", "§5", "§7"],
  "steps": [
    { "op": "call", "method": "conformance.echo", "params": { "text": "hello" }, "expect": { "result": { "text": "hello" } } },
    { "op": "expectWire", "direction": "toNative", "message": { "id": { "$capture": "req" }, "method": "conformance.echo", "params": { "text": "hello" } } },
    { "op": "expectWire", "direction": "toJs", "message": { "id": { "$ref": "req" }, "result": { "text": "hello" } } }
  ]
}
```

| Member | Required | Meaning |
|---|---|---|
| `id` | Yes | The file's path under `cases/` without `.json`, such as `request/js-to-native-echo`. Results refer to cases by it |
| `title` | Yes | What the case checks, as a sentence |
| `description` | No | More detail: how the steps check it |
| `spec` | Yes | The sections of `spec/protocol.md` it checks, such as `"§4"` or `"§13.4"`. The coverage table in #32 is built from these |
| `requires` | No | [Capabilities](#capabilities) the case needs. A runner without one of them reports the case `skipped` |
| `timeoutMs` | No | How long the whole case may take before the runner fails it. Default 15000 |
| `setup` | No | The page, the native configuration, and the wire options. See [Setup](#setup) |
| `steps` | Yes | What the page does and checks, run in order. See [Steps](#steps) |

A case may also have `"$schema": "../../schema/case.schema.json"` for editors.

### Setup

| Member | Default | Meaning |
|---|---|---|
| `page` | `"shared"` | `shared`: the case runs in the runner page. `fresh`: the harness loads the page again for this case |
| `native.versions` | `[1]` | The protocol versions the native side supports. Any other list needs the `nativeVersions` capability |
| `native.attach` | `"beforeLoad"` | `beforeLoad`: the native side is attached before the page loads. `afterLoad`: it is attached `native.attachDelayMs` (default 0) after the page has loaded. `never`: no native side is attached; the page has no transport (spec §13.4, "Native side missing") |
| `bridge.handshakeTimeoutMs` | the bridge's default (10000) | The `handshakeTimeout` of the case's bridge, so that cases about a missing native side finish quickly |
| `bridge.queueLimitBytes` | the package's default bound | The JS side's pre-handshake queue size bound (spec §13.6), in UTF-8 bytes, set through the shim's internal test factory `__createBridgeForTesting` so a case can fill a small queue. Not a public package option; `createBridge` always uses the default bound |
| `wire.includeHandshake` | `false` | Keep handshake messages in the wire log. See [The wire log](#the-wire-log) |
| `wire.includeChecks` | `false` | Keep the messages of the connection check in the wire log. See [The wire log](#the-wire-log) |
| `wire.strict` | `true` | Fail the case if a wire message is left unconsumed at its end |

Any `native` setting other than the defaults needs `"page": "fresh"`, so
that a shared page always has the default native configuration.

### Steps

Each step is an object with an `op`, and may have a `note` for readers,
which runners ignore. Steps run in order; a step that fails ends the case.

| `op` | Members | What the page does |
|---|---|---|
| `call` | `method`, `params`?, `timeoutMs`?, `as`?, `expect` | Calls a native method with `bridge.call(method, params, { timeout })`. Without `as`, waits for the call to settle and checks it against `expect`. With `as`, moves on at once; a later `await` checks it |
| `await` | `calls`, `inOrder`? | Waits for the calls started with these `as` labels to settle, and checks each against its `expect`, in the listed order. With `inOrder: true`, they must also have settled in the listed order (spec §4: responses may come in any order, so only cases about ordering set it) |
| `handle` | `method`, `reply`, `delayMs`? | Registers a JS method with `bridge.handle`. Every call to it is answered after `delayMs` with `reply`: `{ "result": … }`, `{ "error": { "code", "message", "data"? } }` (thrown as a `BridgeError`, so the case schema requires a signed 32-bit integer `code` and a string `message`, as in `spec/schema/error.schema.json`), or `{ "throw": true }` (throws an error that is not a `BridgeError`, which the bridge answers with -32603) |
| `on` | `event`, `as` | Listens for an event with `bridge.on`, and records every delivery under `as` |
| `emit` | `event`, `data`? | Sends an event with `bridge.emit`. Without `data`, the event carries no payload |
| `send` | `message` or `text`, `invalid`? | Sends one message straight to the transport, bypassing the bridge: `message` as the text `JSON.stringify` writes for it (so `1.0` is sent as `1`, and an unpaired surrogate in a string as a `\uXXXX` escape), or `text` exactly as given (for invalid JSON, duplicate member names, and other input a bridge never sends). `text` must be well-formed Unicode, with no unpaired surrogate, because its size is measured in UTF-8 (spec §2, §10) and transports differ in how they carry ill-formed strings. Set `invalid: true` when the message is deliberately not a valid message, including a message over the [size and nesting limits](#native-configurations) |
| `expectWire` | `direction`, `message` or `text`, `withinMs`? | The next unconsumed message in `direction` (`toNative` or `toJs`) must arrive within `withinMs` (default 2000) and match `message` (as JSON, see [Matching](#matching)) or `text` (the exact text) |
| `expectNoWire` | `direction`?, `forMs` | No new message arrives in `direction` (both directions when absent) for `forMs` milliseconds. For "the receiver does not answer" rules |
| `expectEvent` | `listener`, `deliveries`, `withinMs`? | Within `withinMs` (default 2000), the listener recorded exactly these deliveries, in order. `{}` is a delivery without a payload, and `{ "data": null }` one whose payload is `null` (spec §6) |
| `expectState` | `state`, `withinMs`? | `bridge.state` becomes `state` (`connecting`, `connected`, `unavailable`, or `incompatible`) within `withinMs` (default 2000) |
| `wait` | `ms` | Waits |

`expect` is `{ "result": pattern }` or `{ "error": { "code": pattern,
"message": pattern, "data"?: pattern } }`. A call that rejects with a
`BridgeError` is compared as an error object with the error's `code`,
`message`, and `data` (no `data` member when the error has none). A call that
rejects with anything else (a `TypeError` from the bridge, for example)
always fails the step: cases test the protocol, not argument checks of the
JS API.

`as` labels are lowerCamelCase names, unique within the case. A call started
with `as` must be awaited exactly once. Its `expect` is evaluated by the
`await`, not by the `call`: a `$ref` in it can use a value captured by any
step before the `await`, and a `$capture` in it is available only to the
steps after the `await` (and to the calls the same `await` lists later).

### The wire log

The runner records every message on the wire, in two queues, one per
direction: `toNative` (sent by the page, including `send` steps) and `toJs`
(received from the native side, including replies a transport delivers
directly). Each entry keeps the exact text and, when it is valid JSON, the
parsed value.

- `expectWire` takes the oldest unconsumed entry of its direction and
  compares it. Order is checked within one direction only, because nothing
  orders messages across the two directions.
- **Handshake messages** (`slimbridge.hello` requests, the responses to them,
  and `slimbridge.ready` events) are left out of the queues unless
  `setup.wire.includeHandshake` is true. A `toJs` response counts as a
  handshake response when its `id` matches a `toNative` `slimbridge.hello`
  request on the wire. Only that direction is matched: ID spaces are per
  caller ([protocol §7](../spec/protocol.md#7-ids)), so a `toNative` response
  whose `id` equals the page's hello `id` (for example, the page's reply to
  a native request) is an ordinary message and stays in the log. A case's
  new bridge sends a hello of its own, so most cases leave them out.
- **Connection check messages** ([protocol §13.4](../spec/protocol.md#connection-check))
  are left out of the queues unless `setup.wire.includeChecks` is true: a
  `toJs` `slimbridge.ping` request, the `toNative` response with its `id`, and
  the `toJs` `slimbridge.ready` of the retry that follows a response whose
  error code is -32004. No such signal is expected any more once the page
  sends a request or an event of the application, once a newer ping arrives,
  or after the third retry. Any other `slimbridge.ready` is a
  handshake message. When a check
  ends depends on timing, so most cases leave these messages out.
- **A response to no request of the case** is left out of the queues as well:
  a `toJs` response whose `id` matches no message the case sent on `toNative`
  answers a request of another bridge on the same channel — the shim's own
  hello, for example — so no case causes it, whatever its timing. It still
  counts in the runner's record of everything the wire carried, which the
  [outstanding](#native-work-left-at-the-end-of-a-case) and drain rules read.
- **Strict wire**: with `setup.wire.strict` (the default), the case fails if
  either queue still has unconsumed entries after its last step, so a
  message nobody expected (such as a second response) is caught. Cases list
  every message they cause.

### Matching

Patterns (`expect`, `expectWire.message`, and `expectEvent.deliveries`) are
compared with JSON equality:

- JSON types are kept apart: `false` is not `0`, and `1` is not `"1"`.
  Numbers compare by value, so `3` matches `3.0`
- Arrays match element by element, with the same length
- Objects match when they have exactly the members of the pattern, and each
  member matches. A member the pattern does not list fails the match, because
  senders must not add members (spec §3)

An object with exactly one member whose name starts with `$` is a
**matcher**:

| Matcher | Matches |
|---|---|
| `{ "$type": "string" }` | Any value of that JSON type: `string`, `integer`, `number`, `boolean`, `null`, `object`, `array`, or `any`. A list such as `["string", "null"]` allows several |
| `{ "$capture": "name" }` | Any value, and remembers it as `name`. A name is captured once per case |
| `{ "$ref": "name" }` | Exactly the value captured as `name` by an earlier step (or earlier in the same pattern) |
| `{ "$absent": true }` | As an object member's value only: the member must be missing. For readability only, since an unlisted member must be missing anyway |
| `{ "$literal": value }` | `value` itself, compared without looking for matchers in it (for data that has `$` member names) |

- IDs are never written out in cases: the bridge chooses them. Capture the
  `id` of a request with `$capture` and check its response with `$ref`, which
  checks that the callee copied the `id` unchanged (spec §7).
- Error messages differ between implementations and must not be parsed
  (spec §9.1), so a case checks `message` with `{ "$type": "string" }` unless
  the message comes from the case itself (as with `conformance.fail`).
- Matchers are only allowed in patterns. Values the page sends (`params`,
  `reply`, `emit` data, and `send` messages) are sent exactly as written.

## Native test API

Every platform harness registers the module `conformance` on the adapter
under test, allows the runner page's origin for it, and implements exactly
these methods. Cases call them with `call` steps to make the native side act.
Parameters are named, as in every SlimBridge method; a call with parameters
that do not follow this table is answered with -32602 (Invalid params).

| Method | Params | What the native side does | Result |
|---|---|---|---|
| `conformance.echo` | Any | Nothing | The `params` object as received; `{}` when the request had none. Every value comes back as the same JSON value: strings unchanged, numbers by value, `null` kept |
| `conformance.fail` | `code` (integer), `message` (string), `data`? (any) | Answers with an error response | Error `{ code, message, data }`, exactly as given; no `data` member when `data` was absent |
| `conformance.emit` | `event` (name), `data`? (any) | Sends the event to the page, with `data` as its payload, or with no payload when `data` was absent, **then** answers | `null` |
| `conformance.callJs` | `method` (name), `params`? (object), `timeoutMs`? (integer, default 5000) | Calls the JS method with the adapter's own call API (with `params` when given), and waits for it to settle | `{ "result": value }` when the call succeeded, or `{ "error": { "code", "message", "data"? } }` when it failed, including errors the native side produced locally (such as -32001 Timeout). The call's failure is the result, not an error response, so the case sees what the native side received |
| `conformance.slowReply` | `delayMs` (integer), `result`? (any) | Waits `delayMs` milliseconds without blocking other messages | `result`, or `null` when absent |
| `conformance.events` | None | Returns, and then clears, the events the native side has received from the page since the page loaded or since the last `conformance.events` call | `{ "events": [ { "event", "data"? } ] }`, in the order received; no `data` member for an event without a payload. Needs the `nativeEvents` capability |

- `conformance.emit` sends the event before the response, so the page always
  receives the event first (spec §6: one direction keeps its order).
- `conformance.slowReply` lets cases check that responses can arrive in a
  different order from their requests (spec §4), and drives timeouts.
- Other method names in `conformance` are not registered, so a case can use
  one to get -32601 (Method not found).
- The harness registers nothing else for the page. JS methods and events that
  the cases register on the page side use the module `page`.

### Native configurations

The harness attaches the native side as `setup.native` asks:

- `versions`: the protocol versions the adapter offers in the handshake.
  The default is the adapter's own list (`[1]` for v1 adapters). A harness
  that can configure a different list has the `nativeVersions` capability.
- `attach`: when the harness attaches the adapter to the WebView: before the
  page loads, after it has loaded (after `attachDelayMs`), or never. See
  [The case transport](#the-case-transport) for how the page sees each.

Every native configuration uses the spec §10 minimum limits: 1,048,576 bytes
per message, and arrays and objects nested 512 levels deep. Cases cannot
change them, and the harness must not raise them, even where the platform
lets an app do so, so that a message over either limit is dropped on every
platform.

### The case transport

Each case's bridge is created on its own case transport, which the runner
page builds around the platform transport, and keeps for the whole case. The
bridge is never restarted when the native side attaches, so a late attachment
reaches the same bridge, through `slimbridge.ready` (spec §13.4).

- **Finding the platform transport.** The case transport calls
  `SlimBridge.detectTransport()` when it is created. While that returns
  `undefined`, it calls it again every 10 ms until it returns a transport or
  the case ends. The shim's own bridge, closed at the start of the page, no
  longer holds the platform channel, so detection can succeed.
- **Before a platform transport is found**, `send` records the message in the
  `toNative` queue of the [wire log](#the-wire-log) and drops it, as a page
  with no channel does, and `onMessage` keeps the bridge's listener.
- **Once one is found**, the case transport subscribes the kept listener to
  it, and from then on forwards every `send` to it and records every message
  in both directions.
- **Progress for the harness.** `globalThis.__slimbridgeConformance.transport`
  is `"waiting"` until the current case's transport has subscribed to a
  platform transport, and `"found"` after that.

How each `setup.native.attach` plays out:

| `attach` | What the harness does | What the case observes |
|---|---|---|
| `beforeLoad` | Attaches the adapter before loading the page | The platform transport is found at once. The bridge's first hello is answered |
| `afterLoad` | Loads the page with the shim but without the adapter (see [Late attachment](#late-attachment)), waits `attachDelayMs`, then attaches in two steps: it attaches the adapter with its ready signal held back, which makes the platform channel available (on WebKit, registers the script message handler; on Android and WebView2 the channel exists from the start), waits until `transport` is `"found"`, and only then releases the ready signal, so that the adapter's `slimbridge.ready` reaches the case's bridge | The first hello is recorded and lost (no channel yet), or sent to a channel nobody answers. The adapter's `slimbridge.ready` makes the same bridge send a new hello, which is answered, and the bridge becomes `connected` |
| `never` | Loads the page with the shim but without the adapter, as for `afterLoad` (step 1 of [Late attachment](#late-attachment)), and keeps the adapter detached for the whole case | No message ever arrives from the native side. The bridge's hellos are recorded in `toNative` (whether a channel exists or not; cases must not depend on which), the bridge becomes `unavailable` after `setup.bridge.handshakeTimeoutMs`, and calls reject with -32004 |

The two steps for `afterLoad` are part of the harness contract: the native
side is only required to send `slimbridge.ready` once per page, so a ready
sent before the case transport has subscribed would be lost, and the case
would fail for a reason that is not a protocol bug.

#### Late attachment

Decided in [#30](https://github.com/ProjectFlora/SlimBridge/issues/30): every
platform's adapter must let its harness **hold back `slimbridge.ready`** after
attaching, and send it later on the harness's signal. The contract is the
same on every platform and does not depend on timing; no page-side buffering
of an early ready is used. For an `afterLoad` page, the harness:

1. **Gives the page the bridge API before attaching.** It loads the page with
   the adapter's own shim (the same file the adapter injects) but without the
   adapter, for example as a document-start script that the harness adds
   itself. The page therefore still uses only the shim, and `SlimBridge`
   exists before the adapter does. On WebKit, the shim finds no channel at
   that time, so `SlimBridge.bridge` is a bridge with no transport that holds
   no receiver; on other platforms the page closes it at start, as on every
   page. When the adapter attaches and injects the shim again, the second
   copy keeps the first (`SlimBridge` already exists) and starts no bridge.
   The harness loads a `never` page the same way, so that the runner has
   `SlimBridge.createBridge` there too, and then attaches nothing.
2. **Lets the case transport own the receiver.** Attaching with the ready
   signal held back makes the platform channel available. The case
   transport's next detection finds it and subscribes, which installs the
   transport's receiver (on WebKit, `window.__slimbridgeReceive`). No other
   bridge holds it: the shim's bridge has none or is closed.
3. **Releases ready after `"found"`.** The harness reads
   `globalThis.__slimbridgeConformance.transport` until it is `"found"`, and
   only then tells the adapter to send `slimbridge.ready`. The deadline is
   the `timeoutMs` of the case's `fresh` entry (see
   [How the harness reads results](#how-the-harness-reads-results)), counted
   from when the page finished loading (see
   [Page load](#page-load)). If it has not read
   `"found"` by then, the harness does not release ready and does not wait
   for the page's report: it records the case itself as `fail`, with
   `failure.step` `null` and a `message` saying that the case transport never
   found the platform transport.

On Apple, the public `Bridge.attach(to: WKWebView)` installs the channel,
injects the shim, and sends ready in one call, so it cannot be used for
`afterLoad`. The adapter has a test-only hook instead,
`@_spi(Conformance)` `attach(to:sendsReady:)` and `sendReady()`
([#33](https://github.com/ProjectFlora/SlimBridge/issues/33)): it attaches
without sending ready, and sends it later. `ConformanceTests.testReadyHold`
shows that a ready sent before the page's transport subscribes is lost, and
that the page connects when ready is held back until then. Runners for other
platforms provide the same hold for their adapters.

### Native work left at the end of a case

Closing a case's bridge removes its JS listener, but it does not stop native
work that is still running. The native side may answer a request after the
page's call has timed out (spec §9.3), for example a `conformance.slowReply`
call whose `timeoutMs` is shorter than its `delayMs`. On a shared page, that
late response would be recorded in the next case's wire log, and could fail
that case although both bridges behaved correctly. The ID prefix keeps it
from settling a call of the next case, but not out of its wire log.

- **Outstanding requests.** A request is outstanding when the case's wire log
  has it in `toNative` and has no response with the same `id` in `toJs`.
  Here a request is any `toNative` message that spec §11 requires the native
  side to answer: its text is valid JSON within the size and nesting limits
  (spec §10), no object in it has duplicate member names, its top-level value
  is an object, and it has `method` and a valid `id` (spec §7). The runner
  decides this from the message text, whether or not a `send` step marked it
  `invalid`: a malformed request with a valid `id`, such as one whose
  `params` is an array, still gets an error response (-32600 or -32602), so
  it stays outstanding until that response arrives. Messages that spec §10.2
  and §11 require the receiver to drop (invalid JSON, duplicate member names,
  a top-level value that is not an object, a missing or invalid `id`, or
  text over the limits) are never outstanding. This covers every call the
  case started, including `conformance.callJs`, whose native side answers
  only after its own call to the page has settled.
- **Hellos of the connection check.** A `slimbridge.ready` that follows a
  -32004 answer to a ping ([The wire log](#the-wire-log)) can make the case's
  bridge send another hello. The case did not cause the hellos sent from then
  on, so they do not fail it. The drain below still waits for their answers.
- **Rule for cases.** A shared case must end with no outstanding request. A
  case that lets native work outlive it on purpose, such as a JS-side
  timeout of `conformance.slowReply`, sets `"page": "fresh"`.
- **What the runner does.** When a shared case ends, pass or fail, the
  runner first records which requests are outstanding at that moment. A case
  that would have passed but left any request outstanding fails, with
  `failure.step` `null` and a `message` naming the outstanding request IDs.
  This verdict comes from that record alone, so it does not depend on
  whether or when the late responses arrive. The page then closes its bridge
  and keeps the case transport subscribed for up to 2000 ms, until no
  request is outstanding. Messages that arrive in that time close
  outstanding requests but are not checked, and no case sees them. The drain
  decides only whether the page can be reused: if requests are still
  outstanding after it, the page does not run the remaining shared cases. It
  lists them in `fresh`, after the fresh cases, so that the harness runs each
  of them in a page of its own (see
  [How the harness reads results](#how-the-harness-reads-results)), and the
  report keeps the order in which they ran.
- A fresh case needs no drain: its page is not used again.

The Node reference runner in [#31](https://github.com/ProjectFlora/SlimBridge/issues/31)
tests this with a shared case whose delayed reply arrives within the drain
window: that case fails for the outstanding request, and the next shared case
still passes on the same page. It also tests a shared case that sends a
malformed request with a valid `id` (an array `params`) and whose
`expectWire` times out before the native error response arrives: that case
fails, the late error is drained, and the next shared case does not see it.

### Capabilities

Some cases need a native feature that not every adapter has yet. They list
it in `requires`, and a runner that lacks it reports them `skipped` with a
`reason`, so a gap is visible in the report rather than hidden.

| Capability | Meaning |
|---|---|
| `nativeEvents` | The harness can receive events from the page (it implements `conformance.events`). The Apple adapter has no native event listener yet |
| `nativeVersions` | The harness can attach the native side with a version list other than its own |

## Results

The runner produces one result per case, and collects them into one report
per run, following [`schema/result.schema.json`](schema/result.schema.json)
([example](examples/report.json)):

| Member | Meaning |
|---|---|
| `format` | `1`, the version of this report format |
| `platform` | The runner, such as `node-reference`, `apple-macos`, or `apple-ios-simulator` |
| `implementation` | `name` and `version` of the native side under test, for the record |
| `protocolVersions` | The protocol versions the native side supports in its default configuration |
| `capabilities` | The [capabilities](#capabilities) the runner has |
| `startedAt` | When the run started, in UTC |
| `results` | One result per case, in the order the cases ran |

Each result has:

| Member | Meaning |
|---|---|
| `id` | The case's `id` |
| `status` | `pass`, `fail`, or `skipped` |
| `durationMs` | How long the case took |
| `failure` | When `fail`: `step` (the index of the failing step, from 0, or `null` for the case timeout, unconsumed wire messages, requests a shared case left outstanding, or an `afterLoad` transport that was never found), `message` (for people), and when there is one, `path` (a JSON Pointer to the mismatch, such as `/error/code`), `expected`, and `actual` |
| `reason` | When `skipped`: why, such as the missing capability |

### How the harness reads results

Results never travel over the bridge under test, so a broken bridge still
reports its own failures:

- The harness loads the runner page as `index.html?platform={platform}&capabilities={list}`
  (a comma-separated list, empty when it has none). The page runs every
  shared case, then sets `globalThis.__slimbridgeConformance` to
  `{ "done": true, "report": {…}, "fresh": [ { "id", "setup", "timeoutMs" } ] }`.
  Before that, `done` is `false`. In a `fresh` entry, `setup` is the case's
  `setup` and `timeoutMs` is the case's effective timeout: its `timeoutMs`, or
  15000 when it has none. The page cannot know the native side, so its
  report has no `implementation` and no `protocolVersions`: the harness adds
  both before it writes the report. The object also has the `transport` member
  described in [The case transport](#the-case-transport). A case that needs
  a capability the runner lacks is reported `skipped` in this report,
  whether it is shared or fresh, and is not listed in `fresh`. A shared case
  that the page did not run because an earlier case left native work
  outstanding is listed in `fresh` (see
  [Native work left at the end of a case](#native-work-left-at-the-end-of-a-case)).
- The harness reads that object with its platform's script evaluation API
  (`evaluateJavaScript` on WKWebView, `ExecuteScriptAsync` on WebView2,
  `evaluateJavascript` on Android, direct access in Node), polling until
  `done` is true or its overall timeout ends. The overall timeout is counted
  from when the page finished loading (see [Page load](#page-load)): for the
  shared page, 5000 ms plus each case's effective timeout and 2000 ms; for a
  `fresh` page, the entry's `timeoutMs` plus 5000 ms.
- For each entry of `fresh`, the harness attaches the native side as its
  `setup.native` says, loads `index.html?platform=…&capabilities=…&case={id}`,
  and reads the one result the same way, unless it already failed the case
  itself (an `afterLoad` case whose transport was not `"found"` in time; see
  [Late attachment](#late-attachment)). It appends the fresh results to the
  report.
- CI writes the report as `conformance-report-{platform}.json`, uploads it,
  and fails the job if any result is `fail`. Reports from different platforms
  compare by case `id`.

#### Page load

Loading a page is not part of any case: a WebView may take seconds to start
its processes on a loaded machine, which says nothing about the bridge. So
the harness bounds the load on its own:

- The page has **60000 ms** to finish loading, counted from when the harness
  started loading it. On WebKit and WebView2, the page has loaded when the
  navigation finishes; on Android, when `onPageFinished` is called; in Node,
  when the runner script has run.
- Every other deadline of the page (the [Late attachment](#late-attachment)
  deadline and the overall timeout above) is counted from when the page
  finished loading, so that a slow load never uses up a case's own time.
- If the page has not loaded in time, or its navigation fails, the harness
  does not read the page. It records the page's cases as `fail` itself, with
  `failure.step` `null` and a `message` saying that the runner page did not
  load: every case for the shared page, or the one case for a `fresh` page.

## Writing a case

- Check one rule, or one closely related group, per case, and name the
  sections in `spec`.
- List every wire message the case causes: with strict wire, extra messages
  fail the case.
- In a shared case, let every request get its response before the case
  ends. A case that leaves native work running, such as a call that times
  out before `conformance.slowReply` answers, uses `"page": "fresh"`.
- Use `{ "$capture": … }` and `{ "$ref": … }` for IDs, and
  `{ "$type": "string" }` for error messages the case did not choose.
- Use `send` for messages a conforming bridge never sends, and mark them
  `invalid` when they are not valid messages.
- For a receiver-drop case of spec §10.2, `send` text over a
  [limit](#native-configurations), mark it `invalid` even when its shape is a
  valid request, and assert the drop with `expectNoWire`: a message over the
  limits is dropped unread, so it is not a valid message. Such a request is
  never [outstanding](#native-work-left-at-the-end-of-a-case).
- Keep timings short and generous at once: `withinMs` and `forMs` of a few
  hundred milliseconds, so a slow CI machine does not make a case flaky.

## Coverage

Each MUST and MUST NOT of [`spec/protocol.md`](../spec/protocol.md) is
listed below, with the cases that check it, or why the page cannot check
it. The cases drive the native side only through the
[native test API](#native-test-api), which has no method that sends a raw
message to the page. Rules where the **JS side receives** a malformed or
unexpected message are therefore not testable from the page ("no raw send"
below); the JS package's own tests cover them.

Some checks run in every case, so they are not repeated per row:
`expectWire` patterns match objects with exactly their members (spec §3:
senders add no members), `$ref` on IDs checks that the callee copied the
`id` (§7), and strict wire fails a case on any extra message, such as a
second response (§4).

The five `size` cases over or near 1 MiB hold their padding in full
(about 1 MiB of `x` each), because sent values are written as they are
sent. Each case's `description` gives the padding length.

| § | Rule | Cases |
|---|---|---|
| 2 | A message MUST NOT contain duplicate member names | Not testable from the page: the wire log compares parsed values, so a sender's duplicate names do not show |
| 2 | Receivers MUST detect duplicate member names | Native side: `malformed/duplicate-members`. JS side: not testable (no raw send) |
| 3 | Members of one kind MUST NOT be present in another | Native side as receiver: `request/several-kinds`, `event/invalid-event-dropped`, `malformed/no-kind`. Senders: every case |
| 3 | Receivers MUST ignore unknown top-level members | Native side: `request/unknown-members-ignored`. JS side: not testable (no raw send) |
| 3 | Senders MUST NOT add members | Every case |
| 4 | `params` MUST be an object | `request/params-not-object` (-32602 for an array, `null`, a string, a number). Senders: every case with `params` |
| 4 | A callee MUST treat absent `params` like `{}` | `request/js-to-native-echo` |
| 4 | The callee MUST send exactly one response per valid request | Every case (strict wire), for example `request/js-to-native-echo`, `request/native-to-js-call` |
| 4 | Callers MUST NOT rely on the order of responses | JS side: `request/out-of-order-responses`. Native side: `request/native-caller-out-of-order` |
| 5 | A method that returns nothing MUST answer `"result": null` | Native side: `response/result-values`, `event/native-to-js`. JS side: not expressible as a `handle` reply, which always gives a value |
| 6 | Absent `data` and `"data": null` MUST be passed on as different | JS side: `event/native-to-js`. Native side: `event/js-to-native-null-payload` (needs `nativeEvents`) |
| 6 | A receiver with no listener MUST drop an event silently | `event/no-listener-dropped` (both directions) |
| 7 | A caller MUST NOT reuse an ID within the page | Reuse of a timed-out ID while its late response is due: JS side `timeout/js-id-not-reused-after-timeout`, native side `timeout/native-id-not-reused-after-timeout` (the late response would settle the new call with the wrong result). Other reuse is not testable: matchers can show that two IDs are equal, not that they differ |
| 7 | A callee MUST copy the `id` unchanged | `ids/id-copied-unchanged`, and `$ref` in every case (both directions in `request/native-to-js-call`) |
| 8 | Applications MUST NOT register `slimbridge.*` names | Not testable: a rule for the application API, not the wire. Cases test the protocol, not argument checks |
| 9.1 | Programs MUST NOT parse `message` | Not testable: a rule for applications. Cases follow it and check `message` only with `$type` |
| 9.1 | `message` and `data` MUST NOT contain secrets | Not testable |
| 9.2 | Applications MUST NOT produce unlisted reserved codes | Not testable: a rule for applications (`response/reserved-code-passthrough` produces one on purpose) |
| 9.2 | A receiver MUST pass an unlisted reserved code on unchanged | `response/reserved-code-passthrough` (both directions) |
| 9.2 | The native side MUST check the origin before it looks up the method | Not testable from the page: the harness always allows the page's origin. Each adapter's own tests cover it |
| 10 | Every implementation MUST accept messages up to 1 MiB, and MUST NOT use a lower limit | `size/native-accepts-limit` (exactly 1,048,576 bytes), `size/round-trip-near-limit` (both sides) |
| 10 | Every implementation MUST accept 512 levels of nesting, and MUST NOT use a lower limit | `size/nesting-at-limit` (both sides) |
| 10 | A message nested too deeply MUST NOT be reported as -32700 | The drop is checked by `size/nesting-over-limit`. What goes to the diagnostics hook is local and not observable from the page |
| 10.1 | Senders MUST check the size and the depth before sending | JS side: `size/request-too-large` (request), `size/result-too-large-from-js` (response). Native side: `size/native-response-too-deep` (response, over the depth limit: the extra object `conformance.callJs` adds around the page's result). The native request, event, and size sides stay not testable: the native test API cannot make an oversized or too-deep request or event from one within the limit (the page's own sender check refuses a deep request first, and the native methods mirror their params, so their responses are no deeper or larger than their requests) |
| 10.2 | A receiver MUST drop a message over its limit without parsing it | Native side: `size/native-drops-oversized` (1,048,577 bytes). JS side: not testable (no raw send) |
| 11 | Receivers MUST NOT throw, crash, or stop processing because of a bad message | Native side: every drop case ends with a call that must still work: `malformed/*`, `ids/invalid-id-dropped`, `event/invalid-event-dropped`, `response/unmatched-response-dropped`, `names/reserved-module`, `size/native-drops-oversized`, `size/nesting-over-limit`. JS side: not testable (no raw send) |
| 13.2 | Every package MUST document the protocol versions it supports | Not testable: documentation |
| 13.3 | `version` MUST be one the JS side offered and the native side supports | `handshake/native-late`, `handshake/version-fixed` |
| 13.3 | Receivers MUST ignore unknown members in handshake messages, and `data` on `slimbridge.ready` | Native side: `handshake/version-fixed` (an unknown `params` member). JS side: not testable (no raw send) |
| 13.3 | Implementations MUST NOT pass `slimbridge.*` messages to application handlers | `names/reserved-module` (the native side handles them itself: -32601, or dropped). Whether an application handler was called is not observable from the page |
| 13.4 | The native side MUST answer every hello | `handshake/native-late`, `handshake/version-fixed`, `handshake/version-mismatch` |
| 13.4 | The native side MUST NOT change the fixed version | `handshake/version-fixed` (needs `nativeVersions`) |

The rows of the table in spec §11, and the rules of §9.3 and §13.5–§13.7
that are not written as MUST:

| § | Rule | Cases |
|---|---|---|
| 9.3 | A call that times out fails locally with -32001; its late response is dropped | JS side: `timeout/js-call-timeout`. Native side: `timeout/native-call-timeout`. Cancellation: not testable, because steps cannot abort a call |
| 11 | Not valid JSON: dropped | `malformed/invalid-json` |
| 11 | Duplicate member names: dropped, even with an `id` | `malformed/duplicate-members` |
| 11 | Top-level value not an object: dropped | `malformed/not-an-object` |
| 11 | Invalid `method` name, or members of several kinds: -32600 | `names/invalid-method-name`, `request/several-kinds` |
| 11 | `params` not an object: -32602 | `request/params-not-object` |
| 11 | `method` with a missing or invalid `id`: dropped | `malformed/request-without-valid-id`, `ids/invalid-id-dropped` |
| 11 | A request before the handshake completes: -32004 | `handshake/version-mismatch` (the native side's handshake never completes) |
| 11 | A method that is not registered: -32601 | `response/error-response`, `names/longest-name`, `names/reserved-module`, `response/js-callee-errors` (JS side) |
| 11 | No kind and no `method`: dropped | `malformed/no-kind`, `event/invalid-event-dropped` |
| 11 | A response that matches no outstanding request: dropped silently | `response/unmatched-response-dropped`, `timeout/js-call-timeout`, `timeout/native-call-timeout` |
| 11 | An event before the handshake completes: dropped | `handshake/version-mismatch`, `handshake/event-before-handshake` (a raw hello then completes the handshake, and the event log holds only a later event) |
| 11 | An event with no listener: dropped silently | `event/no-listener-dropped`, `names/reserved-module` |
| 13.4 | The native side sends `slimbridge.ping` after every hello result, and a `connected` JS side answers it with -32601 | `handshake/connection-check`. That the native side holds its queue until the page is confirmed, its retries after -32004, and the `failed` state: not testable, because every request that could make the native side send a message also confirms the page. Each adapter's unit tests cover them |
| 13.4 | Native side first, or attached late | `handshake/native-first`, `handshake/native-late`, `handshake/unavailable-then-attached` |
| 13.5 | JS side states: `connected`, `unavailable`, `incompatible` | `handshake/native-late`, `handshake/native-missing`, `handshake/unavailable-then-attached`, `handshake/version-mismatch`. A hello result with a version the page did not offer, or a -32005 without `error.data.versions`: not testable (no raw send) |
| 13.6 | Queued calls and events are sent after the handshake, in one first-in, first-out order; a queued call that times out is never sent | `handshake/native-late` (a call, an event, and a second call), `handshake/timeout-while-queued`. The native side's queue: not testable, because the native test API cannot make the native side call the page before its handshake completes, and every request to it confirms the page |
| 13.6 | The queue is bounded by total size; a call that does not fit rejects with -32004, an event that does not fit is dropped | JS side: `handshake/queue-bound` (a small bound through the runner's use of the shim's internal test factory: two events fill the queue to the bound, a third is dropped, a call rejects with -32004, and the queued events are sent at the flush). The bound's exact value, the `maxMessageSize` interaction, and the total going down on flush, timeout, cancellation, and page gone: not testable from the page, each implementation's own unit tests cover them. The native side's bound: not testable, for the same reason as the row above |
| 13.7 | Receiving before the handshake completes | Native side: `handshake/version-mismatch` (-32004 for requests, `slimbridge.other` included, and dropped events), `handshake/event-before-handshake` (the dropped event is not recorded). JS side: not testable (no raw send) |
## Running the suite

The runner page is [`runner/index.html`](runner/index.html). It loads
[`runner/cases.js`](runner/cases.js), every case file as one script, and
[`runner/runner.js`](runner/runner.js), plain ES2020 with no modules and no
build step, so that every WebView can load it from disk or from a local
server. `cases.js` is generated: after adding or changing a case, run

```sh
cd js
npm run build:cases     # writes conformance/runner/cases.js
npm run check:cases     # fails if it is stale (also checked by the tests)
```

[`reference/`](reference/) holds the Node reference native side
(`native.ts`: the native half of the protocol for one page, with the
[native test API](#native-test-api)), and a harness (`harness.ts`) that loads
the page into `node:vm` contexts with the shim and a WKWebView-style channel
(`webkit.messageHandlers.slimbridge` one way, `__slimbridgeReceive` the
other), as a platform harness does with a real WebView. Its platform is
`node-reference`, and it has both [capabilities](#capabilities). Run it with
Node 24 from `js/`, after `npm ci`:

```sh
npm run conformance        # writes conformance-report-node-reference.json, exits 1 on a failure
npm run test:conformance   # the tests of the suite itself
```

The tests check that every case passes against the reference, that a
deliberately broken reference (`faults` in `native.ts`) fails exactly the
cases that observe the fault (each case then runs on a page of its own, so
that a stray message the fault leaves behind cannot fail a later case), and the runner rules above, including both tests described
in [Native work left at the end of a case](#native-work-left-at-the-end-of-a-case).
They run in the js CI job (`npm test`) and in the conformance job.

## Platform runners

| Platform | Harness | Capabilities |
|---|---|---|
| `node-reference` | [`reference/harness.ts`](reference/harness.ts) (above) | `nativeEvents`, `nativeVersions` |
| `apple-macos`, `apple-ios-simulator` | [`ConformanceTests`](../apple/Tests/SlimBridgeTests/ConformanceTests.swift) (see [apple/README.md](../apple/README.md#conformance-suite)) | none |
| `android` | [`ConformanceTests`](../android/slimbridge/src/androidTest/kotlin/net/projectflora/slimbridge/ConformanceTests.kt) (see [android/README.md](../android/README.md#conformance)) | none |
| `windows` | [`ConformanceTests`](../windows/dotnet/tests/SlimBridge.Conformance.Tests/ConformanceTests.cs) (see [windows/README.md](../windows/README.md#conformance)) | none |
| `windows-winui` | [`SlimBridge.WinUI.Conformance`](../windows/dotnet/tests/SlimBridge.WinUI.Conformance/Program.cs) (see [windows/README.md](../windows/README.md#conformance)) | none |
| `linux` | [`test-conformance.c`](../linux/tests/test-conformance.c) (see [linux/README.md](../linux/README.md#conformance-suite)) | none |

The Apple harness serves this directory's `runner/` to a WKWebView through a
`slimbridge-test://conformance` scheme handler, so the page has a tuple
origin to allow and keeps its query string. The `ci-apple-conformance` workflow
runs it on macOS and on an iOS simulator, validates each report with
[`tools/validate_report.py`](tools/validate_report.py), uploads it as
`conformance-report-{platform}.json`, and fails on any failed case.

The Android harness serves this directory's `runner/` from the instrumented
test APK's assets through `WebViewAssetLoader`, at
`https://appassets.androidplatform.net`, so the page has an https origin to
allow. On Android the platform channel only exists for a page loaded after the
web message listener is registered, so an `afterLoad` case registers the
listener (with the native side's ready signal held back) before the load and
releases it once the case transport has found the channel — the Android
analogue of the Apple adapter's `sendReady()` hold. The `ci-conformance`
workflow runs it on an API 35 emulator, pulls the report the test writes to
the device, validates it, uploads it as
`conformance-report-android.json`, and fails on any failed case.

The Windows harness serves this directory's `runner/` to a WebView2 through a
virtual host mapping, at `https://app.example`, so the page has an https
origin to allow. On WebView2 the platform channel exists from the start, so
an `afterLoad` case loads the page with the adapter's shim but without the
adapter, attaches the adapter with its `slimbridge.ready` held back once the
page has loaded (`Bridge.AttachForConformanceAsync` and
`SendReadyForConformance`, test-only hooks), waits for the case transport to
find the channel, and then releases the ready signal — the WebView2 analogue
of the Apple adapter's `sendReady()` hold. The `ci-conformance` workflow runs
it on `windows-latest`, reads the report the test writes to
`SLIMBRIDGE_CONFORMANCE_REPORT`, validates it, uploads it as
`conformance-report-windows.json`, and fails on any failed case. The same
harness runs in a WinUI 3 app too, whose report is
`conformance-report-windows-winui.json`.

The Linux harness serves this directory's `runner/` to a WebKitWebView
through a `slimbridge-test://conformance` scheme handler over the
repository's own `runner/` directory, so the page has a tuple origin to
allow and keeps its query string. On WebKitGTK the platform channel and the
page's scripts only exist for a page that loads after the native side
attached, so an `afterLoad` case attaches the adapter before the load with
its `slimbridge.ready` held back (the bridge's test-only
`sb_bridge_hold_ready_for_conformance()` and
`sb_bridge_send_ready_for_conformance()`), waits for the case
transport to find the channel, and then releases the ready signal — the
WebKitGTK analogue of the Android adapter's hold. A `never` case injects the
adapter's own shim and attaches nothing. The `ci-conformance` workflow runs
it in a Debian 13 container under Xvfb
([`linux/ci/run-conformance.sh`](../linux/ci/run-conformance.sh)),
validates the report, uploads it as `conformance-report-linux.json`, and
fails on any failed case.

The `ci-conformance` workflow also runs the report validator's tests
(`test_validate_report.py`) on Ubuntu on every run: they check the
representative Apple report ([`examples/report.json`](examples/report.json))
and the shape the Apple harness writes — for each of the platform values it
emits, `apple-macos` and `apple-ios-simulator` — against the current schema,
so the report contract stays checked even when the macOS and iOS jobs do not
run (they live in `ci-apple-conformance.yml`, whose paths cover only what the
suite reads; #160).

## Checking the cases

[`tools/validate_cases.py`](tools/validate_cases.py) checks every case
against the case schema, that its `id` matches its path, that labels,
captures, and matchers are used correctly (an awaited call's `expect` where
its `await` evaluates it), that every wire message in a case is a valid
message under [`spec/schema/`](../spec/schema/) (a `$capture` may hold any
value its position allows, and a `$ref` the same value, so every message that
uses a capture must accept one value), that every `send` message
or text is one as written unless the step is marked `invalid` (and is not
one when it is; text over the size or nesting limits of the
[native configuration](#native-configurations) is not a valid message,
whatever its shape, and a `message` is measured as the text
`JSON.stringify` writes for it), that no `send` text contains an unpaired
surrogate, that `setup` and `requires` agree, and that the example reports
follow the result schema. It needs Python 3.9 or later and the packages in
[`tools/requirements.txt`](tools/requirements.txt) (dev-only):

```sh
python -m venv .venv
.venv/bin/python -m pip install -r conformance/tools/requirements.txt   # Windows: .venv\Scripts\python.exe
.venv/bin/python conformance/tools/validate_cases.py
```

It exits with status 1 and lists the failures if any check fails. It reads
JSON strictly: duplicate member names and `NaN`, `Infinity`, and `-Infinity`
are errors, in case files and in `send` text alike. Its own tests run with
`.venv/bin/python -m unittest discover -s conformance/tools`.
