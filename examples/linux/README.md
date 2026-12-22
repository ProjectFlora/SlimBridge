# Linux example app

A small GTK app that shows the [Linux adapter](../../linux/) at work:

- **Setup**: create a `SlimBridgeBridge`, register methods, set the allowlists,
  and attach it to the web view
- **Calls, both ways**: the page calls `demo.add` and `demo.status` in C; the
  app calls `page.getState`, a method the page registered
- **Events**: the app sends `demo.tick` events to the page
- **The origin allowlist**: only the page's origin, `example://local`, may
  call the `demo` module

The app is a target of the [linux/](../../linux/) Meson build (the counterpart
of the Windows example's project reference and the Android example's composite
build), so it always builds against the current sources. Like the adapter, it
builds for both WebKitGTK APIs: `webkitgtk-6.0` with GTK 4, or
`webkit2gtk-4.1` with GTK 3.

## Run it

Requirements: a Linux distribution with WebKitGTK 2.52 or later (see
[linux/README.md](../../linux/README.md#minimums)), Meson, Ninja, a C
compiler, the development packages of GTK 3 or 4, WebKitGTK, and
`libjson-glib-dev` (the app parses the page's params with
[json-glib](https://gnome.pages.gitlab.gnome.org/json-glib/), the C
ecosystem's JSON library).

From the repository root:

```sh
cd linux
meson setup build                # or: meson setup build -Dwebkit_api=4.1
meson compile -C build
./build/slimbridge-example
```

The `examples` option (on by default, like `tests`) builds the app;
`-Dexamples=false` skips it. CI builds the app for both APIs but does not run
it.

## What to try

The window shows the page on top and the app's side of the demo below: two
buttons and a log.

1. The page's header reads `bridge: connected` once the handshake is done.
2. On the page, tap **Call demo.add**: the app adds the numbers and the page
   shows `2 + 3 = 5`. **Call demo.status** returns the platform and the
   WebKitGTK and GTK versions.
3. In the app, tap **Emit demo.tick**: the page lists each event it receives.
4. In the app, tap **Call page.getState**: the page answers with its state,
   and the app's log shows the result.
5. The app's log shows a `diagnostic:` line for every protocol problem; a
   refused-origin diagnostic appears when a module the page may not call is
   called (see [Origins and frames](../../linux/README.md#origins-and-frames)).

## How it works

| File | Role |
|---|---|
| [`main.c`](main.c) | The whole app: sets up the bridge and the web view, serves the page, and runs the app's side of the demo |
| [`web/index.html`](web/index.html) | The demo page, like the other examples' |

There is no separate build file: the `slimbridge-example` target lives in
[`linux/meson.build`](../../linux/meson.build), so the app builds against the
library of the same checkout, for the selected WebKitGTK API.

### Setup (`on_activate`)

```c
app.bridge = slim_bridge_bridge_new ();
slim_bridge_bridge_register_method (app.bridge, "demo.add", add_handler, NULL, NULL, &error);
slim_bridge_bridge_register_method (app.bridge, "demo.status", status_handler, NULL, NULL, &error);
slim_bridge_bridge_set_allowed_origins (app.bridge, "demo", page_origins, &error);
slim_bridge_bridge_set_delivery_allowed_origins (app.bridge, page_origins, &error);

webkit_web_context_register_uri_scheme (webkit_web_context_get_default (), "example",
                                        on_uri_scheme_request, NULL, NULL);
slim_bridge_bridge_attach (app.bridge, WEBKIT_WEB_VIEW (web_view), &error);  /* before loading */
webkit_web_view_load_uri (WEBKIT_WEB_VIEW (web_view), "example://local/index.html");
```

- The bridge injects the JS shim into the page (the default), so the page
  needs no build step or npm install: it uses `SlimBridge.bridge`, which the
  shim defines before the page's scripts run.
- The bridge belongs to the thread that created it: this app creates
  everything on the main thread and calls the bridge from there. The call
  callback (`on_call_done`) runs there too
  ([linux/README.md](../../linux/README.md#threads)).
- The params of `demo.add` are parsed with json-glib and checked to be
  integers within the range a JavaScript number holds exactly; anything else
  is answered with an application error (code 1), like the other examples.
- Setup failure prints the `GError` and stops: the names and origins above
  are constants, so it only fails on a broken environment.

### Why a custom scheme

The allowlist matches the **origin** of the page's main frame. A page loaded
from `file://` has an opaque origin, which matches no allowlist entry. The
scheme handler in `main.c` serves the bundled `web/` folder at
`example://local/index.html` (the same scheme the Apple example uses, and the
way the conformance harness serves its runner page), so the page's origin is
`example://local`, and `slim_bridge_bridge_set_allowed_origins()` matches it.
A page on a web server works the same way, with its `https://` origin. See
[Origins and frames](../../linux/README.md#origins-and-frames).

### The page (`web/index.html`)

```js
const sum = await bridge.call('demo.add', { a, b });      // page -> app
bridge.on('demo.tick', (data) => { /* show it */ });      // app -> page events
bridge.handle('page.getState', () => ({ ticksReceived })); // app -> page calls
```

Errors from the app arrive as `SlimBridge.BridgeError`, with the protocol's
`code` and `message`.

### The app's side

```c
slim_bridge_bridge_emit (app.bridge, "demo.tick", data, &error);   /* fire and forget */
slim_bridge_bridge_call (app.bridge, "page.getState", NULL, 5000, NULL, on_call_done, &app);
char *state = slim_bridge_bridge_call_finish (bridge, result, &error_data, &error);
```

Both work as soon as the page is loading: messages made before the page's
handshake completes wait in a queue and go out once it connects.

## Not shown

- Events from the page to the app: the adapter has no native-side listener
  API yet, so events the page sends are dropped (see
  [Status](../../linux/README.md#status)).
- The origin allowlist as something to toggle: the `apple/` example shows a
  module the page may not call until you allow it. Here the allowlist is set
  once, for the `demo` module, like the Windows example.
- Bundling the `slimbridge` npm package in the page instead of using the
  injected shim (`injects-shim` `FALSE`; see the
  [JS package](../../js/README.md)).
