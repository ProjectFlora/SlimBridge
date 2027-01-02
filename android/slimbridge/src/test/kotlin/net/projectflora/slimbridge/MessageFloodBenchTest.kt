package net.projectflora.slimbridge

import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/**
 * Measures how long a flood of maximum-size messages keeps the main thread
 * busy (#330): 100 messages of each shape of #316, from an origin that is not
 * allowed, parsed on that thread (as before #330) and on the parse thread. It
 * runs on the JVM of the unit tests, not on a device.
 *
 * Set `SLIMBRIDGE_FLOOD_BENCH=1` to run it. It prints the numbers and asserts
 * nothing about time. The results are in docs/threat-model.md ("Message
 * flooding").
 */
class MessageFloodBenchTest {
    /** A thread that runs the tasks given to it in order, as the main thread does, and times them. */
    private class MainThread : Executor {
        private val executor = Executors.newSingleThreadExecutor()
        var longest = 0L
        var busy = 0L

        override fun execute(task: Runnable) = executor.execute {
            val start = System.nanoTime()
            task.run()
            val time = System.nanoTime() - start
            busy += time
            longest = maxOf(longest, time)
        }

        fun runAndWait(task: () -> Unit) {
            executor.submit(task).get()
        }

        fun shutdown() = executor.shutdown()
    }

    @Test
    fun mainThreadTimeOfAFlood() {
        assumeTrue("Set SLIMBRIDGE_FLOOD_BENCH=1 to run it", System.getenv("SLIMBRIDGE_FLOOD_BENCH") == "1")
        for ((name, message) in shapes) {
            measure(name, message, onParseThread = false)
            measure(name, message, onParseThread = true)
        }
    }

    private fun measure(name: String, message: (Int) -> String, onParseThread: Boolean) {
        val main = MainThread()
        val parse = Executors.newSingleThreadExecutor()
        val core = BridgeCore(LIMIT, null, main, { _, _ -> ScheduledCall { } }, if (onParseThread) parse else null)
        // Nothing is dropped: every message of the flood is parsed.
        core.backlogSizeLimit = Long.MAX_VALUE
        val page = Any()

        fun flood(messages: List<String>, answers: Int) {
            val done = CountDownLatch(answers)
            for (text in messages) {
                main.execute { core.receive(text, true, "https://untrusted.example", page) { done.countDown() } }
            }
            done.await()
            main.runAndWait { }
        }

        // The hello result, the ping, and the ready signal.
        flood(listOf("""{"id":"js-0","method":"slimbridge.hello","params":{"versions":[1]}}"""), 3)
        val warmUp = List(WARM_UP) { message(it) }
        val messages = List(FLOOD_COUNT) { message(WARM_UP + it) }
        for (text in messages) assertTrue(text.length in LIMIT - 200..LIMIT)
        flood(warmUp, WARM_UP)
        main.runAndWait {
            main.longest = 0
            main.busy = 0
        }
        val start = System.nanoTime()
        flood(messages, FLOOD_COUNT)
        val total = System.nanoTime() - start
        println(
            "[flood-bench] %s, parsed %s: main thread busy %.1f ms in total, %.2f ms at most at a time; flood handled in %.0f ms".format(
                name,
                if (onParseThread) "on the parse thread" else "in place",
                main.busy / 1e6,
                main.longest / 1e6,
                total / 1e6,
            ),
        )
        main.shutdown()
        parse.shutdown()
    }

    private companion object {
        const val LIMIT = ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE
        const val FLOOD_COUNT = 100
        const val WARM_UP = 20

        /** The three shapes of #316, each at or just under the size limit. */
        val shapes = listOf<Pair<String, (Int) -> String>>(
            "one long string" to { id -> fill(id, "{\"s\":\"", "\"}", "") { "a" } },
            "list of small objects" to { id ->
                fill(id, "{\"items\":[", "]}", ",") { i ->
                    "{\"name\":\"item-${"$i".padStart(5, '0')}\",\"value\":${100_000 + i},\"active\":true}"
                }
            },
            "one object with many members" to { id ->
                fill(id, "{", "}", ",") { i -> "\"m${"$i".padStart(5, '0')}\":\"${"v".repeat(90)}\"" }
            },
        )

        fun fill(id: Int, open: String, close: String, separator: String, item: (Int) -> String): String {
            val text = StringBuilder(LIMIT)
            text.append("{\"id\":\"flood-").append(id).append("\",\"method\":\"math.add\",\"params\":").append(open)
            val room = LIMIT - close.length - 1
            var i = 0
            while (true) {
                val next = (if (i == 0) "" else separator) + item(i)
                if (text.length + next.length > room) break
                text.append(next)
                i++
            }
            return text.append(close).append('}').toString()
        }
    }
}
