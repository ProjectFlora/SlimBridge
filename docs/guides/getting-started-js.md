# Getting started: web content (JavaScript)

Talk to the native app from the page with the [`slimbridge`](../../js/) npm
package, and make the first call. This is the web-content side of the bridge:
it runs inside the WebView of a SlimBridge app on every platform.

This guide assumes the native app is already set up with a method the page can
call — see the [Apple](getting-started-apple.md), [Android](getting-started-android.md),
[Windows](getting-started-windows.md), or [Linux](getting-started-linux.md)
guide. The [example apps](../../examples/) show the page side running.

## Requirements

The package runs in the WebView of a supported platform: WKWebView (iOS 18,
macOS 15), Android System WebView (Chromium 101 or later), WebView2 Runtime
(Chromium 86 or later), or WebKitGTK 2.52 or later. See
[Supported engines](../../js/README.md#supported-engines) and
[Supported platforms](../../README.md#supported-platforms). The package supports
SlimBridge protocol version **1**.

## Install

```sh
npm install slimbridge@^1.0.0
```

There are two ways to use the package from the page, depending on how the native
app is set up.

## Use the injected shim

Each native adapter injects the package into the WebView as one script, so the
page needs no bundler and no npm package of its own: the adapter defines
`SlimBridge` on injection and creates the page's bridge on it. Use it directly,
wrapped in an async function so a plain `<script>` can run it — top-level
`await` is a syntax error outside a module, and a module using it needs
Chromium 89 or later, newer than the WebView2 minimum above:

```js
(async () => {
  try {
    await SlimBridge.bridge.whenConnected();   // resolves once the app is reachable
    const sum = await SlimBridge.bridge.call('math.add', { a: 1, b: 2 }); // 3
    console.log(sum);
  } catch (error) {
    console.error(`failed: ${error.code} ${error.message}`);
  }
})();
```

The automatic bridge supports one startup order: the native side registers its
channel before the shim runs. If the platform API may appear after injection, or
you need custom options, create a bridge yourself with
`SlimBridge.detectTransport()` and `SlimBridge.createBridge()` (see
[The page's bridge](../../js/README.md#the-pages-bridge)).

## Bundle the package

If your page has its own build, install the package and create the bridge on the
platform transport. The injected shim's bridge already listens on the default
channel, so close it first and let the bundled copy take the channel over:

```js
import { createBridge, detectTransport } from 'slimbridge';

const transport = detectTransport();
if (!transport) throw new Error('Not running in a SlimBridge app');

// The shim's bridge already listens on this channel; closing it frees the
// channel for the bundled bridge (alternatives below). A no-op when the shim
// never loaded, as with the injection-disabled setting below.
globalThis.SlimBridge?.bridge?.close();

const bridge = createBridge({ transport });

await bridge.whenConnected();
const sum = await bridge.call('math.add', { a: 1, b: 2 });
```

`detectTransport()` finds the platform API present in the page (WebKit, Android,
WebView2) and returns `undefined` in a plain browser. Calls made before the
handshake completes wait in a queue and are sent once the bridge connects, so
there is no need to wait — `whenConnected()` tells a page outside an app early.

The shim and a bundled copy each want the channel, and a channel serves one
bridge at a time. Closing the shim's bridge is the only option on WebView2,
which has a single channel, and it works on every platform. Instead, you can
set the native side to not inject the shim at all (`injectsShim: false` on
Apple, `setInjectsShim(false)` on Android, `InjectsShim = false` on Windows,
`injects-shim` `FALSE` on Linux), leaving the bundled copy the page's only
bridge, or keep both by giving the bundled copy a second channel registered by
the native side (Android, WebKit). [The page's bridge](../../js/README.md#the-pages-bridge)
covers all of it.

## The first call

With the native app's `math.add` method registered and its module's allowlist
naming the page's origin, the snippet above resolves with `3`. A page whose
origin is not on the allowlist is refused with `-32000` (`Origin not allowed`);
see [Origin allowlist](origin-allowlist.md).

Events, native-to-JS calls, and error handling are the same from the page on
every platform:

```js
bridge.on('network.statusChanged', (data) => console.log(data.online));
bridge.handle('page.getScrollPosition', () => ({ y: window.scrollY }));
```

See [Events](events.md) and [Native-to-JS calls](native-to-js-calls.md).

## Next steps

- [Events](events.md) — listening for and sending events
- [Native-to-JS calls](native-to-js-calls.md) — handling calls from the app
- [Errors](errors.md) — `BridgeError` and error codes
- [Timeouts](timeouts.md) — call timeouts and cancellation
- [Type generation](type-generation.md) — typed wrappers from method definitions
- [API reference](https://projectflora.github.io/SlimBridge/js/) — the full `slimbridge` API
- [js README](../../js/README.md) — transports, the shim, and diagnostics