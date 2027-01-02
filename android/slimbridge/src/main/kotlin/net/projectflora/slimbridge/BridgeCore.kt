//
// The protocol logic of the native side, without Android types, so that it
// runs in JVM unit tests. Bridge connects it to a WebView.
//

package net.projectflora.slimbridge

import java.time.Duration
import java.util.WeakHashMap
import java.util.concurrent.Executor
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine
import kotlin.coroutines.suspendCoroutine

/** A method handler: receives `params` (an empty object when absent) and returns the result. */
internal typealias Handler = suspend (params: JsonObject) -> JsonValue

/**
 * Schedules the timeout of a native call (spec section 9.3), so that the core
 * holds no Android types. [Bridge] implements it with the main looper.
 */
internal fun interface CallTimer {
    /** Runs [onTimeout] after about [delayMillis] milliseconds; the result cancels it. */
    fun schedule(delayMillis: Long, onTimeout: () -> Unit): ScheduledCall
}

/** A [CallTimer] task that has not run yet, for cancelling it. */
internal fun interface ScheduledCall {
    fun cancel()

    /** Whether its time has come, although it has not run yet: the main thread was busy. */
    fun isDue(): Boolean = false
}

/**
 * The native side of the protocol for one web view: answers the page's
 * requests, runs the handshake of each page (spec sections 11 and 13), and
 * delivers events and calls to the page over the page's reply proxy (spec
 * sections 6, 9.3, and 12).
 *
 * Every method runs on one thread, the main thread on Android. Handlers start
 * there; their results are handed back through [mainExecutor] before the
 * response is sent, wherever the handler resumed.
 *
 * @param mainExecutor runs completions on the thread that calls [receive].
 * @param callTimer schedules the timeout of a native call.
 * @param parseExecutor runs the parsing of the received messages, one at a time
 *   and in order: on a worker thread in [Bridge]. `null` (the default, for the
 *   tests) parses in place, and [receive] then applies the message before it
 *   returns.
 */
internal class BridgeCore(
    private val maxMessageSize: Int,
    private val onDiagnostic: ((Diagnostic) -> Unit)?,
    private val mainExecutor: Executor,
    private val callTimer: CallTimer,
    private val parseExecutor: Executor? = null,
) {
    /** Where a response or event for one page goes. */
    fun interface Reply {
        /** Sends [text] to the page. Exceptions are reported as [Diagnostic.Kind.DELIVERY_ERROR]. */
        fun send(text: String)
    }

    /**
     * Whether a page is known to be connected (spec section 13.4, "Connection
     * check"). It decides only whether application messages go out: how the
     * page's requests are answered depends on the handshake alone.
     */
    private enum class Connection {
        /** No hello result was sent in this page yet. */
        UNCHECKED,

        /** The answer to a ping is awaited, or the retry step waits. */
        CHECKING,

        /** The page showed that it is connected. */
        CONFIRMED,

        /** The check ended without a confirmation. */
        FAILED,
    }

    /** The handshake state of one page (spec section 13.4). */
    private class PageState {
        /** The version fixed by the first hello result, or `null` while the handshake is not complete. */
        var version: Int? = null

        /** The identity of the page (its reply proxy), or `null` before any page was seen. */
        var identity: Any? = null

        /**
         * Where this page's messages go: the reply proxy of its latest
         * main-frame message, or `null` before the page sent its first
         * message.
         */
        var reply: Reply? = null

        /**
         * The origin of the main-frame message that set [reply], or `null` for
         * an opaque origin. Native-to-JS delivery is checked against it (spec
         * section 12.1).
         */
        var origin: WebOrigin? = null

        /** Whether the page is known to be connected. */
        var connection = Connection.UNCHECKED

        /** The id of the latest ping while its answer is awaited. An answer to any other ping counts for nothing. */
        var pingId: String? = null

        /** The retries sent after a -32004 answer, until the page is confirmed: a hello does not reset them. */
        var checkRetries = 0

        /** The number of the latest retry step: an earlier one that still waits does nothing. */
        var retryStep = 0

        /** The events and calls waiting until the page is confirmed (spec section 13.6). */
        val queue = ArrayDeque<QueuedMessage>()

        /** The total UTF-8 size of the messages in [queue], in bytes, counted against the queue bound (spec section 13.6). */
        var queuedBytes: Long = 0

        /** The calls waiting for the page's response, by id (spec section 9.3). */
        val outstanding = HashMap<String, PendingCall>()

        /** The request id counter: starts over with each new page (spec section 7). */
        var nextRequestId = 0L

        /** Whether [flushQueue] is draining the queue, so messages made during it queue instead. */
        var flushing = false

        /** The messages received from the page and not handled yet (spec section 10.2). */
        val backlog = Backlog()
    }

    /**
     * The messages that wait to be parsed and applied (spec section 10.2): one
     * backlog for each page, and one for all subframes. A message counts from
     * when it is received until it is applied, parsed or not, so that parsed
     * messages cannot pile up while the main thread is busy.
     */
    private class Backlog {
        /** The number of waiting messages. */
        var count = 0

        /** The total UTF-8 size of the waiting messages, in bytes. */
        var bytes = 0L

        /**
         * Whether the page is gone: its messages are neither parsed nor applied
         * any more. The parse thread reads it.
         */
        @Volatile
        var discarded = false

        /** Whether a message was dropped unread since the latest ping: it could have been the answer. */
        var droppedMessage = false
    }

    /**
     * What the parse thread read from one message.
     *
     * @property value the message, or `null` when [error] says why it could not
     *   be parsed.
     * @property offeredVersions the versions a `slimbridge.hello` offers, or
     *   `null` when they are not valid or the message is another one. They are
     *   read off the main thread: a page of any origin may send a hello, with a
     *   list as long as the size limit allows.
     */
    private class ParsedMessage(
        val value: JsonValue?,
        val error: JsonParseException?,
        val offeredVersions: Set<Int>?,
    )

    /**
     * One message waiting in a page's queue (spec section 13.6).
     *
     * @property bytes its UTF-8 size, counted against the queue bound.
     * @property quietRefusal whether a refusal by the delivery allowlist is not
     *   reported: see [reportDeliveryRefusal].
     */
    private sealed class QueuedMessage(val bytes: Long, val quietRefusal: Boolean) {
        class Event(val name: String, val text: String, bytes: Long, quietRefusal: Boolean) : QueuedMessage(bytes, quietRefusal)
        class Call(val pending: PendingCall, bytes: Long, quietRefusal: Boolean) : QueuedMessage(bytes, quietRefusal)
    }

    /**
     * One call's record, both while it waits in the queue and while it is
     * outstanding: its request text and what settles it. A call settles once,
     * with its result, the page's error, its timeout (-32001), or Not connected
     * (-32004) when the page goes away or the bridge detaches.
     */
    private class PendingCall(
        val id: String,
        val method: String,
        val text: String,
        val timeoutMillis: Long,
        val continuation: Continuation<JsonValue>,
    ) {
        var page: PageState? = null
        var timer: ScheduledCall? = null
        var settled = false
    }

    private val handlers = HashMap<String, Handler>()

    /**
     * The origin allowlist of each module. A module without one is not callable
     * from any origin.
     */
    private val allowedOrigins = HashMap<String, OriginRule>()

    /**
     * The origin allowlist for native-to-JS delivery (spec section 12.1).
     * `null` (the default) is closed: no event or call reaches a page.
     */
    private var deliveryOrigins: OriginRule? = null

    /** Whether the diagnostics hook is handling a [reportDeliveryRefusal]. */
    private var reportingDeliveryRefusal = false

    /**
     * The pages seen, by their identity (on Android, the main frame's
     * `JavaScriptReplyProxy`, one per JavaScript context). Weak, so that the
     * state of a page that is gone is released with it.
     */
    private val pages = WeakHashMap<Any, PageState>()

    /**
     * The page native-to-JS messages go to: the one whose latest main-frame
     * message arrived last. Before any page was seen, a state that waits for
     * the first page: events and calls made then queue in it and are sent, in
     * order, once that page is confirmed (spec sections 13.4 and 13.6).
     */
    private var currentPage = PageState()

    /**
     * How many pages posted since the last [pageStarted] call (a page posts
     * when [receive] adopts its reply proxy as a new page), and whether
     * [pageStarted] has run at all. The two let [pageStarted] tell the page
     * the hook is about from the previous one, so that it does not retire the
     * page the hook is about when that page has already posted: see
     * [pageStarted].
     */
    private var pagesPostedSincePageStart = 0
    private var pageStartSeen = false

    /**
     * The origin rules of the channel ([setChannelOriginRules]), which decide
     * whether the page a [pageStarted] call announces can use the channel.
     */
    private var channelOriginRules = ChannelOriginRules(emptySet())

    /**
     * Whether the page the last [pageStarted] call announced can use the
     * channel. A page that cannot use the channel never posts, so when the
     * last call announced one and a page posted since, the page that posted
     * is the page the next call announces, and the next call keeps it: see
     * [pageStarted].
     */
    private var lastAnnouncedPageCanUseChannel = false

    private var detached = false

    /**
     * Conformance hold state, set by [holdReady] and released by [sendReady];
     * see those for what the hold does (conformance/README.md, "Late
     * attachment"). [readyRequested] remembers a [sendReady] that arrived
     * before the page had posted, so the ready signal is still sent once the
     * page's first message gives us a channel to deliver it over.
     */
    private var holdsReady = false
    private var readyRequested = false

    init {
        require(maxMessageSize >= ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE) {
            "maxMessageSize must be at least ${ProtocolRules.MINIMUM_MAX_MESSAGE_SIZE} bytes (spec section 10)"
        }
    }

    /**
     * The pre-handshake queue size bound (spec section 13.6): the larger of
     * 16 MiB and [maxMessageSize], so a message within the size limit always
     * fits in an empty queue. Tests lower it to fill a small queue; it is not a
     * public option.
     */
    var queueSizeLimit: Long = maxMessageSize.toLong().coerceAtLeast(ProtocolRules.QUEUE_SIZE_LIMIT)

    /**
     * The bound on the total size of the received messages that wait (spec
     * section 10.2): the larger of 16 MiB and [maxMessageSize]. Tests lower it;
     * it is not a public option.
     */
    var backlogSizeLimit: Long = queueSizeLimit

    /** The bound on the number of the received messages that wait (spec section 10.2). Tests lower it. */
    var backlogCountLimit: Int = ProtocolRules.BACKLOG_COUNT_LIMIT

    /** The total UTF-8 size of the current page's messages that wait, in bytes, for the tests. */
    val backlogByteCount: Long get() = currentPage.backlog.bytes

    /**
     * The waiting messages of subframes. They have a bound of their own, so an
     * embedded frame cannot use up the room of the page. The core does not know
     * which page a subframe belongs to, so they are not discarded with one:
     * that could drop messages of the new page. They are refused in any case.
     */
    private val subframeBacklog = Backlog()

    /**
     * Whether a queue-overflow drop is being reported (spec section 13.6). A
     * diagnostics hook that forwards every diagnostic to the page as an event
     * would otherwise reenter without end: the forwarded event meets the same
     * full queue and is dropped with another report, and the recursion ends in
     * a StackOverflowError the process cannot survive. As with the delivery
     * refusal on the other adapters, the drop made while an overflow report runs
     * is not reported again.
     */
    private var reportingQueueOverflow = false

    /** The same for an event dropped because the page is not connected. */
    private var reportingUnconnectedDrop = false

    /**
     * The number of the latest ping. It is never reset, so that a late answer
     * from an earlier page cannot match a ping to this one.
     */
    private var lastPingNumber = 0L

    /** Whether the current page is known to be connected, for the tests. */
    val isPageConfirmed: Boolean get() = currentPage.connection == Connection.CONFIRMED

    /** Whether the connection check of the current page failed, for the tests. */
    val hasCheckFailed: Boolean get() = currentPage.connection == Connection.FAILED

    /**
     * The total UTF-8 size of the current page's queued messages, in bytes
     * (spec section 13.6). Tests read this to check the queue bound's
     * accounting: that the total goes up as messages join and down as they leave.
     */
    val queuedByteCount: Long get() = currentPage.queuedBytes

    fun register(method: String, handler: Handler) {
        if (!ProtocolRules.isValidName(method)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.INVALID_NAME,
                method,
                "Not a valid method name: $method",
            )
        }
        if (method.startsWith(ProtocolRules.RESERVED_PREFIX)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.RESERVED_NAME,
                method,
                "The slimbridge module is reserved: $method",
            )
        }
        if (method in handlers) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.ALREADY_REGISTERED,
                method,
                "A handler is already registered for $method",
            )
        }
        handlers[method] = handler
    }

    fun unregister(method: String): Boolean = handlers.remove(method) != null

    /**
     * Replaces the origin allowlist of [module]: the origins whose main frames
     * may call its methods. A module without an allowlist is not callable from
     * any origin.
     *
     * @throws BridgeRegistrationException with [BridgeRegistrationException.Reason.INVALID_MODULE]
     *   when [module] is not one lowerCamelCase segment, with
     *   [BridgeRegistrationException.Reason.RESERVED_NAME] for `slimbridge`,
     *   or with [BridgeRegistrationException.Reason.INVALID_ORIGIN] when an
     *   entry of [allowed] is not an origin. Nothing changes then.
     */
    fun setAllowedOrigins(module: String, allowed: AllowedOrigins) {
        if (!ProtocolRules.isValidModuleName(module)) {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.INVALID_MODULE,
                module,
                "Not a valid module name: $module",
            )
        }
        if (module == "slimbridge") {
            throw BridgeRegistrationException(
                BridgeRegistrationException.Reason.RESERVED_NAME,
                module,
                "The slimbridge module is reserved: $module",
            )
        }
        allowedOrigins[module] = parseRule(allowed)
    }

    /** Parses [allowed], or throws the [BridgeRegistrationException] of its first invalid entry. */
    private fun parseRule(allowed: AllowedOrigins): OriginRule = try {
        OriginRule.parse(allowed)
    } catch (error: BridgeOriginException) {
        throw BridgeRegistrationException(
            BridgeRegistrationException.Reason.INVALID_ORIGIN,
            error.entry,
            error.message ?: "Not a valid origin: ${error.entry}",
        )
    }

    /** Removes the origin allowlist of [module]: no origin may call it. Returns whether it had one. */
    fun removeAllowedOrigins(module: String): Boolean = allowedOrigins.remove(module) != null

    /**
     * Replaces the origin allowlist for native-to-JS delivery (spec section
     * 12.1). The check applies where a message is sent: a message queued
     * before the page is confirmed is checked when the queue is
     * flushed, so an allowlist set later still covers it.
     *
     * @throws BridgeRegistrationException with
     *   [BridgeRegistrationException.Reason.INVALID_ORIGIN] when an entry of
     *   [allowed] is not an origin. Nothing changes then.
     */
    fun setDeliveryAllowedOrigins(allowed: AllowedOrigins) {
        deliveryOrigins = parseRule(allowed)
    }

    /** Removes the delivery allowlist: no event or call reaches a page. Returns whether there was one. */
    fun removeDeliveryAllowedOrigins(): Boolean {
        val had = deliveryOrigins != null
        deliveryOrigins = null
        return had
    }

    /**
     * Stops answering: later messages are ignored, and handlers still running
     * get no reply. The current page's queued and outstanding calls are
     * rejected with Not connected (-32004), as when the page goes away, since
     * their responses can no longer arrive; its queued events are dropped and
     * reported. Later calls fail with -32004 and later events are dropped
     * silently: an intentional detach is not a protocol problem.
     */
    fun detach() {
        detached = true
        subframeBacklog.discarded = true
        pages.clear()
        val gone = currentPage
        currentPage = PageState()
        leavePage(gone, "the bridge was detached")
    }

    /**
     * Sets the origin rules of the channel: the rules [Bridge.attach] passes
     * to `WebViewCompat.addWebMessageListener`. [pageStarted] matches the URL
     * it is given against them, to tell whether the page it announces can use
     * the channel. A rule in no form of the syntax matches no page.
     */
    fun setChannelOriginRules(rules: Set<String>) {
        channelOriginRules = ChannelOriginRules(rules)
    }

    /**
     * Tells the core that a new main-frame page began ([Bridge.pageStarted]):
     * the previous page is gone as far as the protocol is concerned, so its
     * outstanding and queued calls are rejected with -32004 and its queued
     * events are dropped and reported, exactly as when the page goes away on
     * the successor message's detection (spec section 13.6). Messages already
     * in flight from the previous page's channel are ignored afterwards: they
     * must not bring its state back as the current page (see [receive]).
     *
     * The platform does not document the order between a page's first message
     * and this call, so the page the hook is about may have posted already.
     * Retiring then would retire the page the hook is about, so the call
     * retires nothing when it cannot tell the announced page from a page that
     * posted since the previous call: on its first call, and when no page was
     * seen yet (the queue of the state that waits for the first page belongs
     * to the page about to arrive); when two or more pages posted since the
     * previous call; and when the previous call announced a page that cannot
     * use the channel ([url] matched none of the rules of
     * [setChannelOriginRules]) and a page posted since. Such a page never
     * posts, so the page that posted is the page this call announces, and it
     * stays with its calls and messages. A page that can use the channel but
     * never posted (one without the shim, an error page) keeps the
     * ambiguity: the call cannot tell it from the announced page, and retires
     * the page that posted (see [Bridge.pageStarted] for what a host then
     * sees). In the normal order (the previous page posted since the previous
     * call and the hook's page has not posted yet), it retires the previous
     * page. A no-op after a detach, like every other entry point.
     *
     * The received messages that still wait (spec section 10.2) follow their
     * page: those of a page that is retired are discarded, and those of a page
     * that stays, such as the hello of the announced page, are kept.
     *
     * @param url the web view's URL at the hook, which [Bridge.pageStarted]
     *   reads from the web view, or `null` when there is no page yet.
     */
    fun pageStarted(url: String?) {
        if (detached) return
        val firstCall = !pageStartSeen
        pageStartSeen = true
        val postedSinceLastCall = pagesPostedSincePageStart
        pagesPostedSincePageStart = 0
        val previousAnnouncedCanUseChannel = lastAnnouncedPageCanUseChannel
        lastAnnouncedPageCanUseChannel = channelOriginRules.allows(url)
        val gone = currentPage
        if (gone.identity == null) return
        if (firstCall || postedSinceLastCall >= 2) return
        // The previous hook announced a page that cannot use the channel: it
        // cannot have posted, so the page that posted since that call is the
        // page this call announces. Keep it, so its calls and messages work.
        if (!previousAnnouncedCanUseChannel && postedSinceLastCall >= 1) return
        // The new placeholder is in place before the old page is settled, as
        // in [receive] and [detach]: a call or event made from a diagnostic
        // callback during the settling belongs to the new placeholder, where
        // it waits for the first page, instead of being discarded with the
        // old state (or, for a call, never settling).
        currentPage = PageState()
        leavePage(gone, "the page went away")
    }

    /**
     * Handles one message from the page: adopts its page and checks its size
     * here, parses it on [parseExecutor], and applies it back on the main
     * thread, in the order the messages arrived (spec section 10.2).
     *
     * @param text the message, or `null` when it is not a string.
     * @param isMainFrame whether it came from the main frame.
     * @param origin the sending frame's origin as the platform reports it, or
     *   `null` for an opaque origin.
     * @param page the identity of the sending page (its reply proxy on
     *   Android). Only main-frame pages get handshake state.
     * @param reply sends a response or event back to that page.
     */
    fun receive(text: String?, isMainFrame: Boolean, origin: String?, page: Any, reply: Reply) {
        if (detached) return
        var state: PageState? = null
        var isNewPage = false
        if (isMainFrame) {
            val known = pages[page]
            if (known != null && known.identity == null) {
                // The page this proxy belonged to is gone: [pageStarted] or a
                // successor's first message retired it, and its state no
                // longer holds an identity. A message already in flight from
                // the proxy is ignored, like a message after [detach]: it must
                // not bring the retired state back as the current page, which
                // would strand the calls waiting in the state that replaced
                // it, and its successor would inherit the retired handshake.
                return
            }
            state = known
            if (state == null) {
                // A new identity is a new page. The state it takes over is the
                // one that waited for the first page; any other current page
                // has gone away (a navigation or a reload made a new context).
                state = if (currentPage.identity == null) currentPage else PageState()
                state.identity = page
                pages[page] = state
                val left = currentPage
                // The new page is in place before the old one is settled: a
                // call or event made from a diagnostic callback during the
                // settling belongs to the new page, where it waits for the
                // handshake, instead of being discarded with the old state
                // (or, for a call, never settling).
                currentPage = state
                isNewPage = true
                // The page posted: [pageStarted] counts it to tell the page
                // the hook is about from the previous one.
                pagesPostedSincePageStart++
                if (left !== state) leavePage(left, "the page went away")
            }
            currentPage = state
        }
        val senderOrigin = parseOrigin(origin)
        // The conformance hold (test only, see [holdReady]): while it is held,
        // record the page and its delivery channel, but answer nothing and send
        // no reactive ready, so the page's first hello goes unanswered. If the
        // harness already asked for ready ([sendReady]), this message gives us a
        // channel: release the hold and send ready now.
        if (holdsReady && state != null) {
            state.reply = reply
            state.origin = senderOrigin
            deliverReadyIfPossible()
            return
        }
        // The latest reply proxy is the page's delivery channel from now on,
        // and the origin it came with is the one delivery is checked against.
        state?.reply = reply
        state?.origin = senderOrigin
        val backlog = state?.backlog ?: subframeBacklog
        val size = acceptedSize(text, backlog)
        if (text != null && size != null) {
            backlog.count++
            backlog.bytes += size
            parse(text, backlog) { parsed ->
                // It counts until it is applied: a callback that runs a nested
                // loop can let more messages in meanwhile.
                try {
                    apply(parsed, state, senderOrigin, reply)
                } finally {
                    backlog.count--
                    backlog.bytes -= size
                }
                if (state != null) checkAgainAfterDrop(state)
                if (isNewPage) sendFirstReady(reply, backlog)
            }
        } else if (isNewPage) {
            // Dropped. Nothing of the new page waits before it, but messages of
            // subframes can: the signal does not overtake them.
            if (parseExecutor == null || subframeBacklog.count == 0) {
                sendFirstReady(reply, backlog)
            } else {
                parseExecutor.execute { mainExecutor.execute { sendFirstReady(reply, backlog) } }
            }
        }
    }

    /**
     * Sends the ready signal of a new page. The native side can reach a page
     * only once it has posted to the native side, so the signal (spec section
     * 13.4) goes out right after the page's first message was applied or
     * dropped: a page whose first message was its hello is already connected
     * and ignores it, and one that got it earlier would send a second hello.
     */
    private fun sendFirstReady(reply: Reply, backlog: Backlog) {
        // A diagnostic callback may have retired the page meanwhile.
        if (!backlog.discarded) send(reply, ProtocolRules.event("slimbridge.ready"))
    }

    /**
     * The size of [text] in bytes when it may join [backlog], or `null` when it
     * is dropped and reported: a message that is not a string, one over the
     * size limit, and one that does not fit (spec section 10.2).
     */
    private fun acceptedSize(text: String?, backlog: Backlog): Long? {
        if (text == null) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a message that is not a string")
            return null
        }
        val size = ProtocolRules.utf8Size(text)
        if (size > maxMessageSize) {
            report(Diagnostic.Kind.MESSAGE_TOO_LARGE, "Dropped a message of $size bytes; the limit is $maxMessageSize")
            return null
        }
        if (backlog.bytes + size > backlogSizeLimit || backlog.count >= backlogCountLimit) {
            backlog.droppedMessage = true
            report(
                Diagnostic.Kind.PARSE_QUEUE_FULL,
                "Dropped a message of $size bytes: ${backlog.count} messages of ${backlog.bytes} bytes already wait to be handled",
            )
            return null
        }
        return size
    }

    /**
     * Parses [text] on [parseExecutor] and hands the result to [apply] on the
     * main thread, unless [backlog] is discarded meanwhile.
     */
    private fun parse(text: String, backlog: Backlog, apply: (ParsedMessage) -> Unit) {
        if (parseExecutor == null) {
            apply(parseMessage(text))
            return
        }
        parseExecutor.execute {
            if (!backlog.discarded) {
                val parsed = parseMessage(text)
                mainExecutor.execute { if (!backlog.discarded) apply(parsed) }
            }
        }
    }

    /** Parses one message. It runs on the parse thread, so it uses no state of the core. */
    private fun parseMessage(text: String): ParsedMessage {
        val value = try {
            JsonParser.parse(text)
        } catch (error: JsonParseException) {
            return ParsedMessage(null, error, null)
        }
        val isHello = value is JsonObject && (value["method"] as? JsonString)?.value == HELLO_METHOD
        val offered = if (isHello) versions(((value as JsonObject)["params"] as? JsonObject)?.get("versions")) else null
        return ParsedMessage(value, null, offered)
    }

    /**
     * Conformance testing only (conformance/README.md, "Late attachment"):
     * arms the hold. While it is held, main-frame messages are recorded (the
     * page and its delivery channel are remembered) but not processed, and no
     * ready signal goes out, so the page's first hello goes unanswered. Arm it
     * before the page's first message; [sendReady] releases the hold.
     */
    fun holdReady() {
        holdsReady = true
        readyRequested = false
    }

    /**
     * Conformance testing only: asks for the ready signal the hold deferred.
     * When the page has already posted, `slimbridge.ready` goes out over its
     * delivery channel now and the hold is released; when no page has posted
     * yet, the request is remembered and the ready signal goes out over the
     * page's first message instead. Calling it again after the hold is released
     * does nothing.
     */
    fun sendReady() {
        if (!holdsReady) return
        readyRequested = true
        deliverReadyIfPossible()
    }

    /** Sends the deferred ready signal once the hold is armed, asked for, and a channel exists. */
    private fun deliverReadyIfPossible() {
        if (!holdsReady || !readyRequested) return
        val reply = currentPage.reply ?: return
        holdsReady = false
        readyRequested = false
        send(reply, ProtocolRules.event("slimbridge.ready"))
    }

    /** Applies the rows of spec section 11, in order, to one message. */
    private fun apply(parsed: ParsedMessage, page: PageState?, origin: WebOrigin?, reply: Reply) {
        val error = parsed.error
        if (error != null) {
            when (error.reason) {
                JsonParseException.Reason.SYNTAX ->
                    report(Diagnostic.Kind.PARSE_ERROR, "Dropped a message that is not valid JSON (-32700)", error)
                JsonParseException.Reason.DUPLICATE_MEMBER ->
                    report(Diagnostic.Kind.DUPLICATE_MEMBER, "Dropped a message with a duplicate member name", error)
                // Spec section 10: dropped like an oversized message. Not a
                // parse error: the text may be valid JSON.
                JsonParseException.Reason.TOO_DEEP ->
                    report(
                        Diagnostic.Kind.TOO_DEEP,
                        "Dropped a message nested deeper than ${JsonParser.MAX_DEPTH} levels",
                        error,
                    )
            }
            return
        }
        val value = parsed.value
        if (value !is JsonObject) {
            report(Diagnostic.Kind.NOT_AN_OBJECT, "Dropped a message whose top-level value is not an object")
            return
        }

        val hasEvent = "event" in value
        val hasResponse = "result" in value || "error" in value
        when {
            "method" in value ->
                processRequest(value, hasOtherKinds = hasEvent || hasResponse, parsed.offeredVersions, page, origin, reply)
            page == null -> report(Diagnostic.Kind.NOT_MAIN_FRAME, "Dropped a message from a frame other than the main frame")
            hasEvent -> processEvent(value, hasOtherKinds = hasResponse, page)
            hasResponse -> processResponse(value, page)
            else -> report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a message that matches no kind")
        }
    }

    private fun processRequest(
        message: JsonObject,
        hasOtherKinds: Boolean,
        offeredVersions: Set<Int>?,
        page: PageState?,
        origin: WebOrigin?,
        reply: Reply,
    ) {
        val id = (message["id"] as? JsonString)?.value
        if (id == null || !ProtocolRules.isValidId(id)) {
            report(Diagnostic.Kind.MISSING_ID, "Dropped a request without a valid id")
            return
        }
        if (hasOtherKinds) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_MESSAGE, "Invalid message: members of several kinds"))
            return
        }
        val method = (message["method"] as? JsonString)?.value
        if (method == null || !ProtocolRules.isValidName(method)) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_MESSAGE, "Invalid message: method is not a valid name"))
            return
        }
        val params = message["params"]
        if (params != null && params !is JsonObject) {
            sendError(reply, id, BridgeError(ErrorCode.INVALID_PARAMS, "Invalid params: params must be an object"))
            return
        }
        // Only the main frame is served, whatever its origin: the handshake
        // state belongs to the page. Checked before any method lookup (spec
        // section 9.2), hello included.
        if (page == null) {
            report(
                Diagnostic.Kind.NOT_MAIN_FRAME,
                "Answered a request from a frame other than the main frame (${origin ?: "null"}) with -32000",
            )
            sendError(
                reply,
                id,
                BridgeError(ErrorCode.ORIGIN_NOT_ALLOWED, "Origin not allowed: only the main frame may use the bridge"),
            )
            return
        }
        if (method == HELLO_METHOD) {
            hello(reply, id, offeredVersions, page)
            return
        }
        if (page.version == null) {
            sendError(reply, id, BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the handshake is not complete"))
            return
        }
        // The origin check comes before the method lookup (spec section 9.2),
        // so that a disallowed origin cannot learn which methods exist. The
        // `slimbridge` module is not subject to the allowlist (spec section
        // 13.3); the reserved names are answered with -32601 below.
        val isReserved = method.startsWith(ProtocolRules.RESERVED_PREFIX)
        // A page sends application requests only once it is connected, so this
        // one confirms it, even when it is refused below (spec section 13.4).
        if (!isReserved) {
            confirm(page)
            // A diagnostic callback may have retired the page while its queue
            // was sent.
            if (page.backlog.discarded) return
        }
        val allowed = allowedOrigins[ProtocolRules.moduleOf(method)]?.allows(origin) == true
        if (!isReserved && !allowed) {
            val originText = origin?.describe() ?: "null"
            report(
                Diagnostic.Kind.ORIGIN_NOT_ALLOWED,
                "Answered a request for $method from $originText with -32000: the origin is not allowed for the module ${ProtocolRules.moduleOf(method)}",
            )
            sendError(reply, id, BridgeError(ErrorCode.ORIGIN_NOT_ALLOWED, "Origin not allowed: $originText"))
            return
        }
        val handler = if (isReserved) null else handlers[method]
        if (handler == null) {
            sendError(reply, id, BridgeError(ErrorCode.METHOD_NOT_FOUND, "Method not found: $method"))
            return
        }
        dispatch(reply, id, handler, params ?: JsonObject.EMPTY)
    }

    /** Answers `slimbridge.hello` (spec sections 13.3 and 13.4). */
    private fun hello(reply: Reply, id: String, offered: Set<Int>?, page: PageState) {
        if (offered == null) {
            sendError(
                reply,
                id,
                BridgeError(
                    ErrorCode.INVALID_PARAMS,
                    "Invalid params: versions must be a non-empty array of unique positive integers",
                ),
            )
            return
        }
        val fixed = page.version
        if (fixed != null) {
            if (fixed in offered) {
                accept(reply, id, fixed, page)
            } else {
                sendError(reply, id, versionMismatch(listOf(fixed)))
            }
            return
        }
        val version = ProtocolRules.SUPPORTED_VERSIONS.filter { it in offered }.maxOrNull()
        if (version == null) {
            sendError(reply, id, versionMismatch(ProtocolRules.SUPPORTED_VERSIONS))
            return
        }
        page.version = version
        accept(reply, id, version, page)
    }

    /** Answers a hello with a hello result, and checks the connection (spec section 13.4). */
    private fun accept(reply: Reply, id: String, version: Int, page: PageState) {
        // The check starts before the result is sent: a message that a
        // diagnostic callback makes meanwhile joins the queue.
        page.connection = Connection.CHECKING
        page.pingId = null
        send(reply, ProtocolRules.successResponse(id, "{\"version\":$version}"))
        if (!page.backlog.discarded && page.connection == Connection.CHECKING && page.pingId == null) sendPing(page)
    }

    // The connection check (spec section 13.4)

    /** Sends a ping to [page]. From now on, only the answer to this one counts. */
    private fun sendPing(page: PageState) {
        val id = PING_ID_PREFIX + ++lastPingNumber
        // Recorded before the ping is sent: the delivery can fail at once.
        page.connection = Connection.CHECKING
        page.pingId = id
        page.backlog.droppedMessage = false
        val reply = page.reply
        val delivered = reply != null && send(reply, "{\"id\":\"$id\",\"method\":\"slimbridge.ping\"}")
        if (!delivered && page.pingId == id) failCheck(page)
    }

    /** Handles the answer to the latest ping of [page]: the [code] of its error, or `null` for a result. */
    private fun pingAnswered(page: PageState, code: Int?) {
        page.pingId = null
        // Only -32004 says that the page is not connected. A connected page
        // answers with another error, or a later version with a result.
        if (code != ErrorCode.NOT_CONNECTED) {
            confirm(page)
            return
        }
        if (page.checkRetries >= MAX_CHECK_RETRIES) {
            failCheck(page)
            return
        }
        val step = ++page.retryStep
        // The messages received before now are applied first: a hello among
        // them starts a newer check.
        if (parseExecutor == null) {
            retryCheck(page, step)
        } else {
            parseExecutor.execute { mainExecutor.execute { retryCheck(page, step) } }
        }
    }

    /**
     * Asks [page] to start its handshake again, and checks it again. Nothing
     * is sent when the page is gone or confirmed by now, or when a newer check
     * has started.
     */
    private fun retryCheck(page: PageState, step: Int) {
        if (page.backlog.discarded || step != page.retryStep) return
        if (page.connection != Connection.CHECKING || page.pingId != null) return
        // Counted here: a retry that is off was never made.
        page.checkRetries++
        page.reply?.let { send(it, ProtocolRules.event("slimbridge.ready")) }
        // The report of a failed delivery can have retired the page, or let a
        // hello in.
        if (!page.backlog.discarded && page.connection == Connection.CHECKING && page.pingId == null) sendPing(page)
    }

    /** [page] showed that it is connected: sends its queue first, in order. */
    private fun confirm(page: PageState) {
        if (page.connection != Connection.CHECKING && page.connection != Connection.FAILED) return
        page.connection = Connection.CONFIRMED
        page.pingId = null
        page.checkRetries = 0
        // A flush that is running goes on with what is left.
        if (!page.flushing) flushQueue(page)
    }

    /** [page] is not connected, or cannot be reached: nothing waits for it any more. */
    private fun failCheck(page: PageState) {
        page.connection = Connection.FAILED
        page.pingId = null
        val queue = page.queue.toList()
        page.queue.clear()
        page.queuedBytes = 0
        for (message in queue) {
            when (message) {
                is QueuedMessage.Call ->
                    if (!settleIfExpired(message.pending)) settle(message.pending, pageNotConnected())
                is QueuedMessage.Event -> reportUnconnectedDrop(message.name)
            }
        }
    }

    /**
     * Sends a new ping when a message of [page] was dropped unread while the
     * answer to the latest one was awaited, and none waits any more: the
     * dropped one could have been that answer.
     */
    private fun checkAgainAfterDrop(page: PageState) {
        val backlog = page.backlog
        if (!backlog.droppedMessage || backlog.count > 0 || backlog.discarded) return
        backlog.droppedMessage = false
        // Without a ping that is awaited, the retry step sends one anyway.
        if (page.connection == Connection.CHECKING && page.pingId != null) sendPing(page)
    }

    /** The error of a call to a page that did not turn out to be connected. */
    private fun pageNotConnected() = BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the page is not connected")

    /** Whether an application message to [page] goes out now, instead of joining the queue (spec section 13.6). */
    private fun sendsImmediately(page: PageState): Boolean = page.connection == Connection.CONFIRMED && !page.flushing

    /** The versions in a hello, or `null` unless they are a non-empty array of unique integers from 1 to 2147483647. */
    private fun versions(value: JsonValue?): Set<Int>? {
        if (value !is JsonArray || value.isEmpty()) return null
        val versions = HashSet<Int>()
        for (element in value) {
            val version = (element as? JsonNumber)?.toIntOrNull() ?: return null
            if (version < 1 || !versions.add(version)) return null
        }
        return versions
    }

    private fun versionMismatch(versions: List<Int>) = BridgeError(
        ErrorCode.UNSUPPORTED_PROTOCOL_VERSION,
        "Unsupported protocol version: no version in common",
        JsonObject("versions" to JsonArray(versions.map { JsonNumber.of(it) })),
    )

    private fun processEvent(message: JsonObject, hasOtherKinds: Boolean, page: PageState) {
        val name = (message["event"] as? JsonString)?.value
        if (hasOtherKinds || "id" in message || name == null || !ProtocolRules.isValidName(name)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped an invalid event")
            return
        }
        // `slimbridge.ready` is never sent to the native side: dropped as an
        // event with no listener (spec section 13.3).
        if (name == "slimbridge.ready") return
        if (page.version == null) {
            report(Diagnostic.Kind.RECEIVED_BEFORE_HANDSHAKE, "Dropped the event $name: the handshake is not complete")
            return
        }
        // As with a request: it confirms the page (spec section 13.4).
        if (!name.startsWith(ProtocolRules.RESERVED_PREFIX)) confirm(page)
        // There are no native event listeners, and `slimbridge.*` events never
        // reach the application: dropped silently (spec section 6).
    }

    private fun processResponse(message: JsonObject, page: PageState?) {
        val id = (message["id"] as? JsonString)?.value
        if (id == null || !ProtocolRules.isValidId(id)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response without a valid id")
            return
        }
        if (("result" in message) == ("error" in message)) {
            report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response with both result and error")
            return
        }
        val error = message["error"]
        if (error != null) {
            val valid = error is JsonObject &&
                (error["code"] as? JsonNumber)?.toIntOrNull() != null &&
                error["message"] is JsonString
            if (!valid) {
                report(Diagnostic.Kind.INVALID_MESSAGE, "Dropped a response with an invalid error object")
                return
            }
        }
        // The answer to a ping. Only the latest one counts: an older answer, or
        // one from before the page was confirmed, is dropped silently.
        if (id.startsWith(PING_ID_PREFIX)) {
            if (page != null && id == page.pingId) {
                pingAnswered(page, ((error as? JsonObject)?.get("code") as? JsonNumber)?.toIntOrNull())
            }
            return
        }
        // A response settles the native call it matches, and only a call of the
        // page that sent it (spec section 12: each side matches responses only
        // against its own outstanding requests).
        val pending = page?.outstanding?.get(id)
        if (pending == null) {
            report(Diagnostic.Kind.UNKNOWN_RESPONSE, "Dropped a response that matches no outstanding request: $id")
            return
        }
        if (error != null) {
            val err = error as JsonObject
            settle(
                pending,
                BridgeError(
                    code = (err["code"] as JsonNumber).toIntOrNull()!!,
                    message = (err["message"] as JsonString).value,
                    data = err["data"],
                ),
            )
        } else {
            settle(pending, message["result"] ?: JsonNull)
        }
    }

    /** Runs [handler] and answers with its result or error once it finishes. */
    private fun dispatch(reply: Reply, id: String, handler: Handler, params: JsonObject) {
        val completion = Continuation<JsonValue>(EmptyCoroutineContext) { result ->
            // The handler may resume on any thread; the reply goes out from
            // the main thread, in the order the handlers finish.
            mainExecutor.execute {
                if (detached) return@execute
                result.fold(
                    onSuccess = { value -> sendResult(reply, id, value) },
                    onFailure = { error ->
                        if (error is BridgeError) {
                            sendError(reply, id, error)
                        } else {
                            report(Diagnostic.Kind.HANDLER_ERROR, "The handler of a request threw; answered with -32603", error)
                            sendError(reply, id, BridgeError(ErrorCode.INTERNAL_ERROR, "Internal error"))
                        }
                    },
                )
            }
        }
        // An exception thrown before the handler's first suspension reaches
        // the completion as a failure too.
        handler.startCoroutine(params, completion)
    }

    // Responses

    private fun sendResult(reply: Reply, id: String, value: JsonValue) {
        val response = StringBuilder("{\"id\":").append(JsonWriter.quoted(id)).append(",\"result\":")
        // The response object adds one level and its closing brace.
        when (writeBounded(value, response, JsonParser.MAX_DEPTH - 1, closing = 1)) {
            JsonWriter.Outcome.WRITTEN -> send(reply, response.append('}').toString())
            JsonWriter.Outcome.TOO_DEEP -> tooLarge(reply, id, "result", "nests deeper than ${JsonParser.MAX_DEPTH} levels")
            JsonWriter.Outcome.TOO_LARGE -> tooLarge(reply, id, "result", "exceeds $maxMessageSize bytes")
        }
    }

    private fun sendError(reply: Reply, id: String, error: BridgeError) {
        val response = StringBuilder("{\"id\":").append(JsonWriter.quoted(id))
            .append(",\"error\":{\"code\":").append(error.code).append(",\"message\":")
        val data = error.data
        // The message is written within the budget too, keeping room for the
        // two closing braces, so a huge message costs no more than the limit.
        val messageBudget = maxMessageSize - ProtocolRules.utf8Size(response) - 2
        val outcome = if (JsonWriter.writeString(error.message, response, messageBudget) < 0) {
            JsonWriter.Outcome.TOO_LARGE
        } else if (data == null) {
            JsonWriter.Outcome.WRITTEN
        } else {
            response.append(",\"data\":")
            // The error object and the response add two levels and two closing braces.
            writeBounded(data, response, JsonParser.MAX_DEPTH - 2, closing = 2)
        }
        when (outcome) {
            JsonWriter.Outcome.WRITTEN -> send(reply, response.append("}}").toString())
            JsonWriter.Outcome.TOO_DEEP -> tooLarge(reply, id, "error", "nests deeper than ${JsonParser.MAX_DEPTH} levels")
            JsonWriter.Outcome.TOO_LARGE -> tooLarge(reply, id, "error", "exceeds $maxMessageSize bytes")
        }
    }

    /**
     * Writes [value] after the start of a response in [response], within the
     * size limit for the whole response (spec section 10.1), counting the
     * [closing] bytes still to come. Writing stops as soon as the limit is
     * passed, so a value that is large only as text never fills the memory.
     */
    private fun writeBounded(value: JsonValue, response: StringBuilder, maxDepth: Int, closing: Int): JsonWriter.Outcome {
        val budget = maxMessageSize - ProtocolRules.utf8Size(response) - closing
        if (budget < 0) return JsonWriter.Outcome.TOO_LARGE
        return JsonWriter.write(value, response, maxDepth, budget)
    }

    /** Answers with -32003 in place of a response over the size or depth limit (spec section 10.1). */
    private fun tooLarge(reply: Reply, id: String, what: String, why: String) {
        report(Diagnostic.Kind.RESPONSE_TOO_LARGE, "The $what for $id $why; answered with -32003")
        val replacement = BridgeError(ErrorCode.MESSAGE_TOO_LARGE, "Message too large: the $what $why")
        send(reply, ProtocolRules.errorResponse(id, replacement))
    }

    /** Sends [text], and returns whether the transport took it. A failure is reported. */
    private fun send(reply: Reply, text: String): Boolean {
        // A diagnostic callback may have detached the bridge while this
        // message was being processed: nothing goes out after a detach.
        if (detached) return false
        try {
            reply.send(text)
            return true
        } catch (error: RuntimeException) {
            report(Diagnostic.Kind.DELIVERY_ERROR, "A message to the page could not be delivered", error)
            return false
        }
    }

    /**
     * Parses the origin the platform reports for the sending frame, or returns
     * `null` for an opaque origin (an empty scheme or host, such as a page
     * loaded without a base URL). The platform reports the origin as
     * `scheme://host` or `scheme://host:port`; it is parsed with the same
     * rules as an entry of an allowlist, so the two compare exactly. An origin
     * the platform reports in another form (an opaque origin, for example) is
     * treated as opaque: it matches no entry, and only
     * [AllowedOrigins.AnyOrigin] allows it.
     */
    private fun parseOrigin(text: String?): WebOrigin? {
        if (text.isNullOrEmpty()) return null
        return WebOrigin.parse(text)
    }

    private fun report(kind: Diagnostic.Kind, message: String, cause: Throwable? = null) {
        try {
            onDiagnostic?.invoke(Diagnostic(kind, message, cause))
        } catch (_: RuntimeException) {
            // A bad message must never stop the receiver (spec section 11):
            // a callback that throws neither skips the response that follows
            // the report nor escapes into the WebView's message callback.
        }
    }

    /**
     * Reports the drop of [event] because the pre-handshake queue is full (spec
     * section 13.6). The drop of a message the diagnostics hook made while an
     * overflow report runs is not reported: the hook's event meets the same full
     * queue, and reporting its drop too would reenter without end, as with the
     * delivery refusal on the other adapters.
     */
    private fun reportQueueOverflow(event: String) {
        if (reportingQueueOverflow) return
        reportingQueueOverflow = true
        try {
            report(
                Diagnostic.Kind.EVENT_DROPPED,
                "Dropped the event $event: the pre-handshake queue is full",
            )
        } finally {
            reportingQueueOverflow = false
        }
    }

    /**
     * Reports the drop of [event] because the page did not turn out to be
     * connected (spec section 13.4). The drop of an event that the diagnostics
     * hook made while this report runs is not reported, for the same reason as
     * in [reportQueueOverflow].
     */
    private fun reportUnconnectedDrop(event: String) {
        if (reportingUnconnectedDrop) return
        reportingUnconnectedDrop = true
        try {
            report(Diagnostic.Kind.EVENT_DROPPED, "Dropped the event $event: the page is not connected")
        } finally {
            reportingUnconnectedDrop = false
        }
    }

    // Sending (native → JS), spec sections 6, 9.3, and 12

    /**
     * Sends an event to the page (spec section 6). It is fire and forget: it
     * returns when the event is queued or handed to the page's reply proxy,
     * not when the page received it. An event made before the page is confirmed
     * to be connected waits in the queue and is sent, in order, once it is
     * (spec sections 13.4 and 13.6). After a detach, the event is dropped
     * silently: an intentional detach is not a protocol problem. An event to
     * a page whose origin the delivery allowlist does not allow is dropped and
     * reported (spec section 12.1).
     *
     * @param event a valid, non-reserved event name (spec section 8).
     * @param data the payload; `null` omits the `data` member, and [JsonNull]
     *   sends an explicit `null` (spec section 6).
     * @throws IllegalArgumentException when [event] is not a valid name, or is
     *   in the reserved `slimbridge` module.
     * @throws BridgeError with -32003 (Message too large) when the event is
     *   over the size limit or nests deeper than the depth limit (spec
     *   section 10.1), reported as [Diagnostic.Kind.EVENT_TOO_LARGE].
     */
    fun emit(event: String, data: JsonValue? = null) {
        requireName(event, "event")
        if (detached) return
        val text = ProtocolRules.event(event, data, maxMessageSize.toLong())
        if (text == null) {
            report(
                Diagnostic.Kind.EVENT_TOO_LARGE,
                "Did not send the event $event: it is over $maxMessageSize bytes or nests deeper than ${JsonParser.MAX_DEPTH} levels",
            )
            throw BridgeError(ErrorCode.MESSAGE_TOO_LARGE, "Message too large: the event exceeds $maxMessageSize bytes")
        }
        val page = currentPage
        if (page.connection == Connection.FAILED) {
            reportUnconnectedDrop(event)
            return
        }
        if (sendsImmediately(page)) {
            if (deliveryAllowed(page)) {
                page.reply?.let { send(it, text) }
            } else {
                reportDeliveryRefusal("the event $event", page)
            }
        } else {
            val size = ProtocolRules.utf8Size(text)
            if (page.queuedBytes + size > queueSizeLimit) {
                reportQueueOverflow(event)
                return
            }
            page.queuedBytes += size
            page.queue.addLast(QueuedMessage.Event(event, text, size, isQuietRefusal(page)))
        }
    }

    /**
     * Runs a method the page registered (with `SlimBridge.bridge.handle`), and
     * returns its result (spec sections 4, 9.3, and 12). The request is sent
     * when the page is confirmed to be connected; a call made before that
     * waits in the queue and is sent, in order, once it is (spec sections 13.4
     * and 13.6). Its timeout runs from when the call was made, even while
     * it is still queued.
     *
     * @param method a valid, non-reserved method name (spec section 8).
     * @param params the `params` object, or `null` for none (spec section 4).
     * @param timeout how long to wait for the response. `null` uses the 30
     *   second default; [Duration.ZERO] disables the timeout.
     * @return the page's `result`, which may be [JsonNull].
     * @throws IllegalArgumentException when [method] is not a valid name, is in
     *   the reserved `slimbridge` module, or [timeout] is negative.
     * @throws BridgeError with -32003 (Message too large) when the request is
     *   over the size limit or nests too deep, with -32001 (Timeout) when the
     *   timeout ends, with the page's error object when it answers with one,
     *   and with -32004 (Not connected) when the page goes away, the request
     *   was not delivered, or the delivery allowlist does not allow the page's
     *   origin (spec section 12.1).
     *
     * Cancelling the calling coroutine does not settle the call: the platform
     * coroutine API available here offers no cancellable suspension, so the
     * call is settled by its timeout, the page going away, or a detach instead.
     * Bound the wait with [timeout] rather than with coroutine cancellation.
     */
    suspend fun call(method: String, params: JsonObject?, timeout: Duration?): JsonValue {
        requireName(method, "method")
        val timeoutMillis = resolveTimeoutMillis(timeout)
        // A detached bridge sends nothing, so a request could never be
        // answered: fail it now instead of queuing it for a handshake that
        // cannot come.
        if (detached) throw BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the bridge was detached")
        return suspendCoroutine { continuation ->
            val page = currentPage
            val id = ProtocolRules.REQUEST_ID_PREFIX + ++page.nextRequestId
            val text = ProtocolRules.request(id, method, params, maxMessageSize.toLong())
            if (text == null) {
                continuation.resumeWith(
                    Result.failure(
                        BridgeError(ErrorCode.MESSAGE_TOO_LARGE, "Message too large: the request exceeds $maxMessageSize bytes"),
                    ),
                )
                return@suspendCoroutine
            }
            if (page.connection == Connection.FAILED) {
                continuation.resumeWith(Result.failure(pageNotConnected()))
                return@suspendCoroutine
            }
            // The queue bound (spec section 13.6): a call that would join the
            // queue but does not fit rejects with -32004, before any timeout
            // task or queue entry is created for it.
            val willQueue = !sendsImmediately(page)
            var queuedSize = 0L
            if (willQueue) {
                queuedSize = ProtocolRules.utf8Size(text)
                if (page.queuedBytes + queuedSize > queueSizeLimit) {
                    continuation.resumeWith(
                        Result.failure(
                            BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the pre-handshake queue is full"),
                        ),
                    )
                    return@suspendCoroutine
                }
            }
            // Refused before the call is registered: no timeout starts for a
            // request that is never sent. A queued call is checked when the
            // queue is flushed instead.
            if (!willQueue && !deliveryAllowed(page)) {
                reportDeliveryRefusal("the request $id ($method)", page)
                continuation.resumeWith(Result.failure(deliveryRefused()))
                return@suspendCoroutine
            }
            val pending = PendingCall(id, method, text, timeoutMillis, continuation)
            pending.page = page
            if (timeoutMillis > 0) {
                pending.timer = callTimer.schedule(timeoutMillis) { settle(pending, timeoutError(pending)) }
            }
            if (!willQueue) {
                page.outstanding[id] = pending
                sendCall(page, pending)
            } else {
                page.queuedBytes += queuedSize
                page.queue.addLast(QueuedMessage.Call(pending, queuedSize, isQuietRefusal(page)))
            }
        }
    }

    /** Whether the delivery allowlist allows an event or a call to reach [page] (spec section 12.1). */
    private fun deliveryAllowed(page: PageState): Boolean = deliveryOrigins?.allows(page.origin) == true

    /** The error of a call that the delivery allowlist refuses. */
    private fun deliveryRefused() =
        BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the page's origin is not allowed for delivery")

    /**
     * Reports that the delivery allowlist refused [what] for [page].
     *
     * A message the diagnostics hook makes while it handles this report is
     * refused too, but not reported again: a hook that sends each diagnostic
     * to the page would otherwise call itself without end, or, while the queue
     * is flushed, add a new message for each one refused (see
     * [isQuietRefusal]).
     */
    private fun reportDeliveryRefusal(what: String, page: PageState) {
        if (reportingDeliveryRefusal) return
        reportingDeliveryRefusal = true
        try {
            report(
                Diagnostic.Kind.DELIVERY_ORIGIN_NOT_ALLOWED,
                "Did not deliver $what to the page: its origin (${page.origin?.describe() ?: "null"}) is not allowed for delivery",
            )
        } finally {
            reportingDeliveryRefusal = false
        }
    }

    /**
     * Whether a message queued on [page] now must not be reported if it is
     * refused: the diagnostics hook made it while it handles a refusal of the
     * running flush, which reaches the message after the hook has returned.
     */
    private fun isQuietRefusal(page: PageState): Boolean = reportingDeliveryRefusal && page.flushing

    /** Settles [pending] with the page's [value] (a successful response). */
    private fun settle(pending: PendingCall, value: JsonValue) {
        settle(pending, Result.success(value))
    }

    /** Settles [pending] with [error] (the page's error, a timeout, or a gone page). */
    private fun settle(pending: PendingCall, error: Throwable) {
        settle(pending, Result.failure(error))
    }

    /**
     * Settles [pending] once, with [result], and stops tracking it. Later
     * settlements (a late response, a timeout that races the answer) are
     * ignored, so a call settles exactly once.
     */
    private fun settle(pending: PendingCall, result: Result<JsonValue>) {
        if (pending.settled) return
        pending.settled = true
        pending.timer?.cancel()
        pending.timer = null
        untrack(pending)
        pending.continuation.resumeWith(result)
    }

    private fun timeoutError(pending: PendingCall) =
        BridgeError(ErrorCode.TIMEOUT, "Timeout: no response within ${pending.timeoutMillis}ms")

    /**
     * Settles the queued call [pending] when its timeout has ended but has not
     * run yet (spec section 9.3). Returns whether it did.
     */
    private fun settleIfExpired(pending: PendingCall): Boolean {
        if (pending.timer?.isDue() != true) return false
        settle(pending, timeoutError(pending))
        return true
    }

    /** Removes [pending] from its page's outstanding calls and queue. */
    private fun untrack(pending: PendingCall) {
        val page = pending.page ?: return
        if (page.outstanding[pending.id] === pending) page.outstanding.remove(pending.id)
        val index = page.queue.indexOfFirst { it is QueuedMessage.Call && it.pending === pending }
        if (index >= 0) page.queuedBytes -= page.queue.removeAt(index).bytes
    }

    /**
     * Sends the whole queue of [page], in order, once it is confirmed
     * (spec section 13.6). Each message is checked against the delivery
     * allowlist when it leaves the queue (spec section 12.1): a refused event
     * is dropped, a refused call is settled with -32004, and both are reported.
     * What is left stays in the queue when a hello starts a new check
     * meanwhile, which a diagnostic callback with a nested loop can let in.
     */
    private fun flushQueue(page: PageState) {
        page.flushing = true
        try {
            while (page.connection == Connection.CONFIRMED && page.queue.isNotEmpty()) {
                val message = page.queue.removeFirst()
                page.queuedBytes -= message.bytes
                if (message is QueuedMessage.Call && settleIfExpired(message.pending)) continue
                val allowed = deliveryAllowed(page)
                when (message) {
                    is QueuedMessage.Event -> if (allowed) {
                        page.reply?.let { send(it, message.text) }
                    } else if (!message.quietRefusal) {
                        reportDeliveryRefusal("the event ${message.name}", page)
                    }
                    is QueuedMessage.Call -> {
                        val pending = message.pending
                        if (allowed) {
                            page.outstanding[pending.id] = pending
                            sendCall(page, pending)
                        } else {
                            if (!message.quietRefusal) {
                                reportDeliveryRefusal("the request ${pending.id} (${pending.method})", page)
                            }
                            settle(pending, deliveryRefused())
                        }
                    }
                }
            }
        } finally {
            page.flushing = false
        }
    }

    /**
     * Settles what [gone] left behind (spec section 13.6): its outstanding and
     * queued calls are rejected with -32004, since the page can no longer
     * answer them, and its queued events are dropped and reported.
     */
    private fun leavePage(gone: PageState, reason: String) {
        gone.backlog.discarded = true
        val notConnected = BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: $reason")
        for (pending in gone.outstanding.values.toList()) {
            settle(pending, notConnected)
        }
        gone.outstanding.clear()
        for (message in gone.queue.toList()) {
            when (message) {
                is QueuedMessage.Call -> settle(message.pending, notConnected)
                is QueuedMessage.Event -> report(Diagnostic.Kind.EVENT_DROPPED, "Dropped the event ${message.name}: $reason")
            }
        }
        gone.queue.clear()
        // The state of a gone page keeps no reference to its reply proxy any
        // more: the proxy is the pages map's key, and a map value that still
        // referenced the key would keep the entry, and the whole page state
        // with it, alive in the weak map forever. Delivery ends with the page.
        gone.identity = null
        gone.reply = null
    }

    /** Sends a call's request to [page], settling it with -32004 if it cannot be delivered. */
    private fun sendCall(page: PageState, pending: PendingCall) {
        val reply = page.reply
        if (reply == null || detached) {
            settle(pending, BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the message was not delivered to the page"))
            return
        }
        try {
            reply.send(pending.text)
        } catch (error: RuntimeException) {
            report(Diagnostic.Kind.DELIVERY_ERROR, "A message to the page could not be delivered", error)
            settle(pending, BridgeError(ErrorCode.NOT_CONNECTED, "Not connected: the message was not delivered to the page"))
        }
    }

    /** Requires [name] to be a valid, non-reserved method or event name (spec section 8). */
    private fun requireName(name: String, what: String) {
        require(ProtocolRules.isValidName(name)) { "Not a valid $what name: $name" }
        require(!name.startsWith(ProtocolRules.RESERVED_PREFIX)) { "The slimbridge module is reserved: $name" }
    }

    /**
     * The call timeout in milliseconds: `null` is the 30 second default,
     * [Duration.ZERO] disables it (returns 0), and a positive timeout is at
     * least 1ms. A negative timeout is refused.
     */
    private fun resolveTimeoutMillis(timeout: Duration?): Long {
        if (timeout == null) return ProtocolRules.DEFAULT_CALL_TIMEOUT_MILLIS
        require(!timeout.isNegative) { "Timeout must not be negative" }
        if (timeout.isZero) return 0L
        return maxOf(1L, timeout.toMillis())
    }

    private companion object {
        /** The method of the page's handshake request (spec section 13.3). */
        const val HELLO_METHOD = "slimbridge.hello"

        const val PING_ID_PREFIX = "native-ping-"

        /**
         * How often a page that answers a ping with -32004 is asked to start
         * its handshake again (spec section 13.4).
         */
        const val MAX_CHECK_RETRIES = 3
    }
}
