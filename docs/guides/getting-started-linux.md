# Getting started: Linux (C)

Connect a [WebKitWebView](https://webkitgtk.org/) in a GTK app to native C code
with the [`slimbridge`](../../linux/) adapter, and make the first call from the
page.

This guide takes an existing WebView to a working call. The
[example app](../../examples/linux/README.md) shows the same setup running in a
full GTK window, with events and the origin allowlist.

## Requirements

| | Minimum |
| --- | --- |
| WebKitGTK | 2.52 (`webkitgtk-6.0` for GTK 4, `webkit2gtk-4.1` for GTK 3) |
| Toolchain | Meson, Ninja, a C11 compiler, the GTK 3 or 4 development packages |
| JSON-GLib | Development package (`json-glib-1.0`): the sample below parses with it, and the default Meson build also builds the example app, which needs it |

The adapter checks the WebKitGTK version at run time and refuses to attach below
the minimum. See [Minimums](../../linux/README.md#minimums) for the details and
rationale. The adapter supports SlimBridge protocol version **1**.

## Install

There is no registry for a C library: the adapter ships as source in the shared
`v{version}` tag. Get the 1.0 source, build it, and install the library:

```sh
git clone --branch v1.0.0 --depth 1 https://github.com/ProjectFlora/SlimBridge.git
cd SlimBridge/linux

meson setup build -Dwebkit_api=6.0     # or -Dwebkit_api=4.1 for GTK 3
meson compile -C build
meson install -C build
```

Your app links the installed library through its pkg-config module, which brings
GLib and the selected WebKitGTK API. The module is named after the WebKitGTK
API you built, and does not export JSON-GLib, so the sample below names
`json-glib-1.0` too:

```sh
# GTK 4 build (-Dwebkit_api=6.0):
cc myapp.c $(pkg-config --cflags --libs slimbridge-webkitgtk-6.0 json-glib-1.0) -o myapp

# GTK 3 build (-Dwebkit_api=4.1):
cc myapp.c $(pkg-config --cflags --libs slimbridge-webkit2gtk-4.1 json-glib-1.0) -o myapp
```

The page's bridge comes with the adapter: it embeds the
[JS shim](../../js/README.md#injectable-shim) as a GResource, so the page needs
no npm package and no installed data file.

## Set up the bridge

Create a bridge, register the methods the page may call, set the allowlists, and
attach the bridge **before** loading the page. The bridge belongs to the GTK main
thread. A `NULL`-terminated array of origins is the allowlist.

```c
#include <json-glib/json-glib.h>
#include <slimbridge/slimbridge.h>

/* A method the page can call. The request's params are JSON text; this handler
 * uses json-glib (the example app shows the same pattern). Application errors
 * use a code outside the protocol's reserved range (here, 1). */
static void
math_add (SlimBridgeBridge    *bridge,
          SlimBridgeInvocation *invocation,
          gpointer              user_data)
{
  const char *params_text = slim_bridge_invocation_get_params (invocation);

  GError *error = NULL;
  JsonParser *parser = json_parser_new ();
  if (!json_parser_load_from_data (parser, params_text, -1, &error) ||
      !JSON_NODE_HOLDS_OBJECT (json_parser_get_root (parser))) {
    g_clear_error (&error);
    g_object_unref (parser);
    slim_bridge_invocation_return_error (invocation, 1, "params must be a JSON object", NULL);
    return;
  }

  JsonObject *params = json_node_get_object (json_parser_get_root (parser));
  gint64 a = json_object_get_int_member (params, "a");
  gint64 b = json_object_get_int_member (params, "b");
  g_object_unref (parser);

  char *result = g_strdup_printf ("%lld", (long long) (a + b));
  slim_bridge_invocation_return_result (invocation, result);
  g_free (result);
}

static const char *const app_origins[] = { "https://app.example", NULL };

GError *error = NULL;
SlimBridgeBridge *bridge = slim_bridge_bridge_new ();
slim_bridge_bridge_register_method (bridge, "math.add", math_add, NULL, NULL, &error);

/* Closed by default: which origins may call math, and which pages the app's
 * events and calls reach. */
slim_bridge_bridge_set_allowed_origins (bridge, "math", app_origins, &error);
slim_bridge_bridge_set_delivery_allowed_origins (bridge, app_origins, &error);

/* Attach before loading: a page that has not loaded yet gets the shim. */
if (!slim_bridge_bridge_attach (bridge, web_view, &error))
  g_warning ("No bridge: %s", error->message);
webkit_web_view_load_uri (web_view, "https://app.example/");
```

`web_view` is the `WebKitWebView` in your GTK window; the
[example app](../../examples/linux/README.md) shows the full window. A page
served from `file://` has an opaque origin and matches no allowlist entry, so
serve the page from a real origin (an HTTP server or a custom scheme handler, as
the example does).

## The page

The injected shim defines `SlimBridge.bridge`. Wait for the connection, then
call the method you registered. The call returns a promise; a minimal page
runs it in an async function and shows the first call's result or error:

```html
<p>sum: <span id="result">…</span></p>
<script>
  const result = document.getElementById('result');
  (async () => {
    try {
      await SlimBridge.bridge.whenConnected();   // resolves once the app is reachable
      result.textContent = await SlimBridge.bridge.call('math.add', { a: 1, b: 2 }); // 3
    } catch (error) {
      result.textContent = `failed: ${error.code} ${error.message}`;
    }
  })();
</script>
```

Calls made before the handshake completes wait in a queue and are sent once the
bridge connects, so there is no need to wait — `whenConnected()` tells a page
outside an app early. See [The page's bridge](../../js/README.md#the-pages-bridge).

## The first call

Load a page served from `https://app.example` and run the snippet above. The
page shows `3`, and the app's handler ran with `a = 1`, `b = 2`. A page
from any other origin is refused with `-32000` (`Origin not allowed`) before the
handler runs, because the `math` module's allowlist does not include it.

To send an event to the page and call a method the page registered, see
[Events](events.md) and [Native-to-JS calls](native-to-js-calls.md).

## Next steps

- [Events](events.md) — events in both directions
- [Native-to-JS calls](native-to-js-calls.md) — calling page methods from C
- [Errors](errors.md) — error codes and handling
- [Origin allowlist](origin-allowlist.md) — which pages may call which modules
- [API reference](https://projectflora.github.io/SlimBridge/linux/) — the full `slimbridge` C API
- [Linux README](../../linux/README.md) — the transport, origins and frames, and the build