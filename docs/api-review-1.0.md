# API review for 1.0

This is the record of the review that froze the public API for 1.0
([#58](https://github.com/ProjectFlora/SlimBridge/issues/58)). It compared the
API of every package at version 0.7.0, and lists what was changed, what was
kept on purpose, and what must still land. The current API is in the
[listings](public-api.md), and the promise for 1.x is in
[CONTRIBUTING.md](../CONTRIBUTING.md#compatibility-from-10).

## Status

The freeze is complete. These landed after the review:

- [#322](https://github.com/ProjectFlora/SlimBridge/issues/322): the delivery
  allowlist on Android ([below](#android-delivery-allowlist-322))
- [#323](https://github.com/ProjectFlora/SlimBridge/issues/323): an extensible
  `Bridge.Options` in Kotlin ([below](#kotlin-bridgeoptions-323))

Two more issues were decided before 1.0. Neither added an option:

- [#315](https://github.com/ProjectFlora/SlimBridge/issues/315): a bound for
  the queue of messages waiting for the handshake. It is fixed
- [#316](https://github.com/ProjectFlora/SlimBridge/issues/316): how the native
  side handles a flood of messages. It is a documented limitation

[#257](https://github.com/ProjectFlora/SlimBridge/issues/257) (detecting page
changes on Android) does not change the API: it was decided to keep
`Bridge.pageStarted()`
([why](../android/README.md#why-the-host-reports-page-changes)).

## What the freeze covers

| Surface | Defined by |
| --- | --- |
| The npm package's exports, and the `SlimBridge` page global that the shim defines | [js/README.md](../js/README.md) |
| The `slimbridge-generate` command: its options, and the shape of the TypeScript it writes | [js/README.md](../js/README.md) |
| The Swift library and the macros `@SlimBridgeModule`, `@SlimBridgeMethod`, and `@SlimBridgeEvent` | [apple/README.md](../apple/README.md) |
| The Kotlin library, its annotations, and the annotation processor. The processor's only public class is its KSP entry point, and it has no options | [android/README.md](../android/README.md) |
| `SlimBridge.Core` and `SlimBridge.WebView2` | [windows/README.md](../windows/README.md) |
| The C API, its GIR, and the symbols the shared library exports | [linux/README.md](../linux/README.md) |
| The method definition format, version 1 | [spec/method-definitions.md](../spec/method-definitions.md) |

Method definition format 1 is final with this review. Its own rules say what a
revision within format 1 may add
([Format versioning](../spec/method-definitions.md#11-format-versioning)).

## Changed: closed what should not be public

| Package | Change | Reason |
| --- | --- | --- |
| .NET | `JsonObject.Set` is internal. Apps build an object with the constructor | `JsonObject` is read-only, and `JsonObject.Empty` is one shared instance that the core also uses. An app that called `Set` on it would have changed later requests |
| .NET | `JsonObject.NameAt`, `JsonObject.ValueAt`, `JsonObject.Contains`, and `JsonNumber.IsValidNumberText` are internal | Helpers of the parser and the writer. `Contains` duplicated `ContainsKey` |
| .NET | `JsonValue` cannot be subclassed outside the package; `BridgeException` and `BridgeRegistrationException` are sealed | The types are closed in Swift and Kotlin too. Opening them later is compatible, closing them is not |
| .NET | The constructors of `JsonParseException` and `WebView2NotSupportedException` are internal | Only the library creates them |
| Linux | The two conformance hooks left the installed header | They are test hooks |
| Linux | The shared library exports only the `slim_bridge_*` functions of the public header | It also exported every internal `sb_*` function |
| npm | `ErrorObject`, `DEFAULT_TRANSPORT_NAME`, and `DEFAULT_RECEIVE_NAME` are no longer exported | Nothing public used them |

## Changed: aligned names and types

| Package | Change | Reason |
| --- | --- | --- |
| npm | Diagnostic kinds `requestWithoutId` → `missingId`, `sendError` → `deliveryError` | The names the native adapters use |
| npm | New diagnostic kinds `eventTooLarge` and `responseTooLarge`, for an event or a response over the size or depth limit | The native adapters report these too |
| npm | `bridge.version` → `bridge.protocolVersion` | It is the protocol version, not the package version |
| .NET | `AllowedOrigins.Any` → `AllowedOrigins.AnyOrigin` | The name in Swift and Kotlin |
| Kotlin, .NET | `call` and `CallAsync` take a `JsonObject?` for the params | Anything but an object was refused at run time. Now it does not compile |

## Decided in the review, landed later

### Android delivery allowlist (#322)

The Android `Bridge` gets `setDeliveryAllowedOrigins` and
`removeDeliveryAllowedOrigins`, closed by default, as on the other native
platforms:

- They take the same `AllowedOrigins` values and entry rules as
  `setAllowedOrigins`
- `emit`, `call`, and each queued message are checked against the page's origin
  when they are sent. A refused event is dropped and reported with the new
  diagnostic kind `DELIVERY_ORIGIN_NOT_ALLOWED`. A refused call is reported and
  fails with -32004
- The handshake and responses are not restricted, and the rules given to
  `attach` stay as the outer limit

Rejected: keeping the `attach` rules as the only delivery rule. They accept
wildcards, so delivery could be wider than on the other platforms, and closing
it by default after 1.0 would break apps.

### Kotlin `Bridge.Options` (#323)

The public constructor of `Bridge.Options` is replaced by a form that can grow,
for example a builder, with the same options, defaults, and validation. Adding
a parameter to a constructor with default arguments changes its JVM signature,
so the first new option in 1.x would break apps compiled against an earlier
version. #323 chooses the exact form.

## Kept on purpose

- **Error types** follow their platform: `BridgeError` in JavaScript, Swift,
  and Kotlin, `BridgeException` in .NET, and `GError` in C
- **.NET handlers** receive a `JsonElement`, while `CallAsync` returns a
  `JsonValue`. This lets a handler use `System.Text.Json` directly
- **Other differences in diagnostic kinds** reflect what each platform can
  detect
