package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/**
 * The messages that wait to be parsed and applied (spec section 10.2, #330):
 * their bound, their order, and what happens to them when their page is gone.
 */
class BridgeCoreBacklogTest {
    /** The parse thread and the main thread, which run only when the test says so. */
    private val parseQueue = ArrayDeque<Runnable>()
    private val mainQueue = ArrayDeque<Runnable>()
    private val kinds = mutableListOf<Diagnostic.Kind>()

    /** Runs in the diagnostics callback, after the kind was recorded. */
    private var onReport: () -> Unit = {}

    private val core = BridgeCore(
        maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
        onDiagnostic = {
            kinds.add(it.kind)
            onReport()
        },
        mainExecutor = { mainQueue.addLast(it) },
        callTimer = { _, _ -> ScheduledCall { } },
        parseExecutor = { parseQueue.addLast(it) },
    ).apply {
        setAllowedOrigins("device", AllowedOrigins.Origins(setOf(ORIGIN)))
        setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(ORIGIN)))
        setChannelOriginRules(setOf(ORIGIN))
    }

    /** One page: what the core sent to it. */
    private class Page {
        /** Everything except the pings of the connection check. */
        val sent = mutableListOf<String>()
        val pings = mutableListOf<String>()
    }

    private val page = Page()

    private fun receive(text: String?, page: Page = this.page, isMainFrame: Boolean = true) =
        core.receive(text, isMainFrame, ORIGIN, page) {
            (if ("slimbridge.ping" in it) page.pings else page.sent).add(it)
        }

    private fun runParse() {
        while (parseQueue.isNotEmpty()) parseQueue.removeFirst().run()
    }

    private fun runMain() {
        while (mainQueue.isNotEmpty()) mainQueue.removeFirst().run()
    }

    private fun run() {
        runParse()
        runMain()
    }

    private fun connect(page: Page = this.page) {
        receive(HELLO, page)
        run()
        assertEquals(listOf(HELLO_RESULT, READY), page.sent)
        val id = page.pings.single().split('"')[3]
        receive("""{"id":"$id","error":{"code":-32601,"message":"Method not found"}}""", page)
        run()
        assertTrue(core.isPageConfirmed)
        page.sent.clear()
    }

    @Test
    fun dropsTheIncomingMessageWhenTheBacklogIsFull() {
        connect()
        core.backlogSizeLimit = 2L * request(1).length
        for (id in 1..3) receive(request(id))
        assertEquals(listOf(Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        run()
        assertEquals(listOf(notFound(1), notFound(2)), page.sent)
        assertEquals(0L, core.backlogByteCount)
        // There is room again.
        receive(request(4))
        run()
        assertEquals(notFound(4), page.sent.last())
    }

    @Test
    fun boundsTheNumberOfMessagesToo() {
        connect()
        core.backlogCountLimit = 2
        // An empty message has no size, but takes memory while it waits.
        repeat(3) { receive("") }
        assertEquals(listOf(Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        run()
        assertEquals(
            listOf(Diagnostic.Kind.PARSE_QUEUE_FULL, Diagnostic.Kind.PARSE_ERROR, Diagnostic.Kind.PARSE_ERROR),
            kinds,
        )
    }

    @Test
    fun readyOfADroppedFirstMessageWaitsForEarlierSubframeMessages() {
        receive("{", isMainFrame = false)
        receive(null)
        assertEquals(listOf(Diagnostic.Kind.INVALID_MESSAGE), kinds)
        assertEquals(emptyList<String>(), page.sent)
        runParse()
        mainQueue.removeFirst().run()
        assertEquals(listOf(Diagnostic.Kind.INVALID_MESSAGE, Diagnostic.Kind.PARSE_ERROR), kinds)
        assertEquals(emptyList<String>(), page.sent)
        run()
        assertEquals(listOf(READY), page.sent)
    }

    @Test
    fun countsAMessageUntilItIsApplied() {
        connect()
        core.backlogCountLimit = 1
        // The callback runs a nested loop, in which a message arrives.
        onReport = { if (kinds.size == 1) receive("[]") }
        receive("{")
        run()
        assertEquals(listOf(Diagnostic.Kind.PARSE_ERROR, Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        assertEquals(0L, core.backlogByteCount)
    }

    @Test
    fun countsParsedMessagesWhileTheMainThreadIsBlocked() {
        connect()
        core.backlogSizeLimit = 2L * request(1).length
        receive(request(1))
        receive(request(2))
        // Parsed, but the main thread is busy and applies nothing.
        runParse()
        assertEquals(2L * request(1).length, core.backlogByteCount)
        receive(request(3))
        assertEquals(listOf(Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        run()
        assertEquals(listOf(notFound(1), notFound(2)), page.sent)
    }

    @Test
    fun aSubframeCannotUseUpTheRoomOfThePage() {
        connect()
        core.backlogSizeLimit = request(1).length.toLong()
        val frame = Page()
        receive(request(1), frame, isMainFrame = false)
        receive(request(2), frame, isMainFrame = false)
        assertEquals(listOf(Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        receive(request(3))
        run()
        assertEquals(listOf(notFound(3)), page.sent)
        assertEquals(1, frame.sent.size)
        assertTrue(frame.sent[0].contains("-32000"))
    }

    @Test
    fun handlesRequestsEventsAndResponsesInOrder() {
        connect()
        var result: JsonValue? = null
        val call: suspend () -> JsonValue = { core.call("page.get", null, null) }
        call.startCoroutine(Continuation(EmptyCoroutineContext) { result = it.getOrThrow() })
        page.sent.clear()
        receive(request(1))
        receive("""{"event":"bad"}""")
        receive("""{"id":"native-1","result":7}""")
        receive("{")
        receive(request(2))
        runParse()
        assertTrue(page.sent.isEmpty())
        assertTrue(kinds.isEmpty())
        mainQueue.removeFirst().run()
        assertEquals(listOf(notFound(1)), page.sent)
        mainQueue.removeFirst().run()
        assertEquals(listOf(Diagnostic.Kind.INVALID_MESSAGE), kinds)
        assertEquals(null, result)
        mainQueue.removeFirst().run()
        assertEquals("7", result?.toJsonText())
        runMain()
        assertEquals(listOf(Diagnostic.Kind.INVALID_MESSAGE, Diagnostic.Kind.PARSE_ERROR), kinds)
        assertEquals(listOf(notFound(1), notFound(2)), page.sent)
    }

    @Test
    fun readyFollowsTheFirstMessageAndPrecedesTheSecond() {
        receive(HELLO)
        receive(request(1))
        assertTrue(page.sent.isEmpty())
        runParse()
        assertTrue(page.sent.isEmpty())
        runMain()
        assertEquals(listOf(HELLO_RESULT, READY, notFound(1)), page.sent)
    }

    @Test
    fun readyFollowsAFirstMessageThatDoesNotParse() {
        receive("{")
        receive(HELLO)
        assertTrue(page.sent.isEmpty())
        run()
        assertEquals(listOf(READY, HELLO_RESULT), page.sent)
        assertEquals(listOf(Diagnostic.Kind.PARSE_ERROR), kinds)
    }

    @Test
    fun readyFollowsAFirstMessageDroppedAtTheBound() {
        core.backlogSizeLimit = HELLO.length - 1L
        receive(HELLO)
        assertEquals(listOf(Diagnostic.Kind.PARSE_QUEUE_FULL), kinds)
        // The page sends a new hello because of it.
        assertEquals(listOf(READY), page.sent)
        core.backlogSizeLimit = HELLO.length.toLong()
        receive(HELLO)
        run()
        assertEquals(listOf(READY, HELLO_RESULT), page.sent)
    }

    /** The hook of the first page can come after the page has posted: nothing is retired. */
    @Test
    fun pageStartedKeepsTheWaitingHelloOfTheFirstPage() {
        receive(HELLO)
        core.pageStarted("$ORIGIN/")
        run()
        assertEquals(listOf(HELLO_RESULT, READY), page.sent)
    }

    /** The same for a later page, which posted before its hook while two pages posted since the last one. */
    @Test
    fun pageStartedKeepsTheWaitingHelloOfAnAmbiguousPage() {
        core.pageStarted("$ORIGIN/")
        connect()
        val next = Page()
        receive(HELLO, next)
        core.pageStarted("$ORIGIN/next")
        run()
        assertEquals(listOf(HELLO_RESULT, READY), next.sent)
    }

    @Test
    fun pageStartedDiscardsTheMessagesOfThePageItRetires() {
        for (parsed in listOf(false, true)) {
            val old = Page()
            core.pageStarted("$ORIGIN/")
            connect(old)
            receive(request(1), old)
            if (parsed) runParse()
            core.pageStarted("$ORIGIN/next")
            assertEquals(0L, core.backlogByteCount)
            run()
            assertTrue(old.sent.isEmpty())
        }
        assertTrue(kinds.isEmpty())
    }

    @Test
    fun theFirstMessageOfANewPageDiscardsTheMessagesOfThePreviousOne() {
        connect()
        receive(request(1))
        val next = Page()
        receive(HELLO, next)
        assertEquals(HELLO.length.toLong(), core.backlogByteCount)
        run()
        assertTrue(page.sent.isEmpty())
        assertEquals(listOf(HELLO_RESULT, READY), next.sent)
    }

    @Test
    fun aDetachDiscardsTheWaitingMessages() {
        connect()
        receive(request(1))
        receive(request(2), isMainFrame = false)
        runParse()
        receive("{")
        core.detach()
        run()
        assertTrue(page.sent.isEmpty())
        assertTrue(kinds.isEmpty())
    }

    @Test
    fun theParseThreadParsesTheDeepestMessageOffTheMainThread() {
        val main = Executors.newSingleThreadExecutor { Thread(it, "test-main") }
        val parse = Executors.newSingleThreadExecutor { Thread(it, "test-parse") }
        try {
            val sent = mutableListOf<String>()
            val parseThreads = mutableSetOf<String>()
            val done = CountDownLatch(203)
            main.submit {
                val core = BridgeCore(
                    ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
                    null,
                    main,
                    { _, _ -> ScheduledCall { } },
                    { task ->
                        parse.execute {
                            parseThreads.add(Thread.currentThread().name)
                            task.run()
                        }
                    },
                )
                val page = Any()
                fun receive(text: String) = core.receive(text, true, ORIGIN, page) {
                    assertEquals("test-main", Thread.currentThread().name)
                    if ("slimbridge.ping" !in it) {
                        sent.add(it)
                        done.countDown()
                    }
                }
                receive(HELLO)
                for (id in 1..200) receive(request(id))
                // The message object is the first of the 512 levels.
                val nested = "[".repeat(510) + "]".repeat(510)
                receive("""{"id":"deep","method":"device.none","params":{"a":$nested}}""")
            }.get()
            assertTrue(done.await(30, TimeUnit.SECONDS))
            assertEquals(listOf(HELLO_RESULT, READY), sent.take(2))
            for (id in 1..200) assertTrue(sent[id + 1].startsWith("""{"id":"js-$id","""))
            assertTrue(sent[202].startsWith("""{"id":"deep","error":{"code":-32000,"""))
            assertFalse("test-main" in parseThreads)
        } finally {
            main.shutdown()
            parse.shutdown()
        }
    }

    private companion object {
        const val ORIGIN = "https://app.example"
        const val HELLO = """{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"""
        const val HELLO_RESULT = """{"id":"js-0","result":{"version":1}}"""
        const val READY = """{"event":"slimbridge.ready"}"""

        fun request(id: Int) = """{"id":"js-$id","method":"device.none"}"""

        fun notFound(id: Int) = """{"id":"js-$id","error":{"code":-32601,"message":"Method not found: device.none"}}"""
    }
}
