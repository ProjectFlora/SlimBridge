# Getting started: Android (Kotlin)

Connect the platform [WebView](https://developer.android.com/reference/android/webkit/WebView)
in an Android app to native Kotlin code with the
[`slimbridge`](../../android/) package, and make the first call from the page.

This guide takes an existing WebView to a working call in both directions. The
[example app](../../examples/android/README.md) shows the same setup running,
with events and the origin allowlist.

## Requirements

| | Minimum |
| --- | --- |
| Android | 10 (API level 29, `minSdk = 29`) |
| `androidx.webkit` | 1.18.0 |
| Android System WebView | Chromium 101 or later (the oldest that passes the feature check) |

The adapter needs the WebView features `WEB_MESSAGE_LISTENER` and
`DOCUMENT_START_SCRIPT`, and refuses to attach to a WebView that lacks them. See
[Minimums](../../android/README.md#minimums) for the details and rationale, and
[Protocol versions](../../android/README.md#protocol-versions) for the version
(the package supports protocol version **1**).

## Install

Add the package from Maven Central in your app module's `build.gradle.kts`:

```kotlin
dependencies {
    implementation("net.project-flora:slimbridge:1.0.0")
}
```

The page's bridge comes with the package: the adapter injects the
[JS shim](../../js/README.md#injectable-shim), so the page needs no npm package.

## Set up the bridge

Create a `Bridge`, check that the installed WebView supports it, register the
methods the page may call, set the allowlists, and attach the bridge **before**
loading the page. Keep the bridge next to the web view for as long as the web
view uses it.

```kotlin
import net.projectflora.slimbridge.AllowedOrigins
import net.projectflora.slimbridge.Bridge
import net.projectflora.slimbridge.BridgeError
import net.projectflora.slimbridge.ErrorCode
import net.projectflora.slimbridge.JsonNumber

class BrowserActivity : AppCompatActivity() {
    private val bridge = Bridge(
        Bridge.Options.Builder()
            .setOnDiagnostic { Log.w("SlimBridge", it.toString()) }
            .build(),
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val webView = WebView(this)
        webView.settings.javaScriptEnabled = true
        setContentView(webView)

        if (!Bridge.isSupported()) {
            // The installed WebView is too old: show a fallback instead.
            return
        }

        // A method the page can call.
        bridge.register("math.add") { params ->
            val a = (params["a"] as? JsonNumber)?.toIntOrNull()
            val b = (params["b"] as? JsonNumber)?.toIntOrNull()
            if (a == null || b == null) {
                throw BridgeError(ErrorCode.INVALID_PARAMS, "a and b must be integers")
            }
            JsonNumber.of(a + b)
        }

        // Closed by default: only these origins may call the math module.
        bridge.setAllowedOrigins("math", AllowedOrigins.Origins(setOf("https://app.example")))
        // Which pages the app's events and calls reach (also closed by default).
        bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://app.example")))

        // The platform rules: which pages get the shim and the channel at all.
        bridge.attach(webView, setOf("https://app.example"))
        webView.loadUrl("https://app.example/")
    }

    override fun onDestroy() {
        bridge.detach()
        super.onDestroy()
    }
}
```

`attach` takes the platform rules of
`WebViewCompat.addWebMessageListener` (a scheme and host, with an optional port,
where a host may start with `*.`); they are the outer limit. The per-module
allowlist then decides which origins may call each module. See
[Origins and frames](../../android/README.md#origins-and-frames).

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
page shows `3`, and the app's handler ran with `a = 1`, `b = 2`. A page from
any other origin gets neither the shim nor the channel — the `attach` rules
above admit only `https://app.example` — so nothing it does reaches the app.
`-32000` (`Origin not allowed`) is the module allowlist's answer, for a page
the attach rules do admit but the `math` module's allowlist does not include:
with a wider `attach` rule such as `https://*.example`, a page on another
subdomain connects and is refused with `-32000` before the handler runs.

To send an event to the page and call a method the page registered, see
[Events](events.md) and [Native-to-JS calls](native-to-js-calls.md).

## Next steps

- [Events](events.md) — events in both directions
- [Native-to-JS calls](native-to-js-calls.md) — calling page methods from Kotlin
- [Errors](errors.md) — error codes and handling
- [Origin allowlist](origin-allowlist.md) — which pages may call which modules
- [API reference](https://projectflora.github.io/SlimBridge/android/) — the full `slimbridge` API
- [Android README](../../android/README.md) — annotations, origins and frames, delivery, and more