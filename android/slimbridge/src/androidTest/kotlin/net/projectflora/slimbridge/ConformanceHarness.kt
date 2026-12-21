//
// The Android platform harness of the conformance suite: runs the runner page
// (conformance/runner/) in a real WebView, with the Android adapter and the
// native test API as the native side, and collects the report
// (conformance/README.md, "How the harness reads results").
//

package net.projectflora.slimbridge

import android.annotation.SuppressLint
import android.app.Instrumentation
import android.util.Log
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import java.io.IOException
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Runs the shared conformance suite against the Android adapter, one WebView
 * page per case group, and builds the report. Everything runs through
 * [Instrumentation.runOnMainSync], because every WebView and [Bridge] call
 * must run on the main thread; the calling (instrumentation) thread polls.
 */
class ConformanceHarness(private val instrumentation: Instrumentation) {
    private val context = instrumentation.targetContext

    private class PageHolder {
        var webView: WebView? = null
        var bridge: Bridge? = null
        var setupFailure: String? = null
        val loaded = CountDownLatch(1)
        var navigationFailure: String? = null
    }

    // MARK: - Suite

    /** Runs every case and returns the report JSON text. */
    fun runSuite(): String {
        val cases = cases()
        val baseQuery = "?platform=$PLATFORM&capabilities=${CAPABILITIES.joinToString(",")}"
        var startedAt = utcNow()
        val results = mutableListOf<String>()

        val sharedDeadline = cases.sumOf { it.timeoutMs.toLong() } + cases.size * DRAIN_MS + 5000
        when (val shared = runPage(baseQuery, "beforeLoad", 0, sharedDeadline.toInt(), sharedDeadline.toInt())) {
            is Failed -> return buildReport(startedAt, cases.map { failedResultText(it.id, shared.message, 0) })
            is Reported -> {
                val state = shared.state
                val pageResults = state.results
                if (pageResults == null) {
                    val message = "The page failed: ${state.error ?: "no report"}"
                    return buildReport(startedAt, cases.map { failedResultText(it.id, message, 0) })
                }
                state.startedAt?.let { startedAt = it }
                results.addAll(pageResults.map { it.text })
                for (entry in state.fresh) {
                    val started = System.nanoTime()
                    when (val page = runPage(
                        "$baseQuery&case=${entry.id}",
                        entry.attach,
                        entry.attachDelayMs,
                        entry.timeoutMs + 5000,
                        entry.timeoutMs,
                    )) {
                        is Failed -> results.add(failedResultText(entry.id, page.message, millisSince(started)))
                        is Reported -> {
                            val freshResults = page.state.results
                            when {
                                freshResults != null && freshResults.size == 1 && freshResults[0].id == entry.id ->
                                    results.add(freshResults[0].text)
                                freshResults != null -> {
                                    val ids = freshResults.joinToString(", ") { it.id }
                                    results.add(failedResultText(entry.id, "The page reported [$ids] instead of one result for ${entry.id}", 0))
                                }
                                else -> results.add(failedResultText(entry.id, "The page failed: ${page.state.error ?: "no result"}", 0))
                            }
                        }
                    }
                }
            }
        }
        return buildReport(startedAt, results)
    }

    // MARK: - One page

    private sealed interface PageOutcome
    private class Reported(val state: PageState) : PageOutcome
    private class Failed(val message: String) : PageOutcome

    /**
     * Loads the runner page once, in a new WebView with a new bridge, with the
     * native side attached as [attach] says, and reads its report.
     *
     * On Android the channel only exists for pages that load after the web
     * message listener is registered, so [attach] "afterLoad" registers it (in
     * a held state) before the load, and "never" attaches nothing but still
     * injects the shim. The page has [LOAD_TIMEOUT_MS] to load; [deadlineMs]
     * and [attachDeadlineMs] count from when it has loaded.
     */
    @SuppressLint("SetJavaScriptEnabled")
    private fun runPage(query: String, attach: String, attachDelayMs: Int, deadlineMs: Int, attachDeadlineMs: Int): PageOutcome {
        val holder = PageHolder()
        val originRules = setOf(ORIGIN)
        instrumentation.runOnMainSync {
            try {
                val webView = WebView(context)
                webView.settings.javaScriptEnabled = true
                val loader = WebViewAssetLoader.Builder()
                    .setDomain(DOMAIN)
                    .addPathHandler("/assets/", WebViewAssetLoader.AssetsPathHandler(context))
                    .build()
                webView.webViewClient = object : WebViewClient() {
                    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
                        loader.shouldInterceptRequest(request.url)

                    override fun onPageFinished(view: WebView, url: String) {
                        holder.loaded.countDown()
                    }

                    override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                        if (request.isForMainFrame) {
                            holder.navigationFailure = "The runner page did not load: ${error.description}"
                            holder.loaded.countDown()
                        }
                    }
                }
                val bridge = Bridge()
                ConformanceNative.register(bridge, ORIGIN)
                when (attach) {
                    "beforeLoad" -> bridge.attach(webView, originRules)
                    "afterLoad" -> bridge.attachForConformance(webView, originRules)
                    "never" -> WebViewCompat.addDocumentStartJavaScript(webView, Shim.load(context), originRules)
                    else -> throw IllegalArgumentException("Unknown attach mode: $attach")
                }
                holder.bridge = bridge
                holder.webView = webView
                webView.loadUrl("$RUNNER_URL$query")
            } catch (error: Throwable) {
                holder.setupFailure = "${error.message ?: error.toString()}"
                holder.loaded.countDown()
            }
        }

        if (!holder.loaded.await(LOAD_TIMEOUT_MS, TimeUnit.MILLISECONDS)) {
            destroy(holder)
            Log.w(TAG, "page did not load within ${LOAD_TIMEOUT_MS} ms ($query)")
            return Failed("The runner page did not load within $LOAD_TIMEOUT_MS ms")
        }
        holder.setupFailure?.let {
            destroy(holder)
            Log.w(TAG, "page setup failed: $it")
            return Failed("The page could not be set up: $it")
        }
        holder.navigationFailure?.let {
            destroy(holder)
            Log.w(TAG, "navigation failed: $it")
            return Failed(it)
        }

        val loadedAt = System.nanoTime()
        Log.i(TAG, "page loaded ($query), attach=$attach")
        try {
            if (attach == "afterLoad") {
                Thread.sleep(attachDelayMs.toLong())
                // The channel is available and the page's case transport is
                // looking for it; wait until it has found it, then release the
                // held ready signal so the bridge reconnects (conformance/README.md,
                // "Late attachment").
                val attachDeadline = loadedAt + attachDeadlineMs.toLong() * 1_000_000
                while (true) {
                    val state = readStateOrNull(holder.webView!!)
                    if (state?.transport == "found") break
                    if (System.nanoTime() >= attachDeadline) {
                        Log.w(TAG, "case transport never found the platform transport ($query)")
                        return Failed("The case transport never found the platform transport")
                    }
                    Thread.sleep(POLL_MS)
                }
                Log.i(TAG, "case transport found ($query); releasing ready")
                instrumentation.runOnMainSync { holder.bridge!!.sendReadyForConformance() }
            }

            val deadline = loadedAt + deadlineMs.toLong() * 1_000_000
            while (true) {
                val state = try {
                    readStateOrNull(holder.webView!!)
                } catch (error: IllegalStateException) {
                    return Failed(error.message ?: "The page state could not be read")
                }
                if (state != null && state.done) {
                    Log.i(TAG, "page done ($query): ${state.results?.size ?: 0} results, error=${state.error}")
                    return if (state.results != null) Reported(state) else Failed("The page failed: ${state.error ?: "no report"}")
                }
                if (System.nanoTime() >= deadline) {
                    Log.w(TAG, "page did not report within ${deadlineMs} ms ($query)")
                    return Failed("The page did not report within ${deadlineMs} ms")
                }
                Thread.sleep(POLL_MS)
            }
        } finally {
            destroy(holder)
        }
    }

    private fun destroy(holder: PageHolder) {
        val webView = holder.webView ?: return
        val bridge = holder.bridge
        instrumentation.runOnMainSync {
            try {
                bridge?.detach()
            } catch (_: RuntimeException) {
                // A bridge that was never attached (or is already gone) has nothing to detach.
            }
            webView.stopLoading()
            webView.destroy()
        }
        holder.webView = null
    }

    // MARK: - Reading the page

    /**
     * Reads `globalThis.__slimbridgeConformance`, or `null` while the page has
     * not set it. The script returns an object (or `null`); WebView
     * serializes it to JSON text, which [parseState] reads.
     */
    private fun readStateOrNull(webView: WebView): PageState? {
        val text = evaluate(webView, READ_STATE_SOURCE) ?: return null
        return parseState(text)
    }

    /** Runs [script] in the page and returns its result as JSON text, or `null` if it did not answer in time. */
    private fun evaluate(webView: WebView, script: String): String? {
        val latch = CountDownLatch(1)
        val result = AtomicReference<String?>()
        instrumentation.runOnMainSync {
            webView.evaluateJavascript(script) { value ->
                result.set(value)
                latch.countDown()
            }
        }
        return if (latch.await(EVALUATE_TIMEOUT_MS, TimeUnit.MILLISECONDS)) result.get() else null
    }

    private fun parseState(text: String): PageState? {
        val value = try {
            JsonValue.parse(text)
        } catch (error: Exception) {
            throw IllegalStateException("The page state is not valid JSON: ${error.message}")
        }
        if (value is JsonNull) return null
        val state = value as? JsonObject ?: throw IllegalStateException("The page state is not an object")
        val done = (state["done"] as? JsonBool)?.value == true
        val transport = (state["transport"] as? JsonString)?.value
        val error = (state["error"] as? JsonString)?.value
        val startedAt = (state["startedAt"] as? JsonString)?.value
        var results: List<CaseResult>? = null
        (state["results"] as? JsonArray)?.let { array ->
            results = array.mapIndexed { index, item ->
                val result = item as? JsonObject ?: throw IllegalStateException("Result $index of the page is not an object")
                CaseResult(
                    id = string(result, "id", index),
                    status = string(result, "status", index),
                    failureMessage = (result["message"] as? JsonString)?.value,
                    failureStep = (result["step"] as? JsonString)?.value,
                    text = string(result, "text", index),
                )
            }
        }
        val fresh = (state["fresh"] as? JsonArray)?.map { item ->
            val entry = item as? JsonObject ?: throw IllegalStateException("A fresh entry of the page is not an object")
            FreshEntry(
                id = string(entry, "id", -1),
                attach = (entry["attach"] as? JsonString)?.value ?: "beforeLoad",
                attachDelayMs = (entry["attachDelayMs"] as? JsonNumber)?.toIntOrNull() ?: 0,
                timeoutMs = (entry["timeoutMs"] as? JsonNumber)?.toIntOrNull() ?: DEFAULT_CASE_TIMEOUT_MS,
            )
        } ?: emptyList()
        return PageState(done, transport, startedAt, results, fresh, error)
    }

    private fun string(object_: JsonObject, member: String, index: Int): String =
        (object_[member] as? JsonString)?.value ?: throw IllegalStateException("Result $index of the page has no $member")

    // MARK: - Cases

    internal data class CaseInfo(val id: String, val timeoutMs: Int)
    private data class CaseResult(val id: String, val status: String, val failureMessage: String?, val failureStep: String?, val text: String)
    private data class FreshEntry(val id: String, val attach: String, val attachDelayMs: Int, val timeoutMs: Int)

    private data class PageState(
        val done: Boolean,
        val transport: String?,
        val startedAt: String?,
        val results: List<CaseResult>?,
        val fresh: List<FreshEntry>,
        val error: String?,
    )

    @Volatile private var cachedCases: List<CaseInfo>? = null

    /** Every case's id and effective timeout, read from the bundled case files. */
    internal fun cases(): List<CaseInfo> = cachedCases ?: readCases().also { cachedCases = it }

    private fun readCases(): List<CaseInfo> {
        val files = mutableListOf<String>()
        collectJsonFiles("", files)
        val cases = mutableListOf<CaseInfo>()
        for (path in files) {
            val text = try {
                context.assets.open(path).bufferedReader(Charsets.UTF_8).use { it.readText() }
            } catch (error: IOException) {
                continue
            }
            // The platform's JSON parser, not the protocol's: a case file is test
            // data, and the nesting case nests 514 levels, past the protocol
            // parser's 512-level limit. org.json has no such limit, but it
            // parses recursively, so the parse runs on a thread with a large
            // stack (see [parseCaseFile]).
            val parsed = try {
                parseCaseFile(text)
            } catch (error: Exception) {
                continue
            } ?: continue
            val id = parsed.optString("id", "")
            if (id.isEmpty()) continue
            val timeoutMs = parsed.optInt("timeoutMs", DEFAULT_CASE_TIMEOUT_MS)
            cases.add(CaseInfo(id, timeoutMs))
        }
        return cases.sortedBy { it.id }
    }

    /**
     * Parses one case file with the platform's JSON parser on a thread with a
     * large stack, or returns `null` when the parse fails (including when it
     * overflows even that stack). org.json parses nested values recursively,
     * and [PARSE_STACK_BYTES] is far past the depth size/nesting-at-limit.json
     * nests (514 levels); the instrumentation thread's own stack overflows on
     * it, which once failed the suite under connectedDebugAndroidTest.
     */
    private fun parseCaseFile(text: String): org.json.JSONObject? {
        var parsed: org.json.JSONObject? = null
        val parser = Thread(null, { parsed = org.json.JSONObject(text) }, "slimbridge-case-parse", PARSE_STACK_BYTES.toLong())
        parser.start()
        parser.join()
        return parsed
    }

    /** Collects every `.json` asset under [dir], recursing into subdirectories. */
    private fun collectJsonFiles(dir: String, out: MutableList<String>) {
        val entries = try {
            context.assets.list(dir)
        } catch (error: IOException) {
            null
        } ?: return
        for (name in entries) {
            val path = if (dir.isEmpty()) name else "$dir/$name"
            if (name.endsWith(".json")) out.add(path) else collectJsonFiles(path, out)
        }
    }

    /** What is wrong with the result ids of a report, compared with the case ids. Empty when they match. */
    fun idProblems(resultIds: List<String>, expected: List<String>): List<String> {
        val counts = HashMap<String, Int>()
        for (id in resultIds) counts[id] = (counts[id] ?: 0) + 1
        val expectedSet = expected.toSet()
        val problems = mutableListOf<String>()
        for (id in expected.sorted()) {
            if (counts[id] == null) problems.add("$id: the report has no result for this case")
        }
        for ((id, count) in counts.toSortedMap()) {
            if (id !in expectedSet) problems.add("$id: the report has a result for no known case") else if (count > 1) {
                problems.add("$id: the report has $count results for this case")
            }
        }
        return problems
    }

    // MARK: - Report

    private fun failedResultText(id: String, message: String, durationMs: Long): String =
        """{"id":${JsonString(id).toJsonText()},"status":"fail","durationMs":$durationMs,"failure":{"step":null,"message":${JsonString(message).toJsonText()}}}"""

    private fun buildReport(startedAt: String, results: List<String>): String {
        val versions = Bridge.protocolVersions.joinToString(",")
        val capabilities = CAPABILITIES.joinToString(",")
        return "{" +
            "\"format\":1," +
            "\"platform\":${JsonString(PLATFORM).toJsonText()}," +
            "\"implementation\":{\"name\":${JsonString(IMPLEMENTATION_NAME).toJsonText()}}," +
            "\"protocolVersions\":[$versions]," +
            "\"capabilities\":[$capabilities]," +
            "\"startedAt\":${JsonString(startedAt).toJsonText()}," +
            "\"results\":[${results.joinToString(",")}]" +
            "}"
    }

    private fun millisSince(startNanos: Long) = (System.nanoTime() - startNanos) / 1_000_000

    private fun utcNow(): String =
        DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss'Z'").withZone(ZoneOffset.UTC).format(Instant.now())

    companion object {
        private const val TAG = "SlimBridgeConformance"

        /** The `platform` of the report. */
        const val PLATFORM = "android"
        const val IMPLEMENTATION_NAME = "SlimBridge Android adapter"

        /** The runner offers neither capability: no native event listener, and a fixed version list. */
        val CAPABILITIES = emptyList<String>()

        private const val DOMAIN = "appassets.androidplatform.net"
        private const val ORIGIN = "https://$DOMAIN"
        private const val RUNNER_URL = "https://$DOMAIN/assets/index.html"
        private const val DEFAULT_CASE_TIMEOUT_MS = 15000
        private const val DRAIN_MS = 2000L
        private const val POLL_MS = 50L

        /** How long a page may take to load (conformance/README.md, "Page load"). */
        private const val LOAD_TIMEOUT_MS = 60_000L
        private const val EVALUATE_TIMEOUT_MS = 10_000L

        /** The stack for [parseCaseFile]'s thread: far past the 514-level nesting case. */
        private const val PARSE_STACK_BYTES = 16 * 1024 * 1024

        /**
         * Reads the runner page's state as an object (or `null`); WebView
         * serializes the result to JSON text. Mirrors the Apple harness's
         * readStateSource: each result keeps its JSON text, written into the
         * report unchanged.
         */
        private val READ_STATE_SOURCE = """
            (function () {
              var s = globalThis.__slimbridgeConformance;
              if (!s) return null;
              if (!s.done) return { done: false, transport: s.transport };
              var r = s.report;
              return {
                done: true,
                transport: s.transport,
                error: s.error === undefined ? null : String(s.error),
                startedAt: r ? r.startedAt : null,
                results: r ? r.results.map(function (x) {
                  return {
                    id: x.id,
                    status: x.status,
                    message: x.failure ? String(x.failure.message) : null,
                    step: x.failure ? String(x.failure.step) : null,
                    text: JSON.stringify(x),
                  };
                }) : null,
                fresh: (s.fresh || []).map(function (e) {
                  var native = (e.setup && e.setup.native) || {};
                  return {
                    id: e.id,
                    attach: native.attach || 'beforeLoad',
                    attachDelayMs: native.attachDelayMs || 0,
                    timeoutMs: e.timeoutMs,
                  };
                }),
              };
            })()
        """.trimIndent()
    }
}
