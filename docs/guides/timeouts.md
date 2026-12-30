# Timeouts

Every call and the handshake wait for an answer with a deadline. When the
deadline ends, the call fails with `-32001` (`Timeout`); cancelling it fails
with `-32002` (`Cancelled`).

## Call timeout

A call waits for the page's (or the app's) response until the response arrives,
the call's timeout ends, or it is cancelled. The default is **30 seconds**
(`DEFAULT_TIMEOUT`, spec §9.3).

- The timeout runs from when the call was made, **even while the request is
  still queued** before the handshake completes (spec §9.3, §13.6). A call that
  times out or is cancelled while queued is never sent.
- `0` disables the timeout: the call waits without a deadline.
- When the timeout ends or the signal cancels, the request stops being
  outstanding: a response that arrives later is ignored, and its id is never
  reused (spec §7).

| Platform | Set the timeout | Disable | Maximum |
| --- | --- | --- | --- |
| [JavaScript](../../js/README.md) | `bridge.call(method, params, { timeout: 5000 })` (milliseconds) | `timeout: 0` | 2147483647 ms |
| [Apple](../../apple/README.md) | `bridge.call(method, timeout: .seconds(5))` (`Duration?`; `nil` is the default) | `.zero` | — |
| [Android](../../android/README.md) | `bridge.call(method, timeout = Duration.ofSeconds(5))` (`Duration?`; `null` is the default) | `Duration.ZERO` | — |
| [Windows](../../windows/README.md) | `bridge.CallAsync(method, parameters, timeout: TimeSpan.FromSeconds(5))` (`TimeSpan?`; `null` is the default) | `TimeSpan.Zero` | 4294967294 ms (~49.7 days) |
| [Linux](../../linux/README.md) | `slim_bridge_bridge_call(bridge, method, params, timeout_ms, ...)` (`-1` is the default) | `0` | — |

A timeout outside the allowed range is a local error before anything is sent: a
`RangeError` in JavaScript, an `ArgumentOutOfRangeException` on Windows, and a
`BridgeValidationError` on Apple.

## Cancellation

| Platform | Cancel with |
| --- | --- |
| [JavaScript](../../js/README.md) | an `AbortSignal`: `bridge.call(method, params, { signal: controller.signal })` |
| [Apple](../../apple/README.md) | cancelling the calling `Task` |
| [Android](../../android/README.md) | bound the wait with the timeout — cancelling the coroutine does **not** settle the call |
| [Windows](../../windows/README.md) | a `CancellationToken` |
| [Linux](../../linux/README.md) | a `GCancellable` |

On every platform that supports it, cancellation settles the call with `-32002`
(`Cancelled`). On Android the platform coroutine API offers no cancellable
suspension, so the call's `timeout` is the way to bound the wait.

## Handshake timeout

The handshake timeout is a page-side setting: the page's bridge waits for the
native side's hello result. The default is **10 seconds**
(`DEFAULT_HANDSHAKE_TIMEOUT`, spec §13.5). When the wait ends without a hello
result, the bridge becomes `unavailable`: queued and new calls reject with
`-32004` (`Not connected`), and events are dropped.

```js
const bridge = createBridge({ transport, handshakeTimeout: 10000 });
```

The value must be greater than 0 and at most 2147483647 milliseconds. A native
adapter answers the handshake at once, so the wait matters mainly for a page
outside an app, where `whenConnected()` rejects with `-32004` early.

## See also

- [spec §9.3 (Call timeout and cancellation)](../../spec/protocol.md#93-call-timeout-and-cancellation)
  and [§13.5 (JS side states)](../../spec/protocol.md#135-js-side-states)
- [Errors](errors.md) — `-32001` and `-32002`
- [Native-to-JS calls](native-to-js-calls.md) — the calls these timeouts bound