# Changelog

The changes in each release that matter to an app, for every package. All
packages are released together with one version number
([Versioning and releases](CONTRIBUTING.md#versioning-and-releases)). A
package with no section under a version has no changes in it.

This file starts at 1.0.0. For earlier versions, see the
[releases](https://github.com/ProjectFlora/SlimBridge/releases).

## Unreleased

No breaking changes. The protocol version is still 1, and the JS side does not
change: a page on 1.0.0 or later connects as before.

### Native adapters: Swift, Android, .NET, and Linux

- **Changed:** the app's calls and events go out only once the page has shown
  that it is connected. After every handshake, the app's side sends the page a
  `slimbridge.ping` request and waits for the answer, which costs one round
  trip before the first call or event. The page's own requests do not wait.
  Before, when only the result of the handshake was lost, the page refused the
  app's calls and dropped its events; now the two sides connect again and the
  calls and events arrive
  ([#347](https://github.com/ProjectFlora/SlimBridge/issues/347))
- **Changed:** a call to a page that does not turn out to be connected fails
  with -32004, and an event to it is dropped and reported with the existing
  "event dropped" diagnostic
- **Changed:** a page with its own JS side, instead of the `slimbridge`
  package, must answer `slimbridge.ping` as the protocol already asks for any
  unknown request: with -32601 once it is connected, and with -32004 before.
  Until such a page answers, or sends a request or an event of its own, the
  app's calls and events to it wait

## 1.1.0

No breaking changes. The protocol version is still 1, so a page and an app on
1.0.0 and 1.1.0 connect.

### Native adapters: Swift, Android, .NET, and Linux

- **Changed:** messages from the page are parsed on a background thread, so a
  page that sends many large messages no longer blocks the app's UI thread for
  the time it takes to parse them. Messages are still handled in order, and
  handlers and callbacks run where they did. On Windows this needs the UI
  thread's `SynchronizationContext`, which WinForms, WPF, and WinUI 3 install
  ([#330](https://github.com/ProjectFlora/SlimBridge/issues/330))
- **Changed:** the messages that wait to be handled are limited, for each page,
  to 16 MiB in total (or to the message size limit if that is larger) and to
  65,536 messages. A message that does not fit is dropped and reported, and
  its caller sees a timeout (-32001). This applies to the pages you allow too:
  a page that sends more than that in one burst must wait for answers in
  between
- **Added:** a diagnostic kind for a message dropped this way: `parseQueueFull`
  (Swift), `PARSE_QUEUE_FULL` (Android), `ParseQueueFull` (.NET), and
  `SLIM_BRIDGE_DIAGNOSTIC_PARSE_QUEUE_FULL` (Linux)

### Windows: `SlimBridge.WinUI`

- **Added:** a new package for WinUI 3 apps, with the same API as
  `SlimBridge.WebView2`
  ([#182](https://github.com/ProjectFlora/SlimBridge/issues/182))

### Windows: `SlimBridge.WebView2`

- **Fixed:** `Bridge.IsSupported` is `false` when no WebView2 Runtime is
  installed. It threw `WebView2RuntimeNotFoundException`
- **Fixed:** `Bridge.AttachAsync` throws `WebView2NotSupportedException` and
  attaches nothing when the Runtime lacks an interface, also when the WebView2
  SDK reports that with another exception than `COMException`

## 1.0.0

The first stable release. From here on, a breaking change needs a major
version: see [Compatibility from 1.0](CONTRIBUTING.md#compatibility-from-10).
"Breaking" below means compared with 0.7.0.

### All packages

- Version 1 of the [protocol](spec/protocol.md) and format 1 of the
  [method definitions](spec/method-definitions.md) are final. The messages are
  the same as in 0.7.0, so a page and an app on different releases still
  connect
- **Changed:** the messages that wait for the handshake are limited to 16 MiB
  in total, or to the message size limit if that is larger. A call that does
  not fit fails with -32004, and an event that does not fit is dropped and
  reported ([#315](https://github.com/ProjectFlora/SlimBridge/issues/315))
- **Added:** [user guides](docs/guides/README.md), an
  [API reference](https://projectflora.github.io/SlimBridge/) for every
  package, and a [threat model](docs/threat-model.md)

### npm: `slimbridge`

Breaking:

| 0.7.0 | 1.0.0 |
| --- | --- |
| `bridge.version`, also on the `SlimBridge` page global | `bridge.protocolVersion` |
| Diagnostic kind `requestWithoutId` | `missingId` |
| Diagnostic kind `sendError` | `deliveryError` |
| An emitted event over the size or depth limit is reported as `messageTooLarge` or `tooDeep` | It is reported as `eventTooLarge` |
| Exports `ErrorObject`, `DEFAULT_TRANSPORT_NAME`, and `DEFAULT_RECEIVE_NAME` | Removed, with no replacement |

Added:

- Diagnostic kind `responseTooLarge`, for a response over the size or depth
  limit

### Swift: `SlimBridge`

No breaking changes.

Changed:

- A message whose web view was already released is refused, and reported as
  `unexpectedWebView`
  ([#318](https://github.com/ProjectFlora/SlimBridge/issues/318))
- A message that is not valid JSON and also has a duplicate member name is
  reported as `parseError` instead of `duplicateMember`

### Android: `net.project-flora:slimbridge`

Breaking:

- **`emit` and `call` reach no page until the app sets a delivery allowlist.**
  Before, they reached every page that matches the `attach` rules. This does
  not show up when compiling. Name the origins that need the app's data:

  ```kotlin
  bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://app.example")))
  ```

  `AllowedOrigins.AnyOrigin` keeps the earlier behavior: the `attach` rules
  still apply
  ([#322](https://github.com/ProjectFlora/SlimBridge/issues/322))
- `Bridge.Options` is made with a builder
  ([#323](https://github.com/ProjectFlora/SlimBridge/issues/323)):

  ```kotlin
  // 0.7.0
  Bridge(Bridge.Options(injectsShim = false))
  // 1.0.0
  Bridge(Bridge.Options.Builder().setInjectsShim(false).build())
  ```

- `Bridge.call` takes a `JsonObject?` for the params instead of a `JsonValue?`
- `Diagnostic.Kind` has the new value `DELIVERY_ORIGIN_NOT_ALLOWED`, so a
  `when` over it without an `else` branch needs one

Changed:

- `JsonObject` and `JsonArray` refuse changes made from Java code

`net.project-flora:slimbridge-processor` has no changes of its own. Use the
same version as the library.

### Windows: `SlimBridge.Core` and `SlimBridge.WebView2`

Breaking:

| 0.7.0 | 1.0.0 |
| --- | --- |
| `AllowedOrigins.Any` | `AllowedOrigins.AnyOrigin` |
| `Bridge.CallAsync` takes a `JsonValue?` for the params | It takes a `JsonObject?` |
| `JsonObject.Set` | Build the object with its constructor: `new JsonObject([new("count", value)])` |
| `JsonObject.Contains` | `ContainsKey` |
| `JsonObject.NameAt`, `JsonObject.ValueAt`, `JsonNumber.IsValidNumberText` | No longer public |
| `JsonValue`, `BridgeException`, and `BridgeRegistrationException` can be subclassed | They cannot |
| Public constructors of `JsonParseException` and `WebView2NotSupportedException` | No longer public |

Changed:

- A document whose origin the browser reports as opaque is treated as opaque,
  also when its response headers could not be matched to it. This needs
  WebView2 Runtime 159 or later. For this, `AttachAsync` enables the `Page`
  domain of the DevTools Protocol
  ([#290](https://github.com/ProjectFlora/SlimBridge/issues/290))

### Linux: `slimbridge` (C library)

Breaking:

- `slim_bridge_bridge_hold_ready_for_conformance()` and
  `slim_bridge_bridge_send_ready_for_conformance()` are no longer public. They
  were test hooks
- The shared library exports only the `slim_bridge_*` functions of its public
  header, and none of the internal `sb_*` functions

Changed:

- A message over the size limit is dropped as soon as it arrives, also while
  the adapter still checks which document sent it
  ([#317](https://github.com/ProjectFlora/SlimBridge/issues/317))
