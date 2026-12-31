# Origin allowlist

The bridge is **closed by default**: a page cannot call a method, and the app's
events and calls do not reach a page, until the app says so. Two allowlists
control this, plus a main-frame rule and (on Android) the attach rules.

## The module allowlist

A request reaches a handler only when the page's origin is on the allowlist of
the method's **module** — the first segment of its name (`math` for
`math.add`). A module without an allowlist, or with an empty one, is not
callable from any origin.

```csharp
// Native side (Windows): the page's origin must be allowed before it can call
// math.add. Each platform has its own spelling, in the table below.
bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
```

The handshake (`slimbridge.hello`) is **not** subject to allowlists: the main
frame of any origin connects, and then gets `-32000` for each module that does
not allow it. A request before the handshake completes gets `-32004`, whatever
its origin.

## The delivery allowlist

The other direction is closed by default too: `emit` and the app's calls reach
the page only while the page's origin is on the **delivery allowlist**. A web
view can navigate to any origin, and a page it lands on can listen and handle
like any other page, so without this the app's data would reach a page the app
does not control.

- A refused event is dropped; a refused call fails with `-32004` (`Not
  connected`) and its request is never sent. Both are reported to the
  diagnostics hook.
- The check runs where a message is sent, so an allowlist set later covers a
  message queued before the handshake.
- The handshake and the responses to the page's requests are not gated.

The module allowlist and the delivery allowlist are separate because the Android
attach rules may have wildcards: with `https://*.example.com`, a page on any
subdomain connects, and the delivery allowlist then decides which of them may
receive the app's data.

## The main-frame rule

Only the **top-level (main) frame** may use the bridge. A request from a
subframe is refused whatever its origin — the main frame's own origin included —
and is answered with `-32000` (`Origin not allowed: only the main frame may use
the bridge`). On Windows an iframe never connects at all: its hello is never
answered, so its bridge becomes unavailable.

## Origin rules

Allowlist entries are exact origins, written `scheme://host` or
`scheme://host:port` (a trailing `/` is accepted). The rules are the same on
every platform:

- **No wildcards** in a module or delivery allowlist: `https://app.example` does
  not allow `http://app.example`, `https://www.app.example`, or
  `https://app.example:8443`. (Android's *attach* rules are the exception: they
  use the `WebViewCompat.addWebMessageListener` syntax, where a host may start
  with `*.`.)
- Scheme and host are compared in lowercase, and the scheme's default port (80
  for `http`, 443 for `https`) may be written or left out.
- Custom schemes (such as `app://local`) work the same way; their hosts are
  reported in lowercase.
- Internationalized host names are given in their ASCII (`xn--`) form, and IP
  addresses are compared in the form the URL Standard serializes them.
- **Opaque origins** — `about:blank`, `data:`, `file:`, a page loaded without a
  base URL, a sandboxed frame — match no entry and are reported as `null`. Serve
  the page from a real origin so the allowlist can name it.
- `AllowedOrigins.AnyOrigin` (`.anyOrigin` on Apple) opts a module or delivery
  out of the check: any origin, opaque ones included, may use it. Use it only
  for modules safe to expose to any web content, never for modules that handle
  credentials or tokens.

## What refusal looks like

A refused request is answered with `-32000` (`Origin not allowed: <origin>`) and
reported to the diagnostics hook (`originNotAllowed`, or `notMainFrame` for a
subframe). A refused delivery is reported as `deliveryOriginNotAllowed`. The
handler never runs, and the origin check comes before the method lookup, so a
refused page cannot learn which methods exist.

## Per-platform API

| Platform | Module allowlist | Delivery allowlist |
| --- | --- | --- |
| [Apple](../../apple/README.md#origins-and-frames) | `setAllowedOrigins(.origins([...]) / .anyOrigin, forModule:)`, `removeAllowedOrigins(forModule:)` | `setDeliveryAllowedOrigins(_:)`, `removeDeliveryAllowedOrigins()` |
| [Android](../../android/README.md#origins-and-frames) | `setAllowedOrigins(module, AllowedOrigins)`, `removeAllowedOrigins(module)` | `setDeliveryAllowedOrigins(AllowedOrigins)`, `removeDeliveryAllowedOrigins()` |
| [Windows](../../windows/README.md#origins-and-frames) | `SetAllowedOrigins(module, AllowedOrigins)`, `RemoveAllowedOrigins(module)` | `SetDeliveryAllowedOrigins(AllowedOrigins)`, `RemoveDeliveryAllowedOrigins()` |
| [Linux](../../linux/README.md#origins-and-frames) | `slim_bridge_bridge_set_allowed_origins(bridge, module, origins, &error)`, `_allow_any_origin`, `_remove_allowed_origins` | `slim_bridge_bridge_set_delivery_allowed_origins(bridge, origins, &error)`, `_allow_delivery_to_any_origin`, `_remove_delivery_allowed_origins` |

Android adds the attach rules as the outer limit: `attach(webView,
allowedOriginRules)` decides which pages get the shim and the channel at all,
and a page outside them has no channel even with `AnyOrigin`.

## See also

- [spec §12 (Both directions)](../../spec/protocol.md#12-both-directions) and
  [§12.1 (Origin rules for delivery)](../../spec/protocol.md#121-origin-rules-for-delivery)
- [docs/threat-model.md](../threat-model.md) — what the bridge protects and what the app must do
- [Errors](errors.md) — `-32000` and `-32004`