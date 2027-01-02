# Events

Events carry data from one side of the bridge to the other without a response:
the app pushes events into the page, and the page can send events to the app.

## Native → web content

The app sends an event with its adapter's `emit`, and the page listens with
`bridge.on`:

```js
const off = SlimBridge.bridge.on('network.statusChanged', (data) => {
  console.log('online:', data.online);
});
// Call off() when the page no longer needs this listener.
```

`data` is `undefined` when the event carries no payload, and `null` when the
payload is `null` — the two are never collapsed (spec §6). Listeners run in the
order they were added; an event with no listener is dropped silently.

| Platform | Send an event |
| --- | --- |
| [Apple](../../apple/README.md) | `bridge.emit("network.statusChanged", data: JSONValue?)` |
| [Android](../../android/README.md) | `bridge.emit("network.statusChanged", JsonObject)` |
| [Windows](../../windows/README.md) | `bridge.Emit("network.statusChanged", JsonValue?)` |
| [Linux](../../linux/README.md) | `slim_bridge_bridge_emit(bridge, "network.statusChanged", "{...}", &error)` |

On the native side, omitting the data sends an event with no `data` member, and
an explicit null sends a `null` payload — the two are distinct (spec §6); each
package README shows the spelling (`nil` / `.null` on Apple, `null` / `JsonNull`
on Android, `null` / `JsonNull.Instance` on Windows, `NULL` / the text `"null"`
on Linux).

## Web content → native

The page sends an event with `bridge.emit`, and the app would listen with a
native listener:

```js
SlimBridge.bridge.emit('page.visibilityChanged', { visible: true });
```

**There is no native-side listener API yet.** On every platform an event the
page sends is dropped, as an event with no listener. The page-side API is in
place; the native listener API is tracked as future work. Until then, use a
[method call](native-to-js-calls.md) for page-to-app data that the app must
receive.

## Queuing and delivery

- An event made before the page is known to be connected waits in a queue and
  is sent, in order, once it is: after the handshake, the app's side sends a
  `slimbridge.ping` request and waits for its answer (spec §13.4). A queued
  event whose page goes away, or does not turn out to be connected, is dropped
  and reported to the diagnostics hook.
- `emit` and the app's calls reach the page only while the page's origin is on
  the [delivery allowlist](origin-allowlist.md); a refused event is dropped and
  reported. The handshake itself is not gated.
- An event over the size limit is not sent: `emit` throws (or reports)
  `-32003` (`Message too large`), spec §10.

## Names

An event name has two or more lowerCamelCase segments (`network.statusChanged`),
and the `slimbridge` module is reserved for the protocol (spec §8). An invalid
or reserved name throws on the sending side.

## See also

- [spec §6 (Events)](../../spec/protocol.md#6-events) and
  [§12 (Both directions)](../../spec/protocol.md#12-both-directions)
- [Native-to-JS calls](native-to-js-calls.md) — the request/response counterpart
- [Errors](errors.md) — how a failed send is reported