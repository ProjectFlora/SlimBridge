# Threat model

What SlimBridge protects, from whom, how, and what it leaves to the app. It
covers the protocol ([`spec/protocol.md`](../spec/protocol.md)) and all five
implementations, and ends with the record of the security review done before
1.0 ([#57](https://github.com/ProjectFlora/SlimBridge/issues/57)).

To report a vulnerability, see [SECURITY.md](../SECURITY.md).

## What is protected

| Asset | Threat |
|---|---|
| The native functionality behind the app's handlers | Web content the app did not allow calls it |
| The data in the app's events and calls | Web content the app did not allow receives it |
| The app process | A message crashes it, corrupts its memory, or blocks it |
| The page | Data from the native side runs as script in it |

## Who is trusted

| Party | Trust |
|---|---|
| The app and its handlers | Trusted. The app chooses the allowlists |
| The WebView and the OS | Trusted to report a document's origin or URL, and whether a message is from the main frame, correctly |
| A page of an allowed origin | Trusted with exactly the modules that allow its origin. Its messages are still validated |
| Any other page | Not trusted: it may send anything, at any time |
| Subframes, whatever their origin | Their own messages are not trusted. A frame of the page's own origin can still act as the page (see [Third-party frames](#third-party-frames)) |

The boundary is the native side's receive path. The JS side runs in the page
and can be replaced by it, so nothing the JS side checks protects the native
side.

## Threats and controls

### Untrusted page content

A page of an origin that is not allowed calls a method.

- Every module has its own allowlist of exact origins. A module without one
  is not callable from any origin
- The native side takes the origin from the platform, never from the message
- The origin check comes before the method lookup, so a refused page cannot
  learn which methods exist
- An opaque origin (`data:`, `file:`, a sandboxed document) matches no exact
  entry
- The handshake is open to any origin (on Android, any that matches the
  `attach` rules). It gives a page the protocol version and no access to a
  module

A page sends malformed messages.

- The native side checks the size (1 MiB by default) before parsing, and the
  nesting depth (512 levels) while parsing (spec section 10)
- Each implementation has a strict parser that refuses duplicate member names,
  so two readers cannot understand one message differently (spec section 2)
- The parsers and the receive path are fuzzed (see [Fuzzing](#fuzzing))

### Third-party frames

An iframe, such as an ad, uses the bridge of the page that embeds it. The
controls below filter the messages a frame sends itself:

| Platform | Control |
|---|---|
| Apple | The shim runs in the main frame only, and a request from a subframe is refused with -32000 |
| Android | The platform injects the channel into every frame that matches the `attach` rules. A request from a subframe is refused with -32000 |
| Windows | The bridge listens only to the top-level document's messages. An iframe gets no answer |
| Linux | A subframe cannot reach the message handler |

The filter also applies to subframes of the main frame's own origin, but it
does not isolate them. The browser lets a script in a same-origin frame reach
into the parent page, so it can use the parent's bridge and any other API the
parent has, and its calls look like the parent's own. Only the origin boundary
isolates a frame: load untrusted content from a separate origin, or in an
iframe with a `sandbox` attribute that does not contain `allow-same-origin`.

### Navigation and redirects

The web view moves to another origin, by a link, a script, or a redirect.

- Requests are judged by the origin of the document that sent them, not by the
  URL the app asked for. After a redirect, that is the origin the redirect
  ended at
- The app's events and calls are delivered only to origins the app allowed,
  and to none by default (spec section 12.1). On Android, the rules given to
  `attach` decide this
- A new document starts a new handshake. Calls that wait for the old one are
  rejected, and its queued events are dropped
- The app's events and calls go out only once the page has shown that it is
  connected (spec section 13.4). This is not an authorization: any page can
  show it, and the delivery allowlist still decides what is delivered

Known limits:

- **Apple and Windows**: the platform cannot bind a delivery to one document.
  A message the app sends between a navigation committing and the bridge
  learning of it is checked against the old page and can reach the new one. A
  page that has not completed its handshake does not run its handlers for it,
  but a page restored from the back/forward cache can (spec section 12.1).
  Android and Linux bind each delivery to a document
- **Windows**: WebView2 reports a document's URL, not its security origin. The
  adapter reads the response headers, and the origin the DevTools Protocol
  reports, to find sandboxed documents, and treats a document it could not
  classify as opaque

### Message flooding

A page sends many or large messages to slow the app down or use its memory.

- The size and depth limits bound the work for one message. On Linux, the
  parser sorts object-member names when checking for duplicates
- Each native adapter checks a message's size on the app's UI thread, parses
  the message on one background thread, and handles it back on the UI thread,
  in the order the messages arrived. One exception: on Windows, a UI thread
  without a `SynchronizationContext` parses them itself. WinForms, WPF, and
  WinUI 3 install one. A page of any origin can make the adapter
  parse, because the origin check needs the parsed message
  ([#330](https://github.com/ProjectFlora/SlimBridge/issues/330))
- The messages that wait to be handled are bounded: 16 MiB in total (or the
  message size limit, if that is larger) and 65,536 messages for each page. On
  Apple and Android, the frames other than the main frame have a bound of
  their own, which they share. A message that does not fit is dropped without
  an answer and reported as `parseQueueFull` (spec section 10.2). This also
  applies to an allowed page that posts faster than the app handles
- The messages the app queues for a page until it is known to be connected are
  bounded too ([#315](https://github.com/ProjectFlora/SlimBridge/issues/315)).
  A page that never answers the connection check keeps them waiting until it
  goes away, and one that answers that it is not connected is asked again at
  most 3 times
- What is left on the UI thread is small for each message, but not nothing:
  the WebView delivers the message there, and the adapter measures it, checks
  it, and answers it. A page that never stops posting still costs the app CPU
  time and some UI time

The table shows floods of 100 messages of about 1 MiB from an origin that no
module allows: how long the UI thread was busy in total, before (parsed on the
UI thread) and after (parsed in the background). The numbers leave out the
WebView's own work.

| Adapter | One long string | List of small objects | One object with many members |
|---|---|---|---|
| Apple (test build on a CI runner) | 629 → 32 ms | 4756 → 32 ms | 1716 → 30 ms |
| Android (JVM unit test, not a device) | 1194 → 333 ms | 816 → 307 ms | 575 → 177 ms |
| Windows (release build) | 242 → 39 ms | 3434 → 84 ms | 827 → 87 ms |
| Linux (release build on a CI runner) | 103 → 3 ms | 744 → 3 ms | 259 → 3 ms |

### Script injection from the native side

Data in an event, a call, or a response runs as script in the page.

- No implementation builds JavaScript source from data. Messages go to the
  page as arguments of a fixed function (Apple, Linux) or as a posted string
  (Android, Windows), and the shim parses them as JSON
- The scripts the adapters inject are constants

## What the app must do

- **Allow only origins you control, over `https` or a custom scheme.** Script
  injected into an allowed page (XSS) has that page's full access: use a
  Content Security Policy
- **Do not open a module to any origin** unless it is safe for every page on
  the web. The same goes for `"*"` in Android's `attach` rules
- **Validate `params` in each handler.** The bridge checks that `params` is an
  object, not what is in it
- **Put no secrets in error messages.** An error a handler returns on purpose
  reaches the page
- **Treat diagnostics as untrusted text.** They can quote what a page sent,
  such as a member name, and can be long. Escape and shorten them before you
  show or store them
- **Isolate untrusted frames.** Give framed content you do not trust a
  separate origin, or a `sandbox` without `allow-same-origin`. The bridge's
  frame filter does not stop a same-origin frame (see
  [Third-party frames](#third-party-frames))
- **Restrict navigation** if the web view should only show your pages. The
  bridge refuses other origins, but does not stop them from loading
- **Do not show pages you do not control in a web view with the bridge
  attached**: every message within the size limit is parsed before the origin
  check, whatever the page's origin, so a page can use the app's CPU time and
  some of its UI thread's (see [Message flooding](#message-flooding)). If you
  must show one, keep the bridge away from it, or close it
- **Keep the WebView updated.** SlimBridge relies on it for the origin

## Out of scope

- Vulnerabilities in the WebView or the OS
- An attacker who already runs code in the app's process, or controls the
  device
- The network: use `https`

## Fuzzing

The unit tests of the JS, Apple, Android, and Windows packages mutate the
spec's example messages with a seeded generator, so a run is repeatable:

| Package | Test |
|---|---|
| JS | `js/test/fuzz.test.ts` |
| Apple | `apple/Tests/SlimBridgeTests/MessageFuzzTests.swift` |
| Android | `android/slimbridge/src/test/kotlin/net/projectflora/slimbridge/MessageFuzzTest.kt` |
| Windows | `windows/dotnet/tests/SlimBridge.Core.Tests/MessageFuzzTests.cs` |

On every one of these platforms, they check that a text the parser accepts
loses no member, that any other text is refused with one of the parser's own
errors, that the receive path answers only requests, and, on the native side,
that a refused origin never reaches a handler.

Whether the parser was right to accept or refuse a text is checked only where
the platform has a parser to compare with:

- **JS**: compared with `JSON.parse`, plus the check for duplicate members
- **Windows**: compared with `System.Text.Json`, except for texts that are
  nested too deeply or contain a raw lone surrogate. For a member name with an
  escaped lone surrogate, only the JSON syntax is compared
- **Apple and Android**: not compared. A parser that wrongly refuses a valid
  text, or accepts an invalid one without losing a member, would pass the fuzz
  tests. Only the fixed cases of the parser's unit tests (`JSONParserTests.swift`
  and `JsonTest.kt`) and the conformance cases check this decision

Two environment variables change a run:

- `SLIMBRIDGE_FUZZ_ITERATIONS`: the number of mutated messages
- `SLIMBRIDGE_FUZZ_SEED`: the seed

The Linux adapter is written in C, so it is fuzzed with libFuzzer and
sanitizers instead: see [`linux/ci/fuzz.sh`](../linux/ci/fuzz.sh).

## Review record

### 2026-12-29, version 0.7.0 (#57)

**Method**: reading the protocol, the JS package, and the four native adapters
(parsers, receive path, origin handling, delivery, injected scripts) against
the spec, plus the fuzz tests above. It was done by a coding agent in this
repository's issue workflow, not by an independent auditor.

**Result**: no way around an origin check was found, no JavaScript source is
built from data, and no input was found that crashes a parser.

| Finding | State |
|---|---|
| Apple reported a duplicate member name for a text that is also not valid JSON, against the order in spec section 11 | Fixed with #57 |
| The JS, Apple, Android, and Windows message handling was not fuzzed | Fixed with #57 |
| No adapter had a test for a cross-origin redirect | Fixed with #57 on Windows; [#319](https://github.com/ProjectFlora/SlimBridge/issues/319) for the others |
| The queue of messages waiting for the handshake is not bounded | [#315](https://github.com/ProjectFlora/SlimBridge/issues/315) |
| Nothing limits how many messages a page can make the native side parse | Fixed with [#330](https://github.com/ProjectFlora/SlimBridge/issues/330): parsed off the UI thread, with a bound on the messages that wait ([Message flooding](#message-flooding)) |
| Linux holds messages during the document check without a size limit | [#317](https://github.com/ProjectFlora/SlimBridge/issues/317) |
| Apple accepts a message whose web view is gone | [#318](https://github.com/ProjectFlora/SlimBridge/issues/318) |
