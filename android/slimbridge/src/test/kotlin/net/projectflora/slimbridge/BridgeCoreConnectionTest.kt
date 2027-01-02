package net.projectflora.slimbridge

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Duration
import java.util.concurrent.Executor
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine

/**
 * The connection check (spec section 13.4, #347): the app's calls and events
 * go out only to a page that showed it is connected.
 */
class BridgeCoreConnectionTest {
    /** The timeouts that are due when the test says so. */
    private val timeouts = mutableListOf<() -> Unit>()

    /** Whether the time of every timeout has come, although none has run. */
    private var timeoutsAreDue = false

    /** A core with one page. With [onWorker], messages wait until [run]. */
    private inner class Harness(onWorker: Boolean = false, delivery: Boolean = true) {
        private val parseQueue = ArrayDeque<Runnable>()
        private val mainQueue = ArrayDeque<Runnable>()
        val kinds = mutableListOf<Diagnostic.Kind>()
        var onReport: () -> Unit = {}

        /** What the page was sent, in order. Sending a text that contains [fails] throws. */
        private val wire = mutableListOf<String>()
        var fails: String? = null
        private val page = Any()

        val core = BridgeCore(
            maxMessageSize = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE,
            onDiagnostic = {
                kinds.add(it.kind)
                onReport()
            },
            mainExecutor = { mainQueue.addLast(it) },
            callTimer = { _, onTimeout ->
                timeouts.add(onTimeout)
                object : ScheduledCall {
                    override fun cancel() {
                        timeouts.remove(onTimeout)
                    }

                    override fun isDue() = timeoutsAreDue
                }
            },
            parseExecutor = if (onWorker) Executor { parseQueue.addLast(it) } else null,
        ).apply {
            if (delivery) setDeliveryAllowedOrigins(AllowedOrigins.Origins(setOf(ORIGIN)))
        }

        fun receive(text: String, isMainFrame: Boolean = true, page: Any = this.page) =
            core.receive(text, isMainFrame, ORIGIN, page) {
                wire.add(it)
                if (fails?.let { part -> part in it } == true) throw IllegalStateException("not delivered")
            }

        fun runParse() {
            while (parseQueue.isNotEmpty()) parseQueue.removeFirst().run()
        }

        fun run() {
            // A retry step adds a job of its own.
            while (parseQueue.isNotEmpty() || mainQueue.isNotEmpty()) {
                runParse()
                while (mainQueue.isNotEmpty()) mainQueue.removeFirst().run()
            }
        }

        fun takeWire(): List<String> = wire.toList().also { wire.clear() }

        fun call(timeout: Duration = Duration.ZERO): Call {
            val call = Call()
            suspend { core.call("page.read", null, timeout) }
                .startCoroutine(Continuation(EmptyCoroutineContext) { call.result = it })
            return call
        }
    }

    private class Call {
        var result: Result<JsonValue>? = null
        val errorCode: Int? get() = (result?.exceptionOrNull() as? BridgeError)?.code
        val text: String? get() = result?.getOrNull()?.toJsonText()
    }

    // Holding and releasing the queue

    @Test
    fun holdsMessagesUntilThePageAnswersThePing() {
        val harness = Harness()
        harness.core.emit("page.first")
        harness.receive(hello("js-1"))
        harness.core.emit("page.second")
        val call = harness.call()
        assertEquals(listOf(helloResult("js-1"), ping(1), READY), harness.takeWire())
        assertFalse(harness.core.isPageConfirmed)
        harness.receive(answer(1, -32601))
        assertEquals(
            listOf(event("page.first"), event("page.second"), """{"id":"native-1","method":"page.read"}"""),
            harness.takeWire(),
        )
        assertEquals(0L, harness.core.queuedByteCount)
        harness.receive("""{"id":"native-1","result":7}""")
        assertEquals("7", call.text)
        // From now on, messages go out at once.
        harness.core.emit("page.third")
        assertEquals(listOf(event("page.third")), harness.takeWire())
        assertEquals(emptyList<Diagnostic.Kind>(), harness.kinds)
    }

    @Test
    fun whatConfirmsThePage() {
        val confirming = listOf(
            answer(1, -32601),
            answer(1, -32603),
            """{"id":"native-ping-1","result":null}""",
            // No allowlist: this request is refused with -32000.
            """{"id":"js-2","method":"device.read"}""",
            event("page.opened"),
        )
        for (text in confirming) {
            val harness = Harness()
            harness.core.emit("page.changed")
            harness.receive(hello("js-1"))
            harness.takeWire()
            harness.receive(text)
            // The queue goes out before the message is handled.
            assertEquals(text, event("page.changed"), harness.takeWire().first())
            assertTrue(text, harness.core.isPageConfirmed)
        }
        val others = listOf(
            """{"id":"js-2","method":"slimbridge.other"}""",
            event("slimbridge.other"),
            answer(2, -32601),
            """{"id":"native-ping-1"}""",
        )
        for (text in others) {
            val harness = Harness()
            harness.receive(hello("js-1"))
            harness.receive(text)
            assertFalse(text, harness.core.isPageConfirmed)
        }
        // A subframe proves nothing about the page.
        val harness = Harness()
        harness.receive(hello("js-1"))
        harness.receive("""{"id":"js-2","method":"device.read"}""", isMainFrame = false)
        assertFalse(harness.core.isPageConfirmed)
    }

    @Test
    fun aLaterHelloHoldsMessagesAgain() {
        val harness = Harness()
        harness.receive(hello("js-1"))
        harness.receive(answer(1, -32601))
        val call = harness.call()
        harness.takeWire()
        // The page has a new copy of the JS side.
        harness.receive(hello("b-1"))
        harness.core.emit("page.changed")
        assertEquals(listOf(helloResult("b-1"), ping(2)), harness.takeWire())
        // A call that was sent before still settles.
        harness.receive("""{"id":"native-1","result":7}""")
        assertEquals("7", call.text)
        harness.receive(answer(2, -32601))
        assertEquals(listOf(event("page.changed")), harness.takeWire())
        // A version mismatch changes nothing.
        harness.receive("""{"id":"c-1","method":"slimbridge.hello","params":{"versions":[2]}}""")
        assertTrue(harness.core.isPageConfirmed)
    }

    @Test
    fun withoutAnAnswerCallsTimeOutAndTheRestSettlesWithThePage() {
        val harness = Harness()
        harness.receive(hello("js-1"))
        harness.core.emit("page.changed")
        val timed = harness.call(Duration.ofMillis(50))
        val untimed = harness.call()
        timeouts.single()()
        assertEquals(ErrorCode.TIMEOUT, timed.errorCode)
        assertNull(untimed.result)
        assertEquals(emptyList<Diagnostic.Kind>(), harness.kinds)
        harness.receive(hello("js-1"), page = Any())
        assertEquals(ErrorCode.NOT_CONNECTED, untimed.errorCode)
        assertEquals(listOf(Diagnostic.Kind.EVENT_DROPPED), harness.kinds)
    }

    @Test
    fun theQueueBoundAppliesDuringTheCheck() {
        val harness = Harness()
        harness.receive(hello("js-1"))
        harness.core.queueSizeLimit = event("page.changed").length.toLong()
        harness.core.emit("page.changed")
        assertEquals(emptyList<Diagnostic.Kind>(), harness.kinds)
        harness.core.emit("page.changed")
        assertEquals(listOf(Diagnostic.Kind.EVENT_DROPPED), harness.kinds)
    }

    @Test
    fun thePingIsNotSubjectToTheDeliveryAllowlist() {
        val harness = Harness(delivery = false)
        harness.core.emit("page.changed")
        harness.receive(hello("js-1"))
        assertEquals(listOf(helloResult("js-1"), ping(1), READY), harness.takeWire())
        harness.receive(answer(1, -32601))
        assertEquals(emptyList<String>(), harness.takeWire())
        assertEquals(listOf(Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED), harness.kinds)
    }

    // Retries

    @Test
    fun aLostHelloResultIsRecovered() {
        val harness = Harness()
        harness.core.emit("page.changed")
        harness.receive(hello("js-1"))
        harness.takeWire()
        harness.receive(answer(1, -32004))
        assertEquals(listOf(READY, ping(2)), harness.takeWire())
        // The page sends a new hello, and then answers the second ping.
        harness.receive(hello("js-2"))
        assertEquals(listOf(helloResult("js-2"), ping(3)), harness.takeWire())
        harness.receive(answer(2, -32004))
        assertEquals(emptyList<String>(), harness.takeWire())
        harness.receive(answer(3, -32601))
        assertEquals(listOf(event("page.changed")), harness.takeWire())
        assertEquals(emptyList<Diagnostic.Kind>(), harness.kinds)
    }

    @Test
    fun theRetryWaitsForTheMessagesReceivedBeforeIt() {
        val harness = Harness(onWorker = true)
        harness.receive(hello("js-1"))
        harness.run()
        harness.takeWire()
        var sentBefore: List<String>? = null
        harness.onReport = { sentBefore = harness.takeWire() }
        harness.receive(answer(1, -32004))
        harness.receive("""{"event":"bad"}""")
        harness.run()
        assertEquals(listOf(Diagnostic.Kind.INVALID_MESSAGE), harness.kinds)
        assertEquals(emptyList<String>(), sentBefore)
        assertEquals(listOf(READY, ping(2)), harness.takeWire())
    }

    @Test
    fun aHelloThatWaitsCancelsTheRetry() {
        val harness = Harness(onWorker = true)
        harness.receive(hello("js-1"))
        harness.run()
        harness.takeWire()
        harness.receive(answer(1, -32004))
        harness.receive(hello("js-2"))
        harness.run()
        assertEquals(listOf(helloResult("js-2"), ping(2)), harness.takeWire())
        // The retry that was off does not count: the new check has all three.
        for (number in 2..4) {
            harness.receive(answer(number, -32004))
            harness.run()
            assertEquals(listOf(READY, ping(number + 1)), harness.takeWire())
        }
        harness.receive(answer(5, -32004))
        harness.run()
        assertEquals(emptyList<String>(), harness.takeWire())
        assertTrue(harness.core.hasCheckFailed)
    }

    @Test
    fun thePageFailsAfterThreeRetries() {
        val harness = Harness()
        harness.core.emit("page.changed")
        val queued = harness.call()
        harness.receive(hello("js-1"))
        for (number in 1..3) {
            harness.receive(answer(number, -32004))
            assertFalse(harness.core.hasCheckFailed)
        }
        harness.takeWire()
        harness.receive(answer(4, -32004))
        assertTrue(harness.core.hasCheckFailed)
        assertEquals(emptyList<String>(), harness.takeWire())
        assertEquals(listOf(Diagnostic.Kind.EVENT_DROPPED), harness.kinds)
        assertEquals(0L, harness.core.queuedByteCount)
        assertEquals(ErrorCode.NOT_CONNECTED, queued.errorCode)
        // Nothing waits for this page any more.
        harness.core.emit("page.changed")
        assertEquals(List(2) { Diagnostic.Kind.EVENT_DROPPED }, harness.kinds)
        assertEquals(ErrorCode.NOT_CONNECTED, harness.call(Duration.ofSeconds(1)).errorCode)
        assertTrue("a rejected call starts no timeout", timeouts.isEmpty())
        // A hello starts a new check, but does not give the retries back.
        harness.receive(hello("js-2"))
        assertEquals(listOf(helloResult("js-2"), ping(5)), harness.takeWire())
        harness.receive(answer(5, -32004))
        assertTrue(harness.core.hasCheckFailed)
        // A request from the page shows that it is connected after all.
        harness.receive("""{"id":"js-3","method":"device.read"}""")
        assertTrue(harness.core.isPageConfirmed)
    }

    @Test
    fun aPingThatIsNotDeliveredFailsThePage() {
        val harness = Harness()
        harness.fails = "slimbridge.ping"
        harness.core.emit("page.changed")
        harness.receive(hello("js-1"))
        assertTrue(harness.core.hasCheckFailed)
        assertEquals(listOf(Diagnostic.Kind.DELIVERY_ERROR, Diagnostic.Kind.EVENT_DROPPED), harness.kinds)
        harness.takeWire()
        harness.receive(event("page.opened"))
        harness.core.emit("page.changed")
        assertEquals(listOf(event("page.changed")), harness.takeWire())
    }

    @Test
    fun aDiagnosticsHookThatEmitsDoesNotRecurseOnAFailedPage() {
        val harness = Harness()
        harness.fails = "slimbridge.ping"
        harness.receive(hello("js-1"))
        // The bound makes a regression fail the test instead of the stack.
        harness.onReport = { if (harness.kinds.size < 10) harness.core.emit("diagnostics.reported") }
        harness.core.emit("page.changed")
        assertEquals(listOf(Diagnostic.Kind.DELIVERY_ERROR, Diagnostic.Kind.EVENT_DROPPED), harness.kinds)
    }

    @Test
    fun aHelloDuringAFlushLeavesTheRestInTheQueue() {
        val harness = Harness()
        harness.core.emit("page.first")
        harness.core.emit("page.second")
        harness.receive(hello("js-1"))
        harness.takeWire()
        // The delivery of the first event fails, and the callback runs a nested
        // loop, in which a hello arrives.
        harness.fails = "page.first"
        harness.onReport = { harness.receive(hello("js-2")) }
        harness.receive(answer(1, -32601))
        assertEquals(listOf(event("page.first"), helloResult("js-2"), ping(2)), harness.takeWire())
        harness.receive(answer(2, -32601))
        assertEquals(listOf(event("page.second")), harness.takeWire())
        assertEquals(0L, harness.core.queuedByteCount)
    }

    @Test
    fun aQueuedCallWhoseTimeoutIsDueEndsWithTimeout() {
        for (confirms in listOf(true, false)) {
            timeoutsAreDue = false
            val harness = Harness()
            harness.receive(hello("js-1"))
            val call = harness.call(Duration.ofMillis(50))
            harness.takeWire()
            timeoutsAreDue = true
            if (confirms) {
                harness.receive(answer(1, -32601))
                assertEquals("it is not sent", emptyList<String>(), harness.takeWire())
            } else {
                harness.fails = "slimbridge.ping"
                harness.receive(hello("js-2"))
            }
            assertEquals(ErrorCode.TIMEOUT, call.errorCode)
            assertTrue(timeouts.isEmpty())
        }
    }

    @Test
    fun aRequestOfAPageThatGoesAwayDuringTheFlushIsNotHandled() {
        val harness = Harness()
        harness.core.emit("page.first")
        harness.receive(hello("js-1"))
        harness.takeWire()
        harness.fails = "page.first"
        harness.onReport = {
            harness.onReport = {}
            harness.receive(hello("b-1"), page = Any())
        }
        harness.receive("""{"id":"js-2","method":"device.read"}""")
        // Handled, the request would be refused and reported.
        assertEquals(listOf(Diagnostic.Kind.DELIVERY_ERROR), harness.kinds)
        assertEquals(listOf(event("page.first"), helloResult("b-1"), ping(2), READY), harness.takeWire())
        assertFalse(harness.core.isPageConfirmed)
    }

    // Dropped messages

    @Test
    fun aMessageDroppedDuringTheCheckCausesOneNewPing() {
        for (isMainFrame in listOf(true, false)) {
            val harness = Harness(onWorker = true)
            harness.receive(hello("js-1"))
            harness.run()
            harness.takeWire()
            harness.core.backlogCountLimit = 1
            harness.receive("{", isMainFrame)
            repeat(2) { harness.receive(answer(1, -32601), isMainFrame) }
            assertEquals(emptyList<String>(), harness.takeWire())
            harness.run()
            assertEquals(
                listOf(Diagnostic.Kind.PARSE_QUEUE_FULL, Diagnostic.Kind.PARSE_QUEUE_FULL, Diagnostic.Kind.PARSE_ERROR),
                harness.kinds,
            )
            // A subframe never answers a ping.
            assertEquals(if (isMainFrame) listOf(ping(2)) else emptyList(), harness.takeWire())
        }
    }

    @Test
    fun aDroppedMessageCausesNoPingWhenARetryWaits() {
        val harness = Harness(onWorker = true)
        harness.receive(hello("js-1"))
        harness.run()
        harness.takeWire()
        harness.core.backlogCountLimit = 1
        harness.receive(answer(1, -32004))
        harness.receive("{")
        harness.run()
        assertEquals(listOf(READY, ping(2)), harness.takeWire())
    }

    private companion object {
        const val ORIGIN = "https://app.example"
        const val READY = """{"event":"slimbridge.ready"}"""

        fun hello(id: String) = """{"id":"$id","method":"slimbridge.hello","params":{"versions":[1]}}"""

        fun helloResult(id: String) = """{"id":"$id","result":{"version":1}}"""

        fun ping(number: Int) = """{"id":"native-ping-$number","method":"slimbridge.ping"}"""

        fun answer(number: Int, code: Int) = """{"id":"native-ping-$number","error":{"code":$code,"message":"m"}}"""

        fun event(name: String) = """{"event":"$name"}"""
    }
}
