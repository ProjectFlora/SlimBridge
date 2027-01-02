# Native-to-JS calls

The app can run a method the page registered and await its result, the
request/response counterpart of [events](events.md). The page registers the
method with `bridge.handle`, and the app calls it with its adapter's `call`.

## The page registers a method

```js
const off = SlimBridge.bridge.handle('page.getScrollPosition', () => ({
  y: window.scrollY,
}));
```

The handler returns a value or a Promise; `undefined` is sent as `null`. To
answer with an error, throw a `BridgeError` with a code outside the protocol's
reserved range (see [Errors](errors.md)). A request for a method without a
handler is answered with `-32601` (`Method not found`), and a request that
arrives before the bridge connects is answered with `-32004` (`Not connected`).
`handle` returns a function that unregisters the method.

## The app calls the method

| Platform | Call the page | Result |
| --- | --- | --- |
| [Apple](../../apple/README.md) | `try await bridge.call("page.getScrollPosition", timeout: .seconds(5))` | `JSONValue` or a typed `R` |
| [Android](../../android/README.md) | `val y = bridge.call("page.getScrollPosition")` (`suspend`, main thread) | the page's result |
| [Windows](../../windows/README.md) | `JsonValue y = await bridge.CallAsync("page.getScrollPosition", timeout: TimeSpan.FromSeconds(5))` | `JsonValue` |
| [Linux](../../linux/README.md) | `slim_bridge_bridge_call(bridge, "page.getScrollPosition", NULL, -1, NULL, on_result, NULL)` | In `on_result`, call `slim_bridge_bridge_call_finish()` for the JSON text or a `GError`. Free the returned text with `g_free()`. |

```swift
let position: JSONValue = try await bridge.call("page.getScrollPosition", timeout: .seconds(5))
```

```kotlin
lifecycleScope.launch { // on the main thread
    val position = bridge.call("page.getScrollPosition")
}
```

```csharp
JsonValue position = await bridge.CallAsync("page.getScrollPosition", timeout: TimeSpan.FromSeconds(5));
```

## Delivery, queuing, and timeout

- A call reaches the page only while the page's origin is on the
  [delivery allowlist](origin-allowlist.md). A refused call fails with `-32004`
  (`Not connected`) and its request is never sent; both are reported to the
  diagnostics hook.
- A call made before the page is known to be connected waits in one queue and
  is sent, in order, once it is: after the handshake, the app's side sends a
  `slimbridge.ping` request and waits for its answer (spec §13.4). A call to a
  page that does not turn out to be connected fails with `-32004`.
- A page with its own JS side, instead of this package, must answer that
  request like any request for an unknown method: with `-32601` once it is
  connected, and with `-32004` before.
- The call's timeout runs from when the call was made, even while the request is
  still queued. It fails with `-32001` (`Timeout`) at the deadline (30 seconds by
  default), and with `-32002` (`Cancelled`) when cancelled. See
  [Timeouts](timeouts.md).
- A request or event over the size limit is not sent: the call fails with
  `-32003` (`Message too large`), spec §10.

## Threading

Every adapter has threading rules for calls:

- **Apple**: `call` is `async`; cancelling the calling task ends the call with
  `-32002`.
- **Android**: `call` is `suspend` and main-thread only, so it runs in a
  coroutine. Cancelling the coroutine does **not** settle the call (the platform
  coroutine API offers no cancellable suspension); bound the wait with the
  call's `timeout` instead.
- **Windows**: `CallAsync` is a `Task`; its `CancellationToken` cancels the call
  with `-32002`. It runs on the thread that owns the web view.
- **Linux**: the callback runs on the bridge's main thread; a `GCancellable`
  cancels the call with `-32002`.

## See also

- [spec §12 (Both directions)](../../spec/protocol.md#12-both-directions) and
  [§12.1 (Origin rules for delivery)](../../spec/protocol.md#121-origin-rules-for-delivery)
- [Events](events.md) — the fire-and-forget counterpart
- [Errors](errors.md) — what a failed call throws
- [Timeouts](timeouts.md) — the call timeout and cancellation