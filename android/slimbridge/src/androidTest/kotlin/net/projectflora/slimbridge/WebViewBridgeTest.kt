package net.projectflora.slimbridge

import android.annotation.SuppressLint
import android.graphics.Bitmap
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import java.time.Duration
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/**
 * The bridge in a real WebView: the injected shim connects, and the page's
 * calls reach the handlers. Pages are served from the test APK's assets
 * through `WebViewAssetLoader`, so the test needs no network.
 */
@RunWith(AndroidJUnit4::class)
class WebViewBridgeTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context = instrumentation.targetContext
    private val results = LinkedBlockingQueue<String>()
    private val diagnostics = LinkedBlockingQueue<Diagnostic>()
    private lateinit var webView: WebView
    private lateinit var bridge: Bridge

    @Before
    fun setUp() {
        assumeTrue("The installed WebView lacks a required feature", Bridge.isSupported())
    }

    @After
    fun tearDown() {
        if (!::webView.isInitialized) return
        instrumentation.runOnMainSync {
            bridge.detach()
            webView.destroy()
        }
    }

    /**
     * Creates the web view and the bridge, attaches it, and loads [path] from
     * [domain]. [allowedModules] names the modules whose origin allowlist is
     * set to the page's origin; a module left out is not callable from any
     * origin, so its requests get -32000. [deniedModules] names modules whose
     * allowlist is set to an origin the page does not have: their requests also
     * get -32000, although the page is admitted by the platform rules.
     * [allowsDelivery] puts the page's origin on the delivery allowlist;
     * `false` leaves delivery closed, as it is by default.
     * [injectsShim] mirrors `Bridge.Options.injectsShim`: `false` leaves the
     * page without the shim, so it can talk the protocol itself.
     * [notifyPageStart] mirrors the host integration the README documents: the
     * test host calls [Bridge.pageStarted] from `WebViewClient.onPageStarted`
     * for every main-frame document. [announcedPage] is called with the URL
     * `onPageStarted` announces, for a test that checks what the web view's
     * state is at that point.
     */
    @SuppressLint("SetJavaScriptEnabled", "RequiresFeature")
    private fun load(
        path: String,
        domain: String = ALLOWED_DOMAIN,
        allowedModules: Set<String> = setOf("math", "app"),
        deniedModules: Set<String> = emptySet(),
        allowsDelivery: Boolean = true,
        injectsShim: Boolean = true,
        notifyPageStart: Boolean = false,
        announcedPage: ((String?) -> Unit)? = null,
    ) {
        instrumentation.runOnMainSync {
            webView = WebView(context)
            webView.settings.javaScriptEnabled = true
            val loader = WebViewAssetLoader.Builder()
                .setDomain(domain)
                .addPathHandler("/assets/", WebViewAssetLoader.AssetsPathHandler(context))
                .build()
            // A second loader serves [OTHER_DOMAIN]'s pages from the same
            // assets, so a test can navigate this web view from an allowed page
            // to a page whose origin is outside the rules. The main loader goes
            // first, so a page loaded from the disallowed domain itself is
            // served exactly as before.
            val otherLoader = WebViewAssetLoader.Builder()
                .setDomain(OTHER_DOMAIN)
                .addPathHandler("/assets/", WebViewAssetLoader.AssetsPathHandler(context))
                .build()
            webView.webViewClient = object : WebViewClient() {
                override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
                    loader.shouldInterceptRequest(request.url) ?: otherLoader.shouldInterceptRequest(request.url)

                // onPageStarted is called once for each main frame load, so
                // no frame check is needed (its own Javadoc).
                override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                    super.onPageStarted(view, url, favicon)
                    if (notifyPageStart) bridge.pageStarted()
                    announcedPage?.invoke(url)
                }
            }
            WebViewCompat.addWebMessageListener(webView, "testResults", setOf("*")) { _, message, _, _, _ ->
                results.add(message.data ?: "")
            }
            bridge = Bridge(
                Bridge.Options.Builder()
                    .setInjectsShim(injectsShim)
                    .setOnDiagnostic { diagnostics.add(it) }
                    .build(),
            )
            bridge.register("math.add") { params ->
                val a = (params["a"] as JsonNumber).toIntOrNull()!!
                val b = (params["b"] as JsonNumber).toIntOrNull()!!
                JsonNumber.of(a + b)
            }
            bridge.register("app.echo") { params -> params["text"] ?: JsonNull }
            bridge.register("app.fail") {
                throw BridgeError(1001, "Camera permission denied", JsonObject("permission" to JsonString("camera")))
            }
            bridge.register("app.crash") { throw IllegalStateException("secret detail") }
            // A module without an allowlist is not callable from any origin, so
            // the tests allow the page's origin for the modules they use. A
            // denied module's allowlist names an origin the page does not have.
            val allowed = AllowedOrigins.Origins(setOf("https://$ALLOWED_DOMAIN"))
            val denied = AllowedOrigins.Origins(setOf("https://$OTHER_DOMAIN"))
            for (module in allowedModules) {
                bridge.setAllowedOrigins(module, allowed)
            }
            for (module in deniedModules) {
                bridge.setAllowedOrigins(module, denied)
            }
            if (allowsDelivery) bridge.setDeliveryAllowedOrigins(allowed)
            bridge.attach(webView, setOf("https://$ALLOWED_DOMAIN"))
            webView.loadUrl("https://$domain/assets/web/$path")
        }
    }

    private fun nextResult(): JsonObject {
        val text = results.poll(30, TimeUnit.SECONDS)
        assertNotNull("The page did not report", text)
        return JsonValue.parse(text!!) as JsonObject
    }

    /**
     * Calls a method the page registered with `bridge.handle` from the native
     * side, on the main thread, and returns its result. Fails the test if the
     * call does not settle within the timeout.
     */
    private fun callPageMethod(method: String, params: JsonObject): JsonValue {
        val settled = LinkedBlockingQueue<Result<JsonValue>>()
        instrumentation.runOnMainSync {
            suspend { bridge.call(method, params) }
                .startCoroutine(object : Continuation<JsonValue> {
                    override val context = EmptyCoroutineContext
                    override fun resumeWith(result: Result<JsonValue>) {
                        settled.add(result)
                    }
                })
        }
        val outcome = settled.poll(30, TimeUnit.SECONDS)
        assertNotNull("The call did not settle", outcome)
        return outcome!!.getOrThrow()
    }

    @Test
    fun pageCallsReachTheHandlers() {
        load("index.html")
        val report = nextResult()
        assertEquals(JsonBool.TRUE, report["connected"])
        assertEquals(JsonObject("result" to JsonNumber("3")), report["add"])
        assertEquals(
            JsonObject("result" to JsonString("quote \" backslash \\ newline \n 日本語 😀")),
            report["echo"],
        )
        assertEquals(
            JsonObject(
                "code" to JsonNumber("1001"),
                "message" to JsonString("Camera permission denied"),
                "data" to JsonObject("permission" to JsonString("camera")),
            ),
            report["fail"],
        )
        val crash = report["crash"] as JsonObject
        assertEquals(JsonNumber.of(ErrorCode.INTERNAL_ERROR), crash["code"])
        assertEquals(JsonString("Internal error"), crash["message"])
        val missing = report["missing"] as JsonObject
        assertEquals(JsonNumber.of(ErrorCode.METHOD_NOT_FOUND), missing["code"])
        assertEquals(JsonString("Method not found: app.missing"), missing["message"])
        assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.HANDLER_ERROR })
    }

    @Test
    fun nativeEventsAndCallsReachThePage() {
        load("native.html")
        // The page connected, registered its handler, and listens for events.
        val ready = nextResult()
        assertEquals(JsonBool.TRUE, ready["connected"])
        // An event from the app reaches the page's listener, payload unchanged.
        val text = "quote \" backslash \\ newline \n 日本語 😀"
        instrumentation.runOnMainSync {
            bridge.emit("app.tick", JsonObject("text" to JsonString(text)))
        }
        val tick = nextResult()
        assertEquals(JsonString(text), (tick["tick"] as JsonObject)["text"])
        // A call from the app runs the page's handler and returns its result.
        // The payload carries the same tricky text as the event, so an escaping
        // regression in the request or its echoed response fails this test.
        val settled = LinkedBlockingQueue<Result<JsonValue>>()
        instrumentation.runOnMainSync {
            suspend { bridge.call("page.echo", JsonObject("text" to JsonString(text))) }
                .startCoroutine(object : Continuation<JsonValue> {
                    override val context = EmptyCoroutineContext
                    override fun resumeWith(result: Result<JsonValue>) {
                        settled.add(result)
                    }
                })
        }
        val outcome = settled.poll(30, TimeUnit.SECONDS)
        assertNotNull("The call did not settle", outcome)
        assertEquals(JsonObject("echoed" to JsonString(text)), outcome!!.getOrThrow())
    }

    @Test
    fun deliveryIsClosedUntilThePagesOriginIsAllowed() {
        // The page matches the attach rules and connects, but nothing the app
        // sends reaches it until its origin is on the delivery allowlist.
        load("native.html", allowsDelivery = false)
        assertEquals(JsonBool.TRUE, nextResult()["connected"])
        val text = JsonObject("text" to JsonString("refused"))
        instrumentation.runOnMainSync { bridge.emit("app.tick", text) }
        val error = assertThrows(BridgeError::class.java) { callPageMethod("page.echo", text) }
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
        assertEquals(
            List(2) { Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED },
            diagnostics.map { it.kind },
        )
        // The origin the platform reports for the page matches the entry. The
        // first event the page reports is the one sent after this change.
        instrumentation.runOnMainSync {
            bridge.setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf("https://$ALLOWED_DOMAIN")))
            bridge.emit("app.tick", JsonObject("text" to JsonString("allowed")))
        }
        assertEquals(JsonString("allowed"), (nextResult()["tick"] as JsonObject)["text"])
        val echoed = callPageMethod("page.echo", JsonObject("text" to JsonString("allowed")))
        assertEquals(JsonObject("echoed" to JsonString("allowed")), echoed)
    }

    @Test
    fun pagesFromOtherOriginsGetNoShimAndNoChannel() {
        load("index.html", domain = OTHER_DOMAIN)
        val report = nextResult()
        assertEquals(JsonBool.FALSE, report["shim"])
        assertEquals(JsonString("undefined"), report["channel"])
    }

    @Test
    fun aReloadGivesTheNewPageItsOwnHandshake() {
        // The reloaded page is a new JavaScript context: it must run its own
        // handshake, and its calls must reach the handlers like the first
        // page's did.
        load("index.html")
        val first = nextResult()
        assertEquals(JsonBool.TRUE, first["connected"])
        instrumentation.runOnMainSync { webView.reload() }
        val second = nextResult()
        assertEquals(JsonBool.TRUE, second["connected"])
        assertEquals(JsonObject("result" to JsonNumber("3")), second["add"])
        assertEquals(
            JsonObject("result" to JsonString("quote \" backslash \\ newline \n 日本語 😀")),
            second["echo"],
        )
    }

    @Test
    fun navigationBetweenAllowedPagesKeepsTheBridgeWorking() {
        // Navigating to another page of an allowed origin makes a new context
        // too: the second page completes its own handshake, and its own call
        // values prove the report is the new page's, not the first's.
        load("index.html")
        assertEquals(JsonBool.TRUE, nextResult()["connected"])
        instrumentation.runOnMainSync {
            webView.loadUrl("https://$ALLOWED_DOMAIN/assets/web/nav-target.html")
        }
        val second = nextResult()
        assertEquals(JsonBool.TRUE, second["connected"])
        assertEquals(JsonObject("result" to JsonNumber("6")), second["add"])
        assertEquals(JsonObject("result" to JsonString("second page")), second["echo"])
    }

    @Test
    fun navigationToADisallowedOriginGetsNoShimAndNoChannel() {
        // From an allowed page, navigate the same web view to an origin outside
        // the rules: that page gets neither the shim nor the channel, whatever
        // the first page had.
        load("index.html")
        assertEquals(JsonBool.TRUE, nextResult()["connected"])
        instrumentation.runOnMainSync {
            webView.loadUrl("https://$OTHER_DOMAIN/assets/web/index.html")
        }
        val second = nextResult()
        assertEquals(JsonBool.FALSE, second["shim"])
        assertEquals(JsonString("undefined"), second["channel"])
    }

    @Test
    fun aCallSettlesWhenThePageNavigatesAwayWithoutASuccessorOnTheChannel() {
        // The handshake-gate fixture completes its handshake and never answers
        // a call from the native side, and the page it navigates to has no
        // bridge channel: nothing else can settle the call. With the hook
        // wired in the test host, the navigation makes the bridge treat the
        // first page as gone, so the outstanding call settles with -32004
        // (spec §13.6) instead of waiting for a timeout that Duration.ZERO
        // does not have.
        load("handshake-gate.html", injectsShim = false, notifyPageStart = true)
        assertEquals(JsonObject("version" to JsonNumber("1")), nextResult()["hello"])
        val settled = LinkedBlockingQueue<Result<JsonValue>>()
        instrumentation.runOnMainSync {
            suspend { bridge.call("page.echo", timeout = Duration.ZERO) }
                .startCoroutine(object : Continuation<JsonValue> {
                    override val context = EmptyCoroutineContext
                    override fun resumeWith(result: Result<JsonValue>) {
                        settled.add(result)
                    }
                })
        }
        instrumentation.runOnMainSync {
            webView.loadUrl("https://$OTHER_DOMAIN/assets/web/index.html")
        }
        val outcome = settled.poll(30, TimeUnit.SECONDS)
        assertNotNull("The call did not settle", outcome)
        val error = outcome!!.exceptionOrNull() as BridgeError
        assertEquals(ErrorCode.NOT_CONNECTED, error.code)
    }

    @Test
    fun navigationAndReloadWithTheHookKeepTheBridgeWorking() {
        // The host wires the hook for every main-frame load, as the README
        // documents: each page - the first, the navigated-to, and the reloaded
        // one - connects, its own calls reach the handlers, and it answers a
        // call from the native side, so both directions of the channel are
        // verified for every page. Its own hook call does not retire it. The
        // order of a page's first message and onPageStarted is the platform's;
        // the JVM tests cover the order where the message comes first.
        load("index.html", notifyPageStart = true)
        val first = nextResult()
        assertEquals(JsonBool.TRUE, first["connected"])
        assertEquals(JsonObject("result" to JsonNumber("3")), first["add"])
        assertEquals(
            JsonObject("echoed" to JsonString("first page")),
            callPageMethod("page.echo", JsonObject("text" to JsonString("first page"))),
        )
        instrumentation.runOnMainSync {
            webView.loadUrl("https://$ALLOWED_DOMAIN/assets/web/nav-target.html")
        }
        val second = nextResult()
        assertEquals(JsonBool.TRUE, second["connected"])
        assertEquals(JsonObject("result" to JsonNumber("6")), second["add"])
        assertEquals(JsonObject("result" to JsonString("second page")), second["echo"])
        assertEquals(
            JsonObject("echoed" to JsonString("navigated page")),
            callPageMethod("page.echo", JsonObject("text" to JsonString("navigated page"))),
        )
        instrumentation.runOnMainSync { webView.reload() }
        val third = nextResult()
        assertEquals(JsonBool.TRUE, third["connected"])
        assertEquals(JsonObject("result" to JsonNumber("6")), third["add"])
        assertEquals(JsonObject("result" to JsonString("second page")), third["echo"])
        assertEquals(
            JsonObject("echoed" to JsonString("reloaded page")),
            callPageMethod("page.echo", JsonObject("text" to JsonString("reloaded page"))),
        )
    }

    @Test
    fun webViewUrlAtPageStartIsTheAnnouncedPageUrl() {
        // Bridge.pageStarted reads the web view's URL to tell whether the page
        // it announces can use the channel. This test verifies that at
        // onPageStarted the web view's URL is the URL of the page being
        // announced - not the previous page's - for the first load and for a
        // navigation, so the hook sees the announced page's origin.
        val seen = LinkedBlockingQueue<Pair<String?, String?>>()
        load(
            "index.html",
            notifyPageStart = true,
            announcedPage = { url -> seen.add(url to webView.url) },
        )
        assertEquals(JsonBool.TRUE, nextResult()["connected"])
        instrumentation.runOnMainSync {
            webView.loadUrl("https://$ALLOWED_DOMAIN/assets/web/nav-target.html")
        }
        assertEquals(JsonBool.TRUE, nextResult()["connected"])
        val first = seen.poll(30, TimeUnit.SECONDS)
        val second = seen.poll(30, TimeUnit.SECONDS)
        assertNotNull("No onPageStarted for the first page", first)
        assertNotNull("No onPageStarted for the second page", second)
        assertEquals("https://$ALLOWED_DOMAIN/assets/web/index.html", first!!.first)
        assertEquals(first.first, first.second)
        assertEquals("https://$ALLOWED_DOMAIN/assets/web/nav-target.html", second!!.first)
        assertEquals(second.first, second.second)
    }

    @Test
    fun aReloadedDocumentStartsWithAnIncompleteHandshake() {
        // The handshake-gate fixture carries no shim and controls when hello
        // goes out: its first call must be refused with -32004, and the same
        // call must succeed right after hello. After a reload the new document
        // must start the same way: if the adapter reused the first document's
        // negotiated state, the reloaded document's first call would succeed
        // instead of being refused, which the tests above cannot tell apart.
        load("handshake-gate.html", injectsShim = false)
        val first = nextResult()
        assertEquals(JsonNumber.of(ErrorCode.NOT_CONNECTED), (first["beforeHello"] as JsonObject)["code"])
        assertEquals(JsonObject("version" to JsonNumber("1")), first["hello"])
        assertEquals(JsonNumber("3"), first["afterHello"])
        instrumentation.runOnMainSync { webView.reload() }
        val second = nextResult()
        assertEquals(JsonNumber.of(ErrorCode.NOT_CONNECTED), (second["beforeHello"] as JsonObject)["code"])
        assertEquals(JsonObject("version" to JsonNumber("1")), second["hello"])
        assertEquals(JsonNumber("3"), second["afterHello"])
    }

    @Test
    fun modulesWithoutAnAllowlistRefuseThePage() {
        // The page's origin matches the platform rules, so its messages reach
        // the bridge, but the `app` module has no allowlist: its requests get
        // -32000 while the allowed `math` module still works.
        load("index.html", allowedModules = setOf("math"))
        val report = nextResult()
        assertEquals(JsonBool.TRUE, report["connected"])
        assertEquals(JsonObject("result" to JsonNumber("3")), report["add"])
        // The page's app.* calls all carry the -32000 error, whatever the
        // platform reports the origin as: the check comes before the method
        // lookup, so even the unregistered app.missing is refused.
        for (name in listOf("echo", "fail", "crash", "missing")) {
            val entry = report[name] as JsonObject
            assertEquals("$name should be refused", JsonNumber.of(ErrorCode.ORIGIN_NOT_ALLOWED), entry["code"])
        }
        assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.ORIGIN_NOT_ALLOWED })
    }

    @Test
    fun modulesWhoseAllowlistExcludesThePageRefuseIt() {
        // The page is admitted by the platform rules, but the `app` module's
        // allowlist names a different origin: its requests get -32000 while the
        // allowed `math` module still works.
        load("index.html", allowedModules = setOf("math"), deniedModules = setOf("app"))
        val report = nextResult()
        assertEquals(JsonBool.TRUE, report["connected"])
        assertEquals(JsonObject("result" to JsonNumber("3")), report["add"])
        for (name in listOf("echo", "fail", "crash", "missing")) {
            val entry = report[name] as JsonObject
            assertEquals("$name should be refused", JsonNumber.of(ErrorCode.ORIGIN_NOT_ALLOWED), entry["code"])
        }
        assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.ORIGIN_NOT_ALLOWED })
    }

    // Redirects (issue #319): the origin is that of the document the redirect
    // ends at, never that of the URL the navigation started with, as the
    // Windows tests of #57 pin. WebView does not follow a redirect response
    // returned from `shouldInterceptRequest`, so the pages are served over
    // real HTTP by `LocalServer`.

    /**
     * The page of the redirect tests: it connects, calls `math.add`, handles
     * `page.echo`, listens for `app.tick`, and reports the outcome and its own
     * origin through `testResults`, like the asset pages do.
     */
    private val redirectPage = """
        <!doctype html>
        <meta charset="utf-8">
        <title>SlimBridge redirect test</title>
        <script>
          (async () => {
            const report = (value) => window.testResults.postMessage(JSON.stringify(value));
            if (typeof SlimBridge === 'undefined') {
              report({ shim: false, channel: typeof window.slimbridge });
              return;
            }
            const bridge = SlimBridge.bridge;
            try {
              await bridge.whenConnected();
            } catch (error) {
              report({ shim: true, connected: false, code: error.code, message: error.message });
              return;
            }
            bridge.handle('page.echo', (params) => ({ echoed: params['text'] }));
            bridge.on('app.tick', (data) => { report({ tick: data }); });
            let add;
            try {
              add = { result: await bridge.call('math.add', { a: 1, b: 2 }) };
            } catch (error) {
              add = { code: error.code, message: error.message };
            }
            report({ shim: true, connected: true, add, origin: location.origin });
          })();
        </script>
    """.trimIndent()

    /** Bumped by every `math.add` the handler runs: the refused redirect must
     *  never reach the handler. */
    private val mathAddCalls = java.util.concurrent.atomic.AtomicInteger()

    /**
     * Sets up the web view and the bridge for the redirect tests, and loads
     * [startUrl] from the local servers. Both server origins are channel
     * rules, so the document a redirect ends at has the shim and the channel
     * whatever the start URL was; the module and delivery allowlists name
     * [allowedOrigin] only, so the adapter-level allowlist is what refuses or
     * serves the page — the Windows redirect scenario (WebView2 has no
     * platform origin gate).
     */
    @SuppressLint("SetJavaScriptEnabled", "RequiresFeature")
    private fun loadRedirect(startUrl: String, allowedOrigin: String, otherOrigin: String) {
        instrumentation.runOnMainSync {
            webView = WebView(context)
            webView.settings.javaScriptEnabled = true
            WebViewCompat.addWebMessageListener(webView, "testResults", setOf("*")) { _, message, _, _, _ ->
                results.add(message.data ?: "")
            }
            bridge = Bridge(
                Bridge.Options.Builder()
                    .setOnDiagnostic { diagnostics.add(it) }
                    .build(),
            )
            bridge.register("math.add") { params ->
                mathAddCalls.incrementAndGet()
                val a = (params["a"] as JsonNumber).toIntOrNull()!!
                val b = (params["b"] as JsonNumber).toIntOrNull()!!
                JsonNumber.of(a + b)
            }
            bridge.register("app.echo") { params -> params["text"] ?: JsonNull }
            val allowed = AllowedOrigins.Origins(setOf(allowedOrigin))
            bridge.setAllowedOrigins("math", allowed)
            bridge.setDeliveryAllowedOrigins(allowed)
            bridge.attach(webView, setOf(allowedOrigin, otherOrigin))
            webView.loadUrl(startUrl)
        }
    }

    @Test
    fun aRedirectFromAnAllowedOriginDoesNotLendItsOrigin() {
        // The navigation starts at the allowed origin and ends at the other
        // one: the document's origin is the other server's, so its requests
        // are refused and delivery does not reach it, like the Windows test.
        val other = LocalServer(mapOf("/plain.html" to LocalServer.Page(body = redirectPage)))
        val allowed = LocalServer(mapOf("/redirect" to LocalServer.Page(status = 302, location = "${other.origin}/plain.html")))
        try {
            loadRedirect("${allowed.origin}/redirect", allowed.origin, other.origin)
            val report = nextResult()
            assertEquals(JsonBool.TRUE, report["connected"])
            // The document's origin is the redirect target's, not the start
            // URL's: the module allowlist names the allowed origin only, so
            // the call is refused.
            assertEquals(JsonString(other.origin), report["origin"])
            val add = report["add"] as JsonObject
            assertEquals("the call should be refused", JsonNumber.of(ErrorCode.ORIGIN_NOT_ALLOWED), add["code"])
            assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.ORIGIN_NOT_ALLOWED })
            // Nor does delivery reach the document: the event is dropped.
            instrumentation.runOnMainSync {
                bridge.emit("app.tick", JsonObject("text" to JsonString("refused")))
            }
            assertNull("The event should not be delivered", results.poll(1, TimeUnit.SECONDS))
            // The call to the page fails with -32004 instead of reaching it.
            val error = assertThrows(BridgeError::class.java) {
                callPageMethod("page.echo", JsonObject("text" to JsonString("refused")))
            }
            assertEquals(ErrorCode.NOT_CONNECTED, error.code)
            assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED })
            // The handler was never invoked.
            assertEquals(0, mathAddCalls.get())
        } finally {
            allowed.close()
            other.close()
        }
    }

    @Test
    fun aRedirectToAnAllowedOriginIsServed() {
        // The navigation starts outside the allowlist and ends at the allowed
        // origin: the document is served, like the Windows test.
        val allowed = LocalServer(mapOf("/plain.html" to LocalServer.Page(body = redirectPage)))
        val other = LocalServer(mapOf("/redirect" to LocalServer.Page(status = 302, location = "${allowed.origin}/plain.html")))
        try {
            loadRedirect("${other.origin}/redirect", allowed.origin, other.origin)
            val report = nextResult()
            assertEquals(JsonBool.TRUE, report["connected"])
            assertEquals(JsonString(allowed.origin), report["origin"])
            assertEquals(JsonObject("result" to JsonNumber("3")), report["add"])
            // Delivery reaches the document too.
            instrumentation.runOnMainSync {
                bridge.emit("app.tick", JsonObject("text" to JsonString("served")))
            }
            val tick = nextResult()
            assertEquals(JsonString("served"), (tick["tick"] as JsonObject)["text"])
            assertEquals(
                JsonObject("echoed" to JsonString("served")),
                callPageMethod("page.echo", JsonObject("text" to JsonString("served"))),
            )
            assertEquals(1, mathAddCalls.get())
        } finally {
            allowed.close()
            other.close()
        }
    }

    @Test
    fun subframesAreRefused() {
        load("frame-host.html")
        val report = nextResult()
        assertEquals(JsonBool.TRUE, report["frame"])
        assertEquals(JsonBool.TRUE, report["shim"])
        assertEquals(JsonBool.FALSE, report["connected"])
        assertEquals(JsonString("unavailable"), report["state"])
        assertTrue(diagnostics.any { it.kind == Diagnostic.Kind.NOT_MAIN_FRAME })
    }

    @Test
    fun aBridgeIsAttachedOnce() {
        instrumentation.runOnMainSync {
            webView = WebView(context)
            bridge = Bridge()
            assertThrows(IllegalArgumentException::class.java) { bridge.attach(webView, emptySet()) }
            bridge.attach(webView, setOf("https://$ALLOWED_DOMAIN"))
            assertThrows(IllegalStateException::class.java) { bridge.attach(webView, setOf("https://$ALLOWED_DOMAIN")) }
            // A second bridge cannot take the same channel name.
            val second = Bridge()
            assertThrows(IllegalArgumentException::class.java) { second.attach(webView, setOf("https://$ALLOWED_DOMAIN")) }
            bridge.detach()
            assertThrows(IllegalStateException::class.java) { bridge.attach(webView, setOf("https://$ALLOWED_DOMAIN")) }
            // Once detached, the channel name is free again.
            val third = Bridge()
            third.attach(webView, setOf("https://$ALLOWED_DOMAIN"))
            third.detach()
        }
    }

    @Test
    fun methodsRequireTheMainThread() {
        val bridge = instrumentation.runOnMainSyncReturning { Bridge() }
        assertThrows(IllegalStateException::class.java) { bridge.register("math.add") { JsonNull } }
        assertFalse(Thread.currentThread() == context.mainLooper.thread)
    }

    private fun <T> android.app.Instrumentation.runOnMainSyncReturning(block: () -> T): T {
        var value: T? = null
        runOnMainSync { value = block() }
        @Suppress("UNCHECKED_CAST")
        return value as T
    }

    private companion object {
        /** The default domain of `WebViewAssetLoader`. */
        const val ALLOWED_DOMAIN = "appassets.androidplatform.net"

        /** An origin outside the rules, served from the same assets by the second loader. */
        const val OTHER_DOMAIN = "other.example"
    }
}
