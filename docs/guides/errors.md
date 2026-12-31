# Errors

The bridge reports problems as error objects with a code, a message, and extra
data. Decide what to do from the **code**, never from the message: the message is
human-readable and for logs.

## The error object

| Member | Meaning |
| --- | --- |
| `code` | A 32-bit signed integer. The protocol reserves the negative range below |
| `message` | A human-readable description, for logs |
| `data` | Extra information, or absent |
| `hasData` | (JavaScript) whether the error has `data`; tells absent from `null` |

`message` and `data` reach the other side, so they must not contain secrets.

## Reserved codes

The protocol reserves these codes (spec §9.2). Use codes **outside** -32768 to
-32000 for your own errors; positive codes are recommended.

| Name | Code | Meaning |
| --- | --- | --- |
| `ParseError` | -32700 | A message is not valid JSON |
| `InvalidMessage` | -32600 | The message matches no message kind |
| `MethodNotFound` | -32601 | No handler for the method |
| `InvalidParams` | -32602 | `params` is not an object, or does not decode |
| `InternalError` | -32603 | A handler failed with something other than a `BridgeError` |
| `OriginNotAllowed` | -32000 | The page's origin is not allowed (see [Origin allowlist](origin-allowlist.md)) |
| `Timeout` | -32001 | No response within the timeout (see [Timeouts](timeouts.md)) |
| `Cancelled` | -32002 | The call was cancelled |
| `MessageTooLarge` | -32003 | The message is over the size or depth limit |
| `NotConnected` | -32004 | The bridge is not connected, or delivery was refused |
| `UnsupportedProtocolVersion` | -32005 | The two sides share no protocol version |

## Raising an error from a handler

When a handler answers an error, throw the platform's `BridgeError` with your
own code; it reaches the caller as its error object:

```js
// page
throw new BridgeError(1001, 'Camera permission denied', { data: { permission: 'camera' } });
```

```swift
// Apple
throw BridgeError(code: 1001, message: "Camera permission denied", data: ...)
```

```kotlin
// Android
throw BridgeError(ErrorCode.INVALID_PARAMS, "a and b must be integers")
```

```csharp
// Windows
throw new BridgeException(1001, "Camera permission denied");
```

```c
// Linux
slim_bridge_invocation_return_error(invocation, 1001, "Camera permission denied", NULL);
```

Anything else a handler throws (and a result that cannot be serialized) is
answered with `-32603` (`Internal error`), without the error's details, and
reported to the diagnostics hook.

## Error types per platform

| Platform | Error type | Notes |
| --- | --- | --- |
| [JavaScript](../../js/README.md) | `BridgeError`, `ErrorCode` | `code`, `message`, `data`, `hasData` |
| [Apple](../../apple/README.md) | `BridgeError`, `BridgeValidationError` | `BridgeValidationError` is a local validation failure of the caller's own inputs; nothing reaches the page |
| [Android](../../android/README.md) | `BridgeError`, `ErrorCode` | `message` and `data` reach the web content |
| [Windows](../../windows/README.md) | `BridgeException` | `Code` and `Message` |
| [Linux](../../linux/README.md) | `GError` | `SLIM_BRIDGE_PROTOCOL_ERROR` carries the spec's codes (`SlimBridgeProtocolError`); `SLIM_BRIDGE_ERROR` is a mistake in using the API |

## What a failed call reports

When the **page** calls the app, the page receives the handler's `BridgeError`
as is, or one of the reserved codes above (`-32601`, `-32602`, `-32603`,
`-32003`, `-32004`, `-32000`). When the **app** calls the page, its `call`
throws the page's error object, or `-32001` (timeout), `-32002` (cancelled),
`-32004` (not connected or delivery refused), `-32003` (too large). Each
platform README has the full tables:
[Apple](../../apple/README.md#errors),
[Android](../../android/README.md#errors),
[Windows](../../windows/README.md#native-to-js-delivery),
[Linux](../../linux/README.md#usage).

## See also

- [spec §9 (Errors)](../../spec/protocol.md#9-errors),
  [§9.1 (Error object)](../../spec/protocol.md#91-error-object), and
  [§9.2 (Reserved codes)](../../spec/protocol.md#92-reserved-codes)
- [Timeouts](timeouts.md) — `-32001` and `-32002`
- [Origin allowlist](origin-allowlist.md) — `-32000`