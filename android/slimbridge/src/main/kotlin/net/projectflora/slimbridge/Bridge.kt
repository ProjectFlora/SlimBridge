//
// The public API of the Android adapter: connects BridgeCore to a WebView.
//

package net.projectflora.slimbridge

import android.annotation.SuppressLint
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.webkit.WebView
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.ScriptHandler
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import java.time.Duration
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * The native side of SlimBridge for an Android [WebView].
 *
 * Register handlers, then attach the bridge to the web view before loading
 * the page, with the origins that may use it:
 *
 * ```kotlin
 * val bridge = Bridge()
 * bridge.register("math.add") { params ->
 *     // Safe casts, so that a missing or mistyped parameter answers -32602, not -32603.
 *     val a = (params["a"] as? JsonNumber)?.toIntOrNull()
 *     val b = (params["b"] as? JsonNumber)?.toIntOrNull()
 *     if (a == null || b == null) throw BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: a and b must be integers")
 *     JsonNumber.of(a + b)
 * }
 * bridge.setAllowedOrigins("math", AllowedOrigins.Origins(setOf("https://app.example")))
 * bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://app.example")))
 * bridge.attach(webView, setOf("https://app.example"))
 * webView.loadUrl("https://app.example/")
 * ```
 *
 * The page calls `SlimBridge.bridge.call("math.add", { a: 1, b: 2 })`.
 *
 * One bridge serves one web view, and is attached once. It injects the JS
 * shim (unless [Options.injectsShim] is `false`), runs the handshake in every
 * page, and answers the page's requests. Only pages whose origin matches the
 * rules given to [attach] get the shim and the channel, and only the main
 * frame is served: requests from subframes get -32000 (Origin not allowed).
 *
 * Access is denied by default: a module (the first segment of a method name)
 * is callable only from the origins on its allowlist
 * ([setAllowedOrigins]), and only from the main frame. Requests from other
 * origins and from any subframe get -32000 (Origin not allowed) and never
 * reach a handler. Delivery is closed by default too: [emit] and [call] reach
 * the page only while its origin is on the delivery allowlist
 * ([setDeliveryAllowedOrigins], spec section 12.1).
 *
 * Every method must be called on the main thread.
 */
public class Bridge(options: Options = Options.Builder().build()) {
    /**
     * Options for a [Bridge], made with a [Builder]:
     *
     * ```kotlin
     * val options = Bridge.Options.Builder()
     *     .setOnDiagnostic { Log.w("SlimBridge", it.toString()) }
     *     .build()
     * ```
     *
     * @property maxMessageSize the size limit in UTF-8 bytes, at least 1 MiB
     *   (the default, spec section 10). Use the same limit on the page's bridge.
     * @property injectsShim `true` (the default) injects the JS shim into
     *   every page the rules match. Set it to `false` for pages that bundle
     *   the `slimbridge` npm package.
     * @property onDiagnostic receives protocol problems, on the main thread.
     *   Nothing reported there reaches the page. A `RuntimeException` it
     *   throws is ignored, so that message handling always continues.
     */
    public class Options private constructor(
        public val maxMessageSize: Int,
        public val injectsShim: Boolean,
        public val onDiagnostic: ((Diagnostic) -> Unit)?,
    ) {
        /**
         * Builds [Options]. An option that is not set keeps its default.
         *
         * `Options` has no public constructor, because a new constructor
         * parameter would break apps compiled against an earlier version. A
         * new option adds a method here instead (#323).
         */
        public class Builder {
            private var maxMessageSize = DEFAULT_MAX_MESSAGE_SIZE
            private var injectsShim = true
            private var onDiagnostic: ((Diagnostic) -> Unit)? = null

            /**
             * Sets [Options.maxMessageSize].
             *
             * @throws IllegalArgumentException for a size under 1 MiB.
             */
            public fun setMaxMessageSize(maxMessageSize: Int): Builder {
                require(maxMessageSize >= DEFAULT_MAX_MESSAGE_SIZE) {
                    "maxMessageSize must be at least $DEFAULT_MAX_MESSAGE_SIZE bytes (spec section 10)"
                }
                this.maxMessageSize = maxMessageSize
                return this
            }

            /** Sets [Options.injectsShim]. */
            public fun setInjectsShim(injectsShim: Boolean): Builder {
                this.injectsShim = injectsShim
                return this
            }

            /** Sets [Options.onDiagnostic]. `null` (the default) reports nothing. */
            public fun setOnDiagnostic(onDiagnostic: ((Diagnostic) -> Unit)?): Builder {
                this.onDiagnostic = onDiagnostic
                return this
            }

            /** Returns the options set so far. Later changes to this builder do not affect them. */
            public fun build(): Options = Options(maxMessageSize, injectsShim, onDiagnostic)
        }
    }

    private enum class State { NEW, ATTACHED, DETACHED }

    private val injectsShim = options.injectsShim
    private val mainHandler = Handler(Looper.getMainLooper())

    // The call timeout runs on the main looper, like every other bridge
    // action, so a timeout settles the call on the thread that owns the core.
    private val callTimer = CallTimer { delayMillis, onTimeout ->
        val task = Runnable { onTimeout() }
        // The clock that the handler uses.
        val deadline = SystemClock.uptimeMillis() + delayMillis
        mainHandler.postDelayed(task, delayMillis)
        object : ScheduledCall {
            override fun cancel() = mainHandler.removeCallbacks(task)
            override fun isDue() = SystemClock.uptimeMillis() >= deadline
        }
    }

    // The page's messages are parsed on one thread of their own, in order, so
    // that a page cannot keep the main thread busy with parsing (spec section
    // 10.2). The thread ends when it has been idle for a while. The parser
    // recurses once per nesting level: 512 levels (spec section 10) overflow
    // the default stack of a thread, so it gets one the size of the main
    // thread's.
    private val parseExecutor = ThreadPoolExecutor(1, 1, 10, TimeUnit.SECONDS, LinkedBlockingQueue()) { task ->
        Thread(null, task, "slimbridge-parse", PARSE_STACK_BYTES)
    }.apply { allowCoreThreadTimeOut(true) }
    private val core = BridgeCore(
        options.maxMessageSize,
        options.onDiagnostic,
        { mainHandler.post(it) },
        callTimer,
        parseExecutor,
    )
    private var state = State.NEW
    private var webView: WebView? = null
    private var scriptHandler: ScriptHandler? = null

    /**
     * Registers the handler for a method name (`module.member`,
     * lowerCamelCase segments, at most 128 characters).
     *
     * The handler receives the request's `params` (an empty object when the
     * page sent none) and returns the result; return [JsonNull] for a method
     * that returns nothing. It starts on the main thread; move blocking work
     * off it (for example with `withContext(Dispatchers.IO)` in
     * kotlinx.coroutines). Throw a [BridgeError] to answer with that error
     * object; any other exception answers -32603 (Internal error) without
     * details and is reported to [Options.onDiagnostic].
     *
     * @throws BridgeRegistrationException for an invalid name, a name in the
     *   reserved `slimbridge` module, or a name that already has a handler.
     */
    public fun register(method: String, handler: suspend (params: JsonObject) -> JsonValue) {
        checkMainThread()
        core.register(method, handler)
    }

    /** Removes the handler for [method]. Later requests get -32601. Returns whether it had one. */
    public fun unregister(method: String): Boolean {
        checkMainThread()
        return core.unregister(method)
    }

    /**
     * Sends an event to the page (spec section 6).
     *
     * Fire and forget: this returns when the event is queued or handed to the
     * page's reply proxy, not when the page received it. An event made before
     * the page is known to be connected waits in the queue and is sent, in
     * order, once it is (spec sections 13.4 and 13.6). An event emitted after
     * [detach] is dropped silently: an intentional detach is not a protocol
     * problem.
     *
     * An event to a page whose origin is not on the delivery allowlist
     * ([setDeliveryAllowedOrigins], closed by default) is dropped and reported
     * to [Options.onDiagnostic] as
     * [Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED].
     *
     * @param event a valid, non-reserved event name (spec section 8), such as
     *   `network.statusChanged`.
     * @param data the payload. `null` omits the `data` member; [JsonNull] sends
     *   an explicit `null` (spec section 6).
     * @throws IllegalArgumentException when [event] is not a valid name, or is
     *   in the reserved `slimbridge` module.
     * @throws BridgeError with -32003 (Message too large) when the event is
     *   over the size limit or nests deeper than the depth limit (spec section
     *   10.1); the event is not sent, and the problem is reported to
     *   [Options.onDiagnostic] as [Diagnostic.Kind.EVENT_TOO_LARGE].
     */
    public fun emit(event: String, data: JsonValue? = null) {
        checkMainThread()
        core.emit(event, data)
    }

    /**
     * Runs a method the page registered (with `SlimBridge.bridge.handle`), and
     * returns its result (spec sections 4, 9.3, and 12).
     *
     * The request is sent when the page is known to be connected; a call made
     * before that waits in the queue and is sent, in order, once it is (spec
     * sections 13.4 and 13.6). Its timeout runs from when the call was
     * made, even while the request is still queued (spec section 9.3).
     *
     * @param method a valid, non-reserved method name (spec section 8).
     * @param params the `params` object, or `null` for none (spec section 4).
     * @param timeout how long to wait for the response. `null` uses the 30
     *   second default; [java.time.Duration.ZERO] disables the timeout.
     * @return the page's `result`, which may be [JsonNull].
     * @throws IllegalArgumentException when [method] is not a valid name, is in
     *   the reserved `slimbridge` module, or [timeout] is negative.
     * @throws BridgeError with -32003 (Message too large) when the request is
     *   over the size limit or nests too deep, with -32001 (Timeout) when the
     *   timeout ends, with the page's error object when it answers with one,
     *   and with -32004 (Not connected) when the page goes away or does not
     *   turn out to be connected, the request was not delivered, the page's
     *   origin is not on the delivery allowlist
     *   ([setDeliveryAllowedOrigins], closed by default), or the bridge is
     *   detached. A call the allowlist refuses is never sent, and is reported
     *   to [Options.onDiagnostic] as
     *   [Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED].
     *
     * Cancelling the calling coroutine does not settle the call: the platform
     * coroutine API available here offers no cancellable suspension, so the
     * call is settled by its [timeout], the page going away, or [detach]
     * instead. Bound the wait with [timeout] rather than with coroutine
     * cancellation.
     */
    public suspend fun call(method: String, params: JsonObject? = null, timeout: Duration? = null): JsonValue {
        checkMainThread()
        return core.call(method, params, timeout)
    }

    /**
     * Sets the origins that may call the methods of [module], the first
     * segment of their names (`math` for `math.add`). It replaces the
     * module's previous allowlist and applies to the next request.
     *
     * A module without an allowlist is not callable from any origin. Only the
     * main frame's origin is checked: requests from subframes are always
     * refused. The `slimbridge` module (the handshake) is not subject to
     * allowlists.
     *
     * @throws BridgeRegistrationException with
     *   [BridgeRegistrationException.Reason.INVALID_MODULE] when [module] is
     *   not one lowerCamelCase segment, with
     *   [BridgeRegistrationException.Reason.RESERVED_NAME] for `slimbridge`,
     *   or with [BridgeRegistrationException.Reason.INVALID_ORIGIN] when an
     *   entry of [allowed] is not an origin of the form `scheme://host` or
     *   `scheme://host:port`. The allowlist does not change then.
     */
    public fun setAllowedOrigins(module: String, allowed: AllowedOrigins) {
        checkMainThread()
        core.setAllowedOrigins(module, allowed)
    }

    /**
     * Removes the origin allowlist of [module]: no origin may call it anymore.
     * Returns whether the module had an allowlist.
     */
    public fun removeAllowedOrigins(module: String): Boolean {
        checkMainThread()
        return core.removeAllowedOrigins(module)
    }

    /**
     * Sets the origins of the pages that [emit] and [call] may deliver to
     * (spec section 12.1). It replaces the previous delivery allowlist and
     * applies to the next message sent, including messages already waiting
     * for the page's handshake.
     *
     * Delivery is closed by default: without a delivery allowlist, every event
     * is dropped and every call fails with -32004 (Not connected) once the
     * page has connected. The origin is that of the page in the main frame.
     * Pages with an opaque origin are allowed only by
     * [AllowedOrigins.AnyOrigin]. The handshake, and the responses to the
     * page's requests, are not subject to the allowlist.
     *
     * The origin rules of [attach] stay the outer limit: a page outside them
     * has no channel, so nothing reaches it whatever this allowlist says.
     *
     * @throws BridgeRegistrationException with
     *   [BridgeRegistrationException.Reason.INVALID_ORIGIN] when an entry of
     *   [allowed] is not an origin of the form `scheme://host` or
     *   `scheme://host:port`. The allowlist does not change then.
     */
    public fun setDeliveryAllowedOrigins(allowed: AllowedOrigins) {
        checkMainThread()
        core.setDeliveryAllowedOrigins(allowed)
    }

    /**
     * Removes the delivery allowlist: no event or call reaches the page
     * anymore, until [setDeliveryAllowedOrigins] sets one again. Returns
     * whether the bridge had a delivery allowlist.
     */
    public fun removeDeliveryAllowedOrigins(): Boolean {
        checkMainThread()
        return core.removeDeliveryAllowedOrigins()
    }

    /**
     * Attaches the bridge to [webView]: adds the `slimbridge` web message
     * listener and, unless [Options.injectsShim] is `false`, the JS shim as a
     * document-start script.
     *
     * Pages that start loading after this call get the shim. A page that is
     * already loaded does not: reload it, or attach before loading.
     *
     * @param allowedOriginRules the origins that may use the bridge, in the
     *   syntax of `WebViewCompat.addWebMessageListener`, such as
     *   `https://app.example` (a `*.` prefix on the host matches its
     *   subdomains).
     *   Pages from other origins get neither the shim nor the channel. Avoid
     *   `"*"`: it opens the bridge to any content the web view loads.
     * @throws WebViewNotSupportedException when the installed WebView lacks a
     *   required feature (see [isSupported]). Nothing is attached then.
     * @throws IllegalArgumentException when [allowedOriginRules] is empty or
     *   has an invalid rule, or when the web view already has a listener named
     *   `slimbridge` (another bridge). Nothing is attached then.
     * @throws IllegalStateException when the bridge was already attached.
     */
    // The features are checked at run time, before either call.
    @SuppressLint("RequiresFeature")
    public fun attach(webView: WebView, allowedOriginRules: Set<String>) {
        checkMainThread()
        check(state == State.NEW) { "A bridge is attached once; create a new bridge for another attach" }
        require(allowedOriginRules.isNotEmpty()) { "allowedOriginRules must name at least one origin" }
        val missing = missingFeatures()
        if (missing.isNotEmpty()) throw WebViewNotSupportedException(missing)
        val shim = if (injectsShim) Shim.load(webView.context) else null

        WebViewCompat.addWebMessageListener(webView, CHANNEL_NAME, allowedOriginRules, ::onMessage)
        try {
            scriptHandler = shim?.let { WebViewCompat.addDocumentStartJavaScript(webView, it, allowedOriginRules) }
        } catch (error: RuntimeException) {
            // Never half attached.
            WebViewCompat.removeWebMessageListener(webView, CHANNEL_NAME)
            throw error
        }
        core.setChannelOriginRules(allowedOriginRules)
        this.webView = webView
        state = State.ATTACHED
    }

    /**
     * Detaches the bridge: removes its web message listener and its shim
     * script from the web view. Pages that are already loaded keep their
     * shim, but their messages no longer reach the native side. A request
     * whose handler is still running gets no reply.
     *
     * A detached bridge cannot be attached again. Calling it twice, or before
     * [attach], is a no-op (a bridge detached before attaching cannot be
     * attached either).
     */
    @SuppressLint("RequiresFeature")
    public fun detach() {
        checkMainThread()
        if (state == State.DETACHED) return
        val webView = webView
        if (state == State.ATTACHED && webView != null) {
            WebViewCompat.removeWebMessageListener(webView, CHANNEL_NAME)
            scriptHandler?.remove()
        }
        state = State.DETACHED
        this.webView = null
        scriptHandler = null
        core.detach()
    }

    /**
     * Tells the bridge that a new main-frame page began: call it from your
     * `WebViewClient.onPageStarted`, which the platform calls once for each
     * main frame load.
     *
     * The previous page is then gone as far as the protocol is concerned
     * (spec section 13.6): its outstanding and queued calls are rejected with
     * -32004 (Not connected), and its queued events are dropped and reported
     * to [Options.onDiagnostic] as [Diagnostic.Kind.EVENT_DROPPED]. The page
     * that follows runs its own handshake. Messages the previous page sent
     * just before it went away are ignored, so they cannot disturb the page
     * that follows.
     *
     * The bridge otherwise learns of a new page only when it posts a message
     * on the channel: a navigation or reload to a page without one (an origin
     * outside the [attach] rules, a page that does not use the shim, an error
     * page) would leave the previous page's calls waiting for their timeout.
     * Hosts that do not call this method keep that behavior; the call's
     * `timeout` remains the backstop.
     *
     * Calling it before any page has posted, or after [detach], does nothing:
     * messages queued for the first page still wait for it.
     *
     * The platform does not document the order between a page's first message
     * and `onPageStarted`, so the page the call announces may have posted
     * already. To tell that page from the previous one, the call reads the
     * web view's current URL (`WebView.getUrl()`) and matches it against the
     * origin rules of [attach]: a page outside them gets neither the shim nor
     * the channel, so it never posts. The call then retires nothing when
     * retiring would cut off the page being announced: on its first call,
     * when two or more pages posted since the previous call, and when the
     * previous call announced a page outside the [attach] rules and a page
     * posted since - the posted page is the page this call announces, and it
     * keeps its channel.
     *
     * A page inside the rules that never posted (one without the shim, an
     * error page) stays ambiguous: the call cannot tell it from the page
     * being announced, and retires the page that posted. Calls made before
     * such a hook then fail with -32004 (Not connected), calls made after it
     * wait for their timeout, and the page's own messages stay unanswered
     * until the page reloads.
     *
     * In the normal order (the previous page posted since the previous call,
     * and the announced page has not posted yet), the call retires the
     * previous page.
     */
    public fun pageStarted() {
        checkMainThread()
        core.pageStarted(webView?.url)
    }

    /**
     * Conformance testing only (conformance/README.md, "Late attachment"):
     * attaches like [attach], then holds the ready signal, so the native side
     * answers nothing and sends no `slimbridge.ready` until
     * [sendReadyForConformance]. The channel only exists for pages that load
     * after this call, so the harness must call it before loading the runner
     * page. Not part of the public API.
     */
    internal fun attachForConformance(webView: WebView, allowedOriginRules: Set<String>) {
        attach(webView, allowedOriginRules)
        core.holdReady()
    }

    /**
     * Conformance testing only: releases the hold set by [attachForConformance]
     * and sends `slimbridge.ready` to the page once it has posted (an earlier
     * call before the page posts is remembered and takes effect on its first
     * message). Not part of the public API.
     */
    internal fun sendReadyForConformance() {
        checkMainThread()
        core.sendReady()
    }

    // Only called through the listener, which attach adds after checking the features.
    @SuppressLint("RequiresFeature")
    private fun onMessage(
        @Suppress("UNUSED_PARAMETER") view: WebView,
        message: WebMessageCompat,
        sourceOrigin: Uri,
        isMainFrame: Boolean,
        replyProxy: JavaScriptReplyProxy,
    ) {
        // An ArrayBuffer message is not a string, and is dropped as invalid.
        val text = if (message.type == WebMessageCompat.TYPE_STRING) message.data else null
        core.receive(text, isMainFrame, sourceOrigin.toString(), replyProxy) { replyProxy.postMessage(it) }
    }

    private fun checkMainThread() {
        check(Looper.myLooper() == Looper.getMainLooper()) { "Bridge methods must be called on the main thread" }
    }

    /** The protocol constants and the support check. */
    public companion object {
        /** The size limit every implementation accepts, and the default: 1 MiB (spec section 10). */
        public const val DEFAULT_MAX_MESSAGE_SIZE: Int = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE

        /** The name of the JS object the bridge injects (`window.slimbridge`), the channel the shim looks for. */
        public const val CHANNEL_NAME: String = "slimbridge"

        /** The stack size of the parse thread, in bytes: that of Android's main thread. */
        private const val PARSE_STACK_BYTES = 8L * 1024 * 1024

        /** The WebView features the bridge needs (android/README.md, "Required WebView features"). */
        private val REQUIRED_FEATURES = listOf(WebViewFeature.WEB_MESSAGE_LISTENER, WebViewFeature.DOCUMENT_START_SCRIPT)

        /** The protocol versions this package supports (spec section 13.2). */
        @JvmStatic
        public val protocolVersions: List<Int> = ProtocolRules.SUPPORTED_VERSIONS

        /**
         * Whether the installed WebView has every feature the bridge needs
         * (`WEB_MESSAGE_LISTENER` and `DOCUMENT_START_SCRIPT`). When it is
         * `false`, [attach] throws [WebViewNotSupportedException]; choose a
         * fallback, such as a page without native features or a prompt to
         * update the Android System WebView.
         */
        @JvmStatic
        public fun isSupported(): Boolean = missingFeatures().isEmpty()

        private fun missingFeatures(): List<String> = REQUIRED_FEATURES.filterNot { WebViewFeature.isFeatureSupported(it) }
    }
}

/**
 * The installed WebView lacks a feature the bridge needs, so [Bridge.attach]
 * attached nothing. Check [Bridge.isSupported] first to choose a fallback.
 *
 * The bridge never falls back to `addJavascriptInterface` or
 * `evaluateJavascript`: they do not tell the native side which origin sent a
 * message, so the origin rules could not be enforced.
 *
 * @property missingFeatures the missing `WebViewFeature` names.
 */
public class WebViewNotSupportedException internal constructor(
    public val missingFeatures: List<String>,
) : UnsupportedOperationException(
    "The installed WebView lacks ${missingFeatures.joinToString()}; update the Android System WebView",
)
