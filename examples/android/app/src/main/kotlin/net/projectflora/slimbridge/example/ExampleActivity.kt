package net.projectflora.slimbridge.example

import android.app.Activity
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.webkit.WebViewAssetLoader
import java.time.Duration
import net.projectflora.slimbridge.AllowedOrigins
import net.projectflora.slimbridge.Bridge
import net.projectflora.slimbridge.BridgeError
import net.projectflora.slimbridge.ErrorCode
import net.projectflora.slimbridge.JsonNumber
import net.projectflora.slimbridge.JsonObject
import net.projectflora.slimbridge.JsonString
import net.projectflora.slimbridge.JsonValue
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/**
 * The SlimBridge example: one activity with a WebView, showing a call from
 * the page (demo.add, demo.status), an event from the app (demo.tick), and a
 * call the app makes to a method the page registered (page.getState).
 *
 * The demo page is served from the app's assets through WebViewAssetLoader,
 * at https://appassets.androidplatform.net, so the page has a real origin for
 * the allowlists and the app needs no network (no INTERNET permission).
 */
class ExampleActivity : Activity() {

    private lateinit var bridge: Bridge
    private lateinit var logView: TextView
    private var tickCount = 0

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val webView = WebView(this)
        webView.settings.javaScriptEnabled = true
        logView = TextView(this).apply {
            text = ""
            setPadding(16, 8, 16, 8)
        }
        val emitButton = Button(this).apply {
            text = "Emit demo.tick"
            setOnClickListener {
                tickCount += 1
                // Fire and forget: returns when the event is queued or handed
                // to the page, not when the page received it.
                bridge.emit("demo.tick", JsonObject("count" to JsonNumber.of(tickCount)))
                log("App emitted demo.tick #$tickCount")
            }
        }
        val callButton = Button(this).apply {
            text = "Call page.getState"
            setOnClickListener { callPageState() }
        }

        val buttons = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(emitButton)
            addView(callButton)
        }
        val buttonsParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        buttons.layoutParams = buttonsParams
        val webViewParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        webView.layoutParams = webViewParams

        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(buttons)
            addView(webView)
            addView(logView)
        })

        if (!Bridge.isSupported()) {
            // The installed WebView is too old: show a fallback instead.
            logView.text = "This device's WebView does not support SlimBridge " +
                "(Chromium 101 or later is required). Update Android System WebView."
            emitButton.isEnabled = false
            callButton.isEnabled = false
            return
        }

        bridge = Bridge(
            Bridge.Options.Builder()
                .setOnDiagnostic { diagnostic ->
                    // Nothing reported here reaches the page; show it in the log.
                    log("Diagnostic: ${diagnostic.kind} - ${diagnostic.message}")
                }
                .build(),
        )

        // Methods the page calls. "demo" allows this app's page origin below;
        // a module without an allowlist is closed to every origin.
        bridge.register("demo.add") { params ->
            val a = (params["a"] as? JsonNumber)?.toIntOrNull()
            val b = (params["b"] as? JsonNumber)?.toIntOrNull()
            if (a == null || b == null) {
                throw BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: a and b must be integers")
            }
            // Widen before adding: two validated Ints can still overflow Int,
            // and every such sum fits the JavaScript safe-integer range.
            JsonNumber.of(a.toLong() + b.toLong())
        }
        bridge.register("demo.status") {
            JsonObject("model" to JsonString(Build.MODEL))
        }
        bridge.setAllowedOrigins("demo", AllowedOrigins.Origins(setOf(PAGE_ORIGIN)))
        // Delivery is closed by default too: without this, demo.tick events and
        // the page.getState call would not reach the page.
        bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(PAGE_ORIGIN)))

        // Serve the bundled demo page. The default domain of WebViewAssetLoader
        // gives the page the origin https://appassets.androidplatform.net.
        val assetLoader = WebViewAssetLoader.Builder()
            .addPathHandler("/assets/", WebViewAssetLoader.AssetsPathHandler(this))
            .build()
        webView.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(
                view: WebView,
                request: WebResourceRequest,
            ): WebResourceResponse? = assetLoader.shouldInterceptRequest(request.url)
        }

        // Attach before loading the page: pages that start loading after the
        // call get the shim and the message channel.
        bridge.attach(webView, setOf(PAGE_ORIGIN))
        webView.loadUrl("$PAGE_ORIGIN/assets/web/index.html")
    }

    /**
     * Runs the page's page.getState handler with Bridge.call.
     *
     * call is suspend and main-thread-only, and the app has no coroutine
     * dependency: the call starts as a coroutine on this (main) thread, and
     * resumeWith delivers the result here.
     */
    private fun callPageState() {
        suspend { bridge.call("page.getState", timeout = Duration.ofSeconds(5)) }
            .startCoroutine(object : Continuation<JsonValue> {
                override val context = EmptyCoroutineContext
                override fun resumeWith(result: Result<JsonValue>) {
                    result.onSuccess { value ->
                        log("page.getState answered: ${value.toJsonText()}")
                    }.onFailure { error ->
                        val detail = if (error is BridgeError) {
                            "error ${error.code}: ${error.message}"
                        } else {
                            error.toString()
                        }
                        log("page.getState failed: $detail")
                    }
                }
            })
    }

    private fun log(message: String) {
        logView.text = "${logView.text}\n$message".trimStart()
    }

    override fun onDestroy() {
        if (::bridge.isInitialized) {
            bridge.detach()
        }
        super.onDestroy()
    }

    private companion object {
        /** The origin WebViewAssetLoader serves the demo page at. */
        const val PAGE_ORIGIN = "https://appassets.androidplatform.net"
    }
}
