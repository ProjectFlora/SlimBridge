//
// The protocol engine of the Apple adapter, without WebKit: it takes the text
// of a message from the page and returns the text of the reply, if any.
// `Bridge` connects it to WKWebView; the tests drive it directly.
//

import Foundation
import os

/// A clock the core uses for call deadlines (spec §9.3).
///
/// The production bridge uses `ContinuousClock`; the tests substitute one
/// they advance by hand, so that a deadline elapses deterministically.
protocol SlimBridgeClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(until deadline: ContinuousClock.Instant) async
}

extension ContinuousClock: SlimBridgeClock {
    func sleep(until deadline: ContinuousClock.Instant) async {
        try? await sleep(until: deadline, tolerance: nil)
    }
}

@MainActor
final class BridgeCore {
    /// A type-erased handler: takes `params` (absent is `nil`) and returns
    /// the JSON text of the result. Throws a ``BridgeError`` to answer with it.
    typealias Handler = @Sendable (JSONValue?) async throws -> String

    /// Delivers one message to the page (native → JS).
    ///
    /// `Bridge` sets it in `install()`, backed by
    /// `WKWebView.callAsyncJavaScript`; the tests set it to a stub.
    /// `callId` is the ID of the request the message carries, or `nil` for
    /// events, `slimbridge.ready`, and `slimbridge.ping`.
    /// `failOnMissingReceiver` tells the delivery script to report a failed
    /// delivery when the page has no receive function. It is `true` for calls,
    /// application events, pings, and the hello result: a connected page that lost
    /// its receiver must not make a request wait for its timeout, or forever,
    /// instead of settling with -32004, and a hello result that did not reach
    /// the page goes back as the reply instead. It is `false` for
    /// `slimbridge.ready`: the page's own hello completes the handshake
    /// without the delivery channel, so a receiver that is not there yet is
    /// not a failure.
    /// `completion` runs on the main actor when the delivery finishes, with
    /// `false` and the error when the page did not receive the message.
    var deliver: (@MainActor (String, String?, Bool, @escaping @MainActor (Bool, (any Error)?) -> Void) -> Void)?

    /// Whether the page is known to be connected (spec §13.4, "Connection
    /// check").
    ///
    /// It decides only whether application messages go out. How the page's
    /// requests are answered depends on the handshake alone.
    private enum Connection {
        /// No hello result was sent in this page yet.
        case unchecked
        /// The answer to a ping is awaited, or the retry step waits.
        case checking
        /// The page showed that it is connected.
        case confirmed
        /// The check ended without a confirmation.
        case failed
    }

    /// The state of the current page (spec §13.4).
    private struct PageState {
        /// The token the page-start script made for this page, or `nil` for
        /// a page that has none (the page a bridge attached to before it
        /// learned its token, or a malformed page-start message).
        var token: String?
        /// The version fixed by the first hello result; `nil` until the
        /// handshake is complete.
        var version: Int?
        /// The origin of the page's main frame, recorded from the page's
        /// page-start message, or `nil` when it is not known (an opaque
        /// origin, or no page-start message yet). Native → JS delivery is
        /// checked against it (spec §12.1).
        var origin: WebOrigin?
        /// The next native request ID (spec §7): a per-page counter that is
        /// never reused within a page and starts over with each new page.
        var nextRequestNumber = 0
        /// Whether the page is known to be connected.
        var connection = Connection.unchecked
        /// The ID of the latest ping while its answer is awaited. An answer
        /// to any other ping counts for nothing.
        var pingId: String?
        /// The retries sent after a -32004 answer, counted until the page is
        /// confirmed: a hello does not reset them.
        var checkRetries = 0
        /// The application requests and events made before the page was
        /// confirmed, in the order they were made (spec §13.6).
        var queue: [QueuedMessage] = []
        /// The total UTF-8 size of the messages in `queue`, in bytes, counted
        /// against the queue bound (spec §13.6).
        var queuedBytes = 0
        /// The requests delivered to the page and not answered yet.
        var outstanding: [String: PendingCall] = [:]
        /// Whether `flushQueue()` is currently draining the queue. When
        /// true, messages made by a diagnostic callback during the flush
        /// join the queue instead of being sent immediately, so that they
        /// are delivered after the messages that were already queued (the
        /// FIFO order of spec §13.6 is preserved).
        var flushing = false
        /// The deliveries of this page's hello results that `receive` still
        /// waits for, by a number of their own: `true` when the result reached
        /// the page. Leaving the page ends these waits.
        var helloDeliveries: [Int: OneShot<Bool>] = [:]
        var nextHelloNumber = 0
        /// The messages received from the main frame and not handled yet
        /// (spec §10.2).
        let backlog = Backlog()
        /// The same for the other frames. They have a backlog of their own, so
        /// that a frame the app does not trust cannot use up the main frame's.
        let subframeBacklog = Backlog()
    }

    /// A thread-safe signal that a call's task was cancelled (spec §9.3).
    ///
    /// The `onCancel` handler that sets it may run on any thread (the caller
    /// may cancel the task from anywhere), and the main actor reads it when
    /// it settles or flushes the call.
    private final class CancelSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        func markCancelled() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    /// One call's record, both while it waits in the queue and while it is
    /// outstanding: the request text, what settles it, its timeout, and the
    /// cancellation signal its task sets.
    private struct PendingCall {
        var text: String
        var continuation: CheckedContinuation<JSONValue, any Error>
        var timer: Task<Void, Never>?
        /// The deadline the timeout runs until (spec §9.3): it runs from when
        /// the call was made, even while the request is still queued. `nil`
        /// when the timeout is `.zero`.
        var deadline: ContinuousClock.Instant?
        var timeout: Duration
        var signal: CancelSignal
    }

    /// The handshake state a page keeps while it is not the current page, for
    /// when WebKit restores it from the back/forward cache (spec §13.4).
    ///
    /// Queued and outstanding messages are not kept: they are settled when
    /// the page is left, as for any page that went away (spec §13.6).
    private struct SavedPage {
        var version: Int?
        var isConfirmed: Bool
        var nextRequestNumber: Int
    }

    /// One message waiting in the queue (spec §13.6).
    private enum QueuedMessage {
        case call(id: String, PendingCall)
        case event(name: String, text: String)
    }

    /// What `apply` decided for a message.
    private enum Outcome: Sendable {
        case drop
        case reply(String)
        case dispatch(id: String, handler: Handler, params: JSONValue?)
        /// A hello result, sent over the delivery channel: the reply is `nil`
        /// when that delivery reached the page, and the result otherwise
        /// (spec §4, §13.6).
        case helloDelivered(OneShot<Bool>, result: String)
    }

    /// A value that `receive` waits for: the outcome of a message, or whether
    /// the hello result reached the page.
    ///
    /// It can arrive before `receive` waits for it (a message handled in
    /// place, or a transport that completes synchronously), or after. Only the
    /// first one counts: a later one is ignored.
    @MainActor
    private final class OneShot<Value: Sendable> {
        private var value: Value?
        private var continuation: CheckedContinuation<Value, Never>?

        func finish(_ value: Value) {
            guard self.value == nil else { return }
            self.value = value
            continuation?.resume(returning: value)
            continuation = nil
        }

        func wait() async -> Value {
            if let value { return value }
            return await withCheckedContinuation { (continuation: CheckedContinuation<Value, Never>) in
                MainActor.assumeIsolated {
                    if let value = self.value {
                        continuation.resume(returning: value)
                    } else {
                        self.continuation = continuation
                    }
                }
            }
        }
    }

    /// The messages of one page that wait to be parsed and applied (spec
    /// §10.2).
    ///
    /// A message counts from when it is received until it is applied, parsed
    /// or not, so that parsed messages cannot pile up while the main thread is
    /// busy.
    @MainActor
    private final class Backlog {
        /// The total UTF-8 size of the waiting messages, in bytes.
        private(set) var bytes = 0
        /// The outcomes that `receive` waits for, by the number of the message.
        private var waiting: [Int: OneShot<Outcome>] = [:]
        private var nextNumber = 0
        /// The number of the latest step that waits for the messages received
        /// before it, or `nil` when none waits (`afterWaitingMessages()`).
        var waitingStep: Int?
        var nextStep = 0
        /// Whether the waiting step sends the ready signal in any case.
        var readyWaiting = false
        /// Whether a message was dropped unread since the latest ping: it
        /// could have been the answer.
        var droppedMessage = false
        /// Whether the page is gone: its messages are neither parsed nor
        /// applied any more. The parse worker reads it.
        private nonisolated let discarded = OSAllocatedUnfairLock(initialState: false)

        nonisolated init() {}

        /// The number of waiting messages.
        var count: Int { waiting.count }

        nonisolated var isDiscarded: Bool { discarded.withLock { $0 } }

        /// Adds a message of `size` bytes, and returns its number.
        func add(_ outcome: OneShot<Outcome>, size: Int) -> Int {
            nextNumber += 1
            waiting[nextNumber] = outcome
            bytes += size
            return nextNumber
        }

        func remove(_ number: Int, size: Int) {
            waiting.removeValue(forKey: number)
            bytes -= size
        }

        /// Discards every waiting message, because the page went away or the
        /// bridge was detached. No reply can reach that page any more, so the
        /// waits end now: the message-handler tasks, with the bridge they
        /// retain, must not stay pending until the worker gets to them.
        func discard() {
            discarded.withLock { $0 = true }
            for outcome in waiting.values { outcome.finish(.drop) }
            waiting.removeAll()
            bytes = 0
        }
    }

    /// What the parse worker read from one message.
    ///
    /// The worker makes it, the main actor reads it, and the worker releases
    /// its content, one after the other: the order of their queues makes the
    /// access safe.
    private final class ParsedMessage: @unchecked Sendable {
        /// The message, or why it could not be parsed.
        private(set) var content: Result<JSONValue, any Error>
        /// The versions a `slimbridge.hello` offers, or `nil` when they are
        /// not valid or the message is another one. The worker reads them: a
        /// page of any origin may send a hello, with a list as long as the
        /// size limit allows.
        let offeredVersions: Set<Int>?

        init(_ text: String) {
            content = Result { try JSONParser.parse(text) }
            if case .success(.object(let message)) = content,
               case .string(BridgeCore.helloMethod)? = message["method"],
               case .object(let params)? = message["params"],
               case .array(let elements)? = params["versions"] {
                offeredVersions = BridgeCore.versions(elements)
            } else {
                offeredVersions = nil
            }
        }

        /// Releases the content. A large value takes a while to release, so
        /// this runs on the worker, not where the last reference goes away.
        func release() {
            content = .success(.null)
        }
    }

    let maxMessageSize: Int
    /// The pre-handshake queue size bound (spec §13.6): the larger of
    /// ``ProtocolRules/defaultQueueSizeLimit`` and `maxMessageSize`, so a
    /// message within the size limit always fits in an empty queue. Tests lower
    /// it to fill a small queue; it is not a public option.
    var queueSizeLimit: Int
    /// The bounds on the received messages that wait, for each backlog (spec
    /// §10.2): their total UTF-8 size, the larger of
    /// ``ProtocolRules/defaultQueueSizeLimit`` and `maxMessageSize`, and their
    /// number. Tests lower them; they are not public options.
    var backlogSizeLimit: Int
    var backlogCountLimit = ProtocolRules.backlogCountLimit
    private let onDiagnostic: (@MainActor (Diagnostic) -> Void)?
    private let clock: any SlimBridgeClock
    private let scheduler: MessageScheduler
    private var handlers: [String: Handler] = [:]
    /// The origin allowlist of each module. A module without one is not
    /// callable from any origin.
    private var allowedOrigins: [String: OriginRule] = [:]
    /// The origin allowlist for native → JS delivery (spec §12.1). `nil` (the
    /// default) is closed: no application-level message is delivered to the
    /// page.
    private var deliveryOrigins: OriginRule?
    private var page = PageState()
    /// Whether a queue-overflow drop is being reported (spec §13.6). A diagnostics
    /// hook that forwards every diagnostic to the page as an event would otherwise
    /// reenter without end: the forwarded event meets the same full queue and is
    /// dropped with another report, and the recursion ends in a stack overflow the
    /// process cannot survive. As with the delivery refusal on the other adapters,
    /// the drop made while an overflow report runs is not reported again.
    private var reportingQueueOverflow = false
    /// The same for an event dropped because the page is not connected.
    private var reportingUnconnectedDrop = false
    /// The number of the next ping. It is never reset, so that a late answer
    /// from an earlier page cannot match a ping to this one.
    private var nextPingNumber = 0
    /// How often a page that answers a ping with -32004 is asked to start its
    /// handshake again (spec §13.4).
    static let maxCheckRetries = 3
    /// The generation of the current page: zero at start, and one more after
    /// every page change, `startPage(token:)` or `restorePage(token:)` (spec §13.4).
    ///
    /// Request IDs start over with each new page (spec §7), so a completion
    /// or a cancellation task that outlived its page cannot identify a call
    /// by its ID alone. Settlements carry the generation they belong to and
    /// are checked against this, so an old page's callbacks settle nothing
    /// on the new page.
    private var pageGeneration = 0
    /// The pages that were left, by token, for a restore from the back/forward
    /// cache. `savedPageOrder` lists their tokens, oldest first.
    private var savedPages: [String: SavedPage] = [:]
    private var savedPageOrder: [String] = []
    /// How many left pages `savedPages` keeps. WebKit's back/forward cache
    /// keeps far fewer, so a page it can still restore is never dropped
    /// here; the bound only keeps the table from growing without end.
    static let savedPageLimit = 32
    /// Whether the bridge was detached (`Bridge.detach()`): nothing is sent
    /// to the page any more.
    private(set) var isDetached = false

    init(
        maxMessageSize: Int,
        onDiagnostic: (@MainActor (Diagnostic) -> Void)?,
        clock: any SlimBridgeClock = ContinuousClock(),
        scheduler: MessageScheduler = .inPlace
    ) {
        self.maxMessageSize = maxMessageSize
        self.queueSizeLimit = max(ProtocolRules.defaultQueueSizeLimit, maxMessageSize)
        self.backlogSizeLimit = max(ProtocolRules.defaultQueueSizeLimit, maxMessageSize)
        self.onDiagnostic = onDiagnostic
        self.clock = clock
        self.scheduler = scheduler
    }

    /// Whether the current page's handshake is complete.
    var isHandshakeComplete: Bool { page.version != nil }

    /// Whether the current page is known to be connected (spec §13.4), so
    /// that application messages are sent instead of queued.
    var isPageConfirmed: Bool { page.connection == .confirmed }

    /// Whether the connection check of the current page failed.
    var hasCheckFailed: Bool { page.connection == .failed }

    /// Whether an application message goes out now, instead of joining the
    /// queue (spec §13.6).
    private var sendsImmediately: Bool { isPageConfirmed && !page.flushing }

    /// The protocol version fixed for the current page, if any.
    var pageVersion: Int? { page.version }

    /// The number of messages waiting in the current page's queue (spec §13.6).
    ///
    /// A call made before the page is confirmed registers in the queue
    /// when it is made, before it suspends: the tests read this to observe
    /// that registration explicitly, instead of assuming it after a yield.
    var queuedMessageCount: Int { page.queue.count }

    /// The total UTF-8 size of the current page's queued messages, in bytes
    /// (spec §13.6). The tests read this to check the queue bound's accounting:
    /// that the total goes up as messages join and down as they leave.
    var queuedByteCount: Int { page.queuedBytes }

    /// The number and the total UTF-8 size of the current page's received
    /// messages that wait (spec §10.2), from all its frames.
    var backlogCount: Int { page.backlog.count + page.subframeBacklog.count }
    var backlogByteCount: Int { page.backlog.bytes + page.subframeBacklog.bytes }

    /// The number of the current page's calls the page has not answered yet.
    ///
    /// The counterpart of ``queuedMessageCount`` for a call the core has
    /// already sent: the tests read this to observe that a call became
    /// outstanding, instead of assuming it after a yield.
    var outstandingCallCount: Int { page.outstanding.count }

    // MARK: - Registration

    func register(_ method: String, handler: @escaping Handler) throws {
        guard ProtocolRules.isValidName(method) else { throw BridgeRegistrationError.invalidName(method) }
        guard !method.hasPrefix(ProtocolRules.reservedPrefix) else { throw BridgeRegistrationError.reservedName(method) }
        guard handlers[method] == nil else { throw BridgeRegistrationError.alreadyRegistered(method) }
        handlers[method] = handler
    }

    @discardableResult
    func unregister(_ method: String) -> Bool {
        handlers.removeValue(forKey: method) != nil
    }

    // MARK: - Origins

    /// Replaces the origin allowlist of `module`.
    ///
    /// - Throws: ``BridgeRegistrationError`` when the module name is not
    ///   valid, is `slimbridge`, or an origin is not valid. Nothing changes then.
    func setAllowedOrigins(_ allowed: AllowedOrigins, forModule module: String) throws {
        guard ProtocolRules.isValidModuleName(module) else { throw BridgeRegistrationError.invalidModule(module) }
        guard module + "." != ProtocolRules.reservedPrefix else { throw BridgeRegistrationError.reservedName(module) }
        allowedOrigins[module] = try OriginRule(allowed)
    }

    /// Removes the origin allowlist of `module`: no origin may call it.
    @discardableResult
    func removeAllowedOrigins(forModule module: String) -> Bool {
        allowedOrigins.removeValue(forKey: module) != nil
    }

    // MARK: - Delivery origins

    /// Replaces the origin allowlist for native → JS delivery (spec §12.1).
    ///
    /// The check applies where a message is sent: a message queued before the
    /// page is confirmed is checked when the queue flushes, so an
    /// allowlist set later still covers it.
    ///
    /// - Throws: ``BridgeRegistrationError/invalidOrigin(_:)`` when an origin
    ///   is not valid. The allowlist does not change then.
    func setDeliveryAllowedOrigins(_ allowed: AllowedOrigins) throws {
        deliveryOrigins = try OriginRule(allowed)
    }

    /// Removes the delivery allowlist: no application-level message is
    /// delivered to the page any more.
    @discardableResult
    func removeDeliveryAllowedOrigins() -> Bool {
        guard deliveryOrigins != nil else { return false }
        deliveryOrigins = nil
        return true
    }

    /// Whether an application-level message may be delivered to a page at
    /// `origin`: its origin must be on the delivery allowlist, which is
    /// closed until one is set (spec §12.1).
    private func deliveryAllows(_ origin: WebOrigin?) -> Bool {
        deliveryOrigins?.allows(origin) ?? false
    }

    /// The current page's origin as text for diagnostics and error messages.
    private var pageOriginText: String {
        page.origin?.description ?? "unknown"
    }

    // MARK: - Pages

    /// Starts a new page: its handshake is not complete (spec §13.4).
    ///
    /// The page that is left keeps only its handshake state (the fixed
    /// version, whether it was confirmed, and the request ID counter), under
    /// its token, for a restore
    /// from the back/forward cache: its queued and outstanding calls are
    /// rejected with Not connected (-32004) and its queued events are dropped
    /// (spec §13.6). The new page's request ID counter starts over (spec §7).
    ///
    /// - Parameter token: the token the new page's page-start script made.
    /// - Parameter origin: the origin of the new page's main frame, recorded
    ///   from its page-start message (`nil` when it is not known). Native →
    ///   JS delivery is checked against it (spec §12.1).
    func startPage(token: String?, origin: WebOrigin? = nil) {
        leavePage(next: PageState(token: token, origin: origin), reason: "the page went away")
    }

    /// Makes a page that WebKit restored from the back/forward cache the
    /// current page again, with the handshake state it had when it was left
    /// (spec §13.4: a restored page is the same page, so its handshake stays
    /// complete and its version stays fixed).
    ///
    /// The page that is left is handled as in ``startPage(token:)``. The
    /// restored page continues its request ID counter, so an ID is never
    /// reused within it (spec §7). A page that was confirmed stays confirmed;
    /// any other page whose handshake was complete is checked again, with a
    /// new retry count.
    ///
    /// - Returns: `false` when no state is kept for `token` (it was never
    ///   seen, or it is the current page's): the restored page then starts a
    ///   new page state, as ``startPage(token:)``, unless it is already the
    ///   current page.
    ///
    /// - Parameter origin: the origin of the restored page's main frame,
    ///   recorded from its page-start message; it replaces any origin the
    ///   page had when it was left.
    @discardableResult
    func restorePage(token: String, origin: WebOrigin? = nil) -> Bool {
        if page.token == token { return true }
        guard let saved = savedPages.removeValue(forKey: token) else {
            startPage(token: token, origin: origin)
            return false
        }
        savedPageOrder.removeAll { $0 == token }
        leavePage(
            next: PageState(
                token: token, version: saved.version, origin: origin,
                nextRequestNumber: saved.nextRequestNumber,
                connection: saved.isConfirmed ? .confirmed : saved.version != nil ? .checking : .unchecked),
            reason: "the page went away")
        // A callback that ran while the left page was settled can have started
        // another page already, or detached the bridge.
        if page.token == token, page.connection == .checking, page.pingId == nil { sendPing() }
        return true
    }

    /// Gives the current page its token without changing its state: the page
    /// that was already loaded when the bridge attached to its web view.
    func adoptPage(token: String, origin: WebOrigin? = nil) {
        guard page.token == nil else { return }
        page.token = token
        page.origin = origin
    }

    /// Detaches the core (`Bridge.detach()`): nothing is sent to the page any
    /// more.
    ///
    /// The current page's queued and outstanding calls are rejected with Not
    /// connected (-32004), as when the page goes away, since their responses
    /// can no longer arrive; its queued events are dropped and reported.
    /// Later calls fail with -32004 and later events are dropped silently:
    /// an intentional detach is not a protocol problem. A second detach is a
    /// no-op. No page is kept for a restore: a detached bridge serves no page.
    func detach() {
        guard !isDetached else { return }
        isDetached = true
        deliver = nil
        leavePage(next: PageState(), reason: "the bridge was detached", savesLeftPage: false)
        savedPages.removeAll()
        savedPageOrder.removeAll()
    }

    /// Replaces the current page with `next`, saving the current page's
    /// handshake state under its token (unless `savesLeftPage` is false) and
    /// settling what it left behind.
    private func leavePage(next: PageState, reason: String, savesLeftPage: Bool = true) {
        let gone = BridgeError(code: ErrorCode.notConnected, message: "Not connected: \(reason)")
        // A new page is a new generation, and the new state is in place
        // before the old one is settled and reported: a diagnostic callback
        // that makes a call or an event while the report runs belongs to the
        // new page, where it waits for the handshake, instead of being
        // discarded with the old state (or, for a call, never settling).
        // A restored page is a new generation too: completions and timers of
        // the page that was left must settle nothing on it.
        pageGeneration += 1
        let goneState = page
        page = next
        goneState.backlog.discard()
        goneState.subframeBacklog.discard()
        if savesLeftPage, let token = goneState.token {
            savePage(token: token, SavedPage(
                version: goneState.version, isConfirmed: goneState.connection == .confirmed,
                nextRequestNumber: goneState.nextRequestNumber))
        }
        for pending in goneState.outstanding.values {
            settle(pending, with: .failure(gone))
        }
        for message in goneState.queue {
            switch message {
            case .call(_, let pending):
                settle(pending, with: .failure(gone))
            case .event(let name, _):
                report(.eventDropped, "Dropped the event \(name): \(reason)")
            }
        }
        // No reply can reach the page that is gone any more. A delivery that
        // stalls, such as in an unresponsive web content process, may never
        // call its completion, and the waiting message-handler task, with the
        // bridge it retains, would otherwise stay pending.
        for delivery in goneState.helloDeliveries.values { delivery.finish(true) }
    }

    private func savePage(token: String, _ saved: SavedPage) {
        if savedPages.updateValue(saved, forKey: token) != nil {
            savedPageOrder.removeAll { $0 == token }
        }
        savedPageOrder.append(token)
        while savedPageOrder.count > Self.savedPageLimit {
            savedPages.removeValue(forKey: savedPageOrder.removeFirst())
        }
    }

    /// The number of left pages whose handshake state is kept.
    var savedPageCount: Int { savedPages.count }

    // MARK: - Sending (native → JS)

    /// Runs a method the page registered (spec §4, §9.3).
    ///
    /// The request is sent when the page is confirmed to be connected; calls
    /// made before that wait in the queue and are sent, in order, once it is
    /// (spec §13.4, §13.6).
    ///
    /// - Parameters:
    ///   - method: a valid, non-reserved method name (spec §8).
    ///   - params: the `params` object, or `nil` for none (spec §4).
    ///   - timeout: how long to wait for the response. It runs from when the
    ///     call is made, even while the request is still queued (spec §9.3).
    ///     `nil` uses the 30 second default; `.zero` disables it.
    ///
    /// - Returns: the page's `result`, which may be `null`.
    /// - Throws: a ``BridgeError`` with the page's error object, or -32003
    ///   (Message too large) when the request is over the size limit or nests
    ///   deeper than the depth limit (spec §10.1), or -32001
    ///   (Timeout) when the timeout ends, or -32004 (Not connected) when the
    ///   page goes away or the request was not delivered. Cancelling the
    ///   calling task fails the call with -32002 (Cancelled) (spec §9.3).
    func call(_ method: String, params: JSONValue?, timeout: Duration?) async throws -> JSONValue {
        // A detached bridge sends nothing, so a request could never be
        // answered: fail it now instead of queuing it for a handshake that
        // cannot come.
        guard !isDetached else {
            throw BridgeError(code: ErrorCode.notConnected, message: "Not connected: the bridge was detached")
        }
        // The ID and the size and depth checks happen when the call is made,
        // before the request is queued (spec §7, §10.1).
        page.nextRequestNumber += 1
        let id = ProtocolRules.requestIdPrefix + String(page.nextRequestNumber)
        let text = ProtocolRules.request(id: id, method: method, params: params)
        guard text.utf8.count <= maxMessageSize else {
            throw BridgeError(
                code: ErrorCode.messageTooLarge,
                message: "Message too large: the request exceeds \(maxMessageSize) bytes")
        }
        guard !JSONParser.exceedsNestingDepth(text) else {
            throw BridgeError(
                code: ErrorCode.messageTooLarge,
                message: "Message too large: the request nests deeper than \(JSONParser.maxDepth) levels")
        }

        // The page generation the call belongs to: request IDs start over
        // with each new page (spec §7), so a cancellation that outlived its
        // page must not settle the new page's call with the same ID.
        let generation = pageGeneration
        // The signal the `onCancel` handler sets synchronously: the
        // settlement it schedules runs later, and a call that is still queued
        // when the page is confirmed must not be sent for a cancelled
        // caller (spec §9.3, §13.6).
        let signal = CancelSignal()

        return try await withTaskCancellationHandler {
            // The operation runs on the main actor (it inherits it from `call`),
            // and suspends here until the call is settled.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, any Error>) in
                MainActor.assumeIsolated {
                    if Task.isCancelled {
                        // The caller cancelled before the call was registered:
                        // settle it without touching the page, so that a
                        // cancelled caller cannot make the page run a request
                        // with side effects and then fail with -32002.
                        continuation.resume(throwing: BridgeError(code: ErrorCode.cancelled, message: "Cancelled"))
                        return
                    }
                    self.adopt(id: id, text: text, timeout: timeout, continuation: continuation, signal: signal)
                }
            }
        } onCancel: {
            signal.markCancelled()
            Task { @MainActor in
                self.settleCall(id, generation: generation, .failure(BridgeError(code: ErrorCode.cancelled, message: "Cancelled")))
            }
        }
    }

    /// Registers the call's pending state, then queues it or sends it.
    ///
    /// Runs on the main actor, between the ID being generated and the call
    /// suspending: no response or other message can arrive in between, so
    /// nothing is lost.
    private func adopt(id: String, text: String, timeout: Duration?, continuation: CheckedContinuation<JSONValue, any Error>, signal: CancelSignal) {
        // The page did not turn out to be connected (spec §13.4): nothing is
        // sent to it, and nothing waits for it.
        guard page.connection != .failed else {
            // The caller can have cancelled since `call` looked.
            continuation.resume(throwing: signal.isCancelled
                ? BridgeError(code: ErrorCode.cancelled, message: "Cancelled")
                : Self.pageNotConnected)
            return
        }
        // The immediate-send path refuses a delivery the page's origin does
        // not allow (spec §12.1), before the call is registered: no timeout
        // task starts for a request that is never sent. A call queued before
        // the page is confirmed is checked when the queue flushes instead.
        if sendsImmediately, !deliveryAllows(page.origin) {
            report(.deliveryOriginNotAllowed, "Did not deliver the request \(id) to the page: its origin (\(pageOriginText)) is not allowed for delivery")
            continuation.resume(throwing: BridgeError(
                code: ErrorCode.notConnected,
                message: "Not connected: the page's origin is not allowed for delivery"))
            return
        }
        // The queue bound (spec §13.6): a call that would join the queue but
        // does not fit rejects locally with -32004, before any timeout task or
        // queue entry is created for it.
        if !sendsImmediately {
            guard page.queuedBytes + text.utf8.count <= queueSizeLimit else {
                continuation.resume(throwing: BridgeError(
                    code: ErrorCode.notConnected,
                    message: "Not connected: the pre-handshake queue is full"))
                return
            }
        }
        let effective = timeout ?? ProtocolRules.defaultCallTimeout
        // The timeout runs from when the call was made, so the deadline is
        // fixed here, and the pending call and the timeout task share it.
        // The timeout task runs later; it settles by ID, so it also carries
        // the page generation it was started on (the current one: this runs
        // in the same turn as `call`).
        let deadline = effective > .zero ? clock.now.advanced(by: effective) : nil
        let timer = deadline.map { startTimeout(id: id, duration: effective, deadline: $0, generation: pageGeneration) }
        let pending = PendingCall(text: text, continuation: continuation, timer: timer, deadline: deadline, timeout: effective, signal: signal)
        if sendsImmediately {
            page.outstanding[id] = pending
            send(pending.text, callId: id, failOnMissingReceiver: true)
        } else {
            page.queuedBytes += text.utf8.count
            page.queue.append(.call(id: id, pending))
        }
    }

    /// Sends an event to the page (spec §6).
    ///
    /// The event is fire and forget: it is never answered, so this returns
    /// when the event is queued or handed to the transport, not when the page
    /// received it. Events made before the page is confirmed to be connected
    /// wait in the queue and are sent, in order, once it is (spec §13.4,
    /// §13.6).
    ///
    /// - Parameters:
    ///   - event: a valid, non-reserved event name (spec §8).
    ///   - data: the payload. `nil` omits the member; `.null` sends an
    ///     explicit `null` (spec §6).
    /// - Throws: a ``BridgeError`` with -32003 (Message too large) when the
    ///   event is over the size limit or nests deeper than the depth limit
    ///   (spec §10.1).
    func emit(_ event: String, data: JSONValue?) throws {
        // A detached bridge sends nothing; an intentional detach is not a
        // protocol problem, so the event is dropped without a diagnostic.
        guard !isDetached else { return }
        let text = ProtocolRules.event(event, data: data)
        guard text.utf8.count <= maxMessageSize else {
            report(.eventTooLarge, "Did not send the event \(event): it is \(text.utf8.count) bytes; the limit is \(maxMessageSize)")
            throw BridgeError(
                code: ErrorCode.messageTooLarge,
                message: "Message too large: the event exceeds \(maxMessageSize) bytes")
        }
        guard !JSONParser.exceedsNestingDepth(text) else {
            report(.eventTooLarge, "Did not send the event \(event): it nests deeper than \(JSONParser.maxDepth) levels")
            throw BridgeError(
                code: ErrorCode.messageTooLarge,
                message: "Message too large: the event nests deeper than \(JSONParser.maxDepth) levels")
        }
        guard page.connection != .failed else {
            reportUnconnectedDrop(event)
            return
        }
        if sendsImmediately {
            // The delivery gate of spec §12.1: a refused event is dropped and
            // reported, never sent to a page whose origin is not allowed. A
            // queued event is checked when the queue flushes instead.
            guard deliveryAllows(page.origin) else {
                report(.deliveryOriginNotAllowed, "Did not deliver the event \(event) to the page: its origin (\(pageOriginText)) is not allowed for delivery")
                return
            }
            send(text, callId: nil, failOnMissingReceiver: true)
        } else {
            let size = text.utf8.count
            guard page.queuedBytes + size <= queueSizeLimit else {
                reportQueueOverflow(event)
                return
            }
            page.queuedBytes += size
            page.queue.append(.event(name: event, text: text))
        }
    }

    /// Sends `slimbridge.ready` (spec §13.3, §13.4): the page's bridge
    /// starts its handshake wait, or sends a new hello.
    ///
    /// The signal never overtakes the messages received before it: a page
    /// that gets it before the result of its hello would send a second hello.
    func sendReady() {
        let backlog = page.backlog
        // One signal is enough for the page, however often it is asked for.
        if backlog.waitingStep != nil {
            backlog.readyWaiting = true
            return
        }
        guard backlogCount > 0 else {
            deliverReady()
            return
        }
        backlog.readyWaiting = true
        afterWaitingMessages()
    }

    /// Runs the waiting step once the messages received so far are applied:
    /// the ready signal that was asked for, and the retry of the connection
    /// check (spec §13.4).
    ///
    /// A newer step replaces one that still waits, so that the page gets one
    /// ready signal, behind everything that either of them waits for.
    private func afterWaitingMessages() {
        let backlog = page.backlog
        backlog.nextStep += 1
        let step = backlog.nextStep
        backlog.waitingStep = step
        scheduler.parse { [weak self, scheduler] in
            scheduler.post { [weak self] in
                guard let self, !backlog.isDiscarded, backlog.waitingStep == step else { return }
                backlog.waitingStep = nil
                let sendsReady = backlog.readyWaiting
                backlog.readyWaiting = false
                // A retry is due when no ping is awaited. A message that was
                // applied meanwhile can have confirmed the page or, with a
                // hello, started a newer check: the retry is off then.
                let retries = self.page.connection == .checking && self.page.pingId == nil
                guard sendsReady || retries else { return }
                // Counted here: a retry that is off was never made.
                if retries { self.page.checkRetries += 1 }
                let generation = self.pageGeneration
                self.deliverReady()
                // The ready signal can fail at once, and the report of that
                // can end the page, or let a hello in.
                guard generation == self.pageGeneration, self.page.connection == .checking,
                      self.page.pingId == nil else { return }
                self.sendPing()
            }
        }
    }

    private func deliverReady() {
        // The page's own hello completes the handshake without the delivery
        // channel, and a page that bundles its own shim defines its receive
        // function after document start: a missing receiver is not a failed
        // delivery for ready.
        send(ProtocolRules.event("slimbridge.ready", data: nil), callId: nil, failOnMissingReceiver: false)
    }

    // MARK: - Connection check (spec §13.4)

    /// Sends a ping to a page that is being checked. From now on, only the
    /// answer to this one counts.
    private func sendPing() {
        nextPingNumber += 1
        let id = Self.pingIdPrefix + String(nextPingNumber)
        // Recorded before the ping is sent: a delivery can fail at once.
        page.connection = .checking
        page.pingId = id
        page.backlog.droppedMessage = false
        // A missing receiver is a failed delivery: the page sent a hello, so
        // it had one.
        send(
            ProtocolRules.request(id: id, method: "slimbridge.ping", params: nil),
            callId: nil, failOnMissingReceiver: true
        ) { [weak self] delivered in
            // IDs of pings are never reused, so this is still the same page.
            guard let self, !delivered, self.page.pingId == id else { return }
            self.failCheck()
        }
    }

    /// Handles the answer to the latest ping. `code` is the code of its error,
    /// or `nil` for a result.
    private func pingAnswered(code: Int32?) {
        page.pingId = nil
        // Only -32004 says that the page is not connected. A connected page
        // answers with another error, or a later version with a result.
        guard code == ErrorCode.notConnected else {
            confirmPage()
            return
        }
        guard page.checkRetries < Self.maxCheckRetries else {
            failCheck()
            return
        }
        // Not sent from here: this answer still counts as a waiting message,
        // and a hello may wait behind it.
        afterWaitingMessages()
    }

    /// The page showed that it is connected: sends the queue first, in order.
    private func confirmPage() {
        guard page.connection == .checking || page.connection == .failed else { return }
        page.connection = .confirmed
        page.pingId = nil
        page.checkRetries = 0
        // A flush that is running goes on with what is left.
        guard !page.flushing else { return }
        let generation = pageGeneration
        page.flushing = true
        flushQueue()
        if generation == pageGeneration { page.flushing = false }
    }

    /// The page is not connected, or cannot be reached: nothing waits for it
    /// any more.
    private func failCheck() {
        page.connection = .failed
        page.pingId = nil
        dropQueue()
    }

    /// Settles what is queued for a page whose check failed.
    private func dropQueue() {
        let queue = page.queue
        page.queue.removeAll()
        for message in queue {
            switch message {
            case .call(_, let pending): page.queuedBytes -= pending.text.utf8.count
            case .event(_, let text): page.queuedBytes -= text.utf8.count
            }
        }
        for message in queue {
            switch message {
            case .call(_, let pending):
                if settleIfCancelledOrExpired(pending) { continue }
                settle(pending, with: .failure(Self.pageNotConnected))
            case .event(let name, _):
                reportUnconnectedDrop(name)
            }
        }
    }

    /// Settles a queued call whose caller cancelled it or whose deadline
    /// passed, when the settlement job of that has not run yet (spec §9.3).
    ///
    /// - Returns: whether the call was settled.
    private func settleIfCancelledOrExpired(_ pending: PendingCall) -> Bool {
        if pending.signal.isCancelled {
            settle(pending, with: .failure(BridgeError(code: ErrorCode.cancelled, message: "Cancelled")))
            return true
        }
        if let deadline = pending.deadline, clock.now >= deadline {
            settle(pending, with: .failure(BridgeError(
                code: ErrorCode.timeout,
                message: "Timeout: no response within \(pending.timeout)")))
            return true
        }
        return false
    }

    /// Sends a new ping when a message of the page was dropped unread while it
    /// was being checked, and none waits any more: the dropped one could have
    /// been the answer.
    private func checkAgainAfterDrop() {
        guard page.backlog.droppedMessage, page.backlog.count == 0 else { return }
        page.backlog.droppedMessage = false
        // Without a ping that is awaited, the retry step sends one anyway.
        guard page.connection == .checking, page.pingId != nil else { return }
        sendPing()
    }

    private nonisolated static let pingIdPrefix = "native-ping-"

    private static let pageNotConnected = BridgeError(
        code: ErrorCode.notConnected, message: "Not connected: the page is not connected")

    // MARK: - Delivery

    /// Hands one outgoing message to the transport.
    ///
    /// WebKit runs `callAsyncJavaScript` jobs in the order they are issued,
    /// which is what keeps the hello result, the queue, and later messages in
    /// order on the page (spec §13.7).
    ///
    /// `completion`, if given, runs after the delivery is handled, with
    /// whether the page received the message; with no transport installed it
    /// runs at once, with `false`.
    private func send(
        _ text: String, callId: String?, failOnMissingReceiver: Bool,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard let deliver else {
            // No transport is installed (a `BridgeCore` without a `Bridge`):
            // the page never receives the message. A request that is not
            // delivered can never be answered, so settle it with Not connected
            // (-32004). Nothing is reported: there is no delivery that failed.
            if let callId {
                settleCall(callId, generation: pageGeneration, .failure(BridgeError(
                    code: ErrorCode.notConnected,
                    message: "Not connected: the message was not delivered to the page")))
            }
            completion?(false)
            return
        }
        // The page generation the message was sent to: if the page goes away
        // before the delivery finishes, the completion must not settle the
        // new page's call that reuses the request ID (spec §7).
        let generation = pageGeneration
        deliver(text, callId, failOnMissingReceiver) { [weak self] succeeded, error in
            self?.deliveryCompleted(callId: callId, generation: generation, succeeded: succeeded, error: error)
            completion?(succeeded)
        }
    }

    /// Handles the result of a delivery by the transport.
    ///
    /// `generation` is the page generation the message was sent to. A failed
    /// delivery reports `deliveryError` and settles the request with Not
    /// connected (-32004) (spec §13.6) — unless the page went away in the
    /// meantime: the new page's request IDs start over (spec §7), so the
    /// completion must not settle the new page's call with the same ID.
    func deliveryCompleted(callId: String?, generation: Int, succeeded: Bool, error: (any Error)?) {
        guard !succeeded else { return }
        report(.deliveryError, "Could not deliver a message to the page", error)
        guard let callId, generation == pageGeneration else { return }
        settleCall(callId, generation: generation, .failure(BridgeError(
            code: ErrorCode.notConnected,
            message: "Not connected: the message was not delivered to the page")))
    }

    /// Sends the whole queue, in order (spec §13.6).
    ///
    /// Runs synchronously on the main actor. A message made while the flush
    /// runs — by a diagnostic callback that a synchronous delivery failure
    /// invokes — joins the queue (`page.flushing` is set), and the drain picks
    /// it up, so the FIFO order of spec §13.6 is kept. The drain is linear in
    /// the number of messages: each batch leaves the queue in one step, instead
    /// of one `removeFirst()` (which shifts the rest) per message.
    ///
    /// The drain belongs to the page generation that supplied the queue. A
    /// diagnostic callback can end that page mid-drain — `detach()`, or the
    /// page goes away — and the batch still holds its unsent entries: they are
    /// settled or dropped like a gone page's queue (spec §13.6), and never
    /// charge the replacement page's total, outstanding calls, or queue.
    ///
    /// A queued call is rechecked before it is sent (spec §9.3): the hello
    /// that triggers the flush can be processed after the caller cancelled
    /// the call, or after its deadline elapsed, while the settlement job that
    /// the cancellation or the timeout scheduled is still waiting for the
    /// main actor. Such a call is settled here instead, so the page does not
    /// run a request that is cancelled, or expired, with side effects it must
    /// not have.
    ///
    /// Each queued message is checked against the delivery allowlist when it
    /// leaves the queue (spec §12.1): a refused call is settled with Not
    /// connected (-32004), a refused event is dropped, and both are reported.
    ///
    /// A callback that runs a nested run loop can let a hello in, which starts
    /// a new connection check: what is left goes back to the queue then.
    private func flushQueue() {
        let generation = pageGeneration
        while generation == pageGeneration, !page.queue.isEmpty {
            let batch = page.queue
            page.queue.removeAll(keepingCapacity: true)
            // The batch's bytes stay in the total while its entries are in it,
            // and each entry takes its bytes out as it leaves — sent, settled,
            // or refused — so the bound of spec §13.6 stays exact: a message a
            // diagnostic callback makes while the drain runs joins the queue
            // against the total the unsent entries still hold, and cannot
            // consume the capacity they have not released yet.
            var index = 0
            while index < batch.count {
                // The page that supplied the batch ended mid-drain: its unsent
                // tail is settled or dropped here, and the replacement page's
                // state — its total, its outstanding calls, its queue — is left
                // alone.
                guard generation == pageGeneration else {
                    settleUnsentTail(batch[index...])
                    return
                }
                guard isPageConfirmed else {
                    // A cancellation or a timeout that ran meanwhile did not
                    // find its call, which was in the batch only, and does not
                    // run again: such a call must not go back to the queue.
                    var rest: [QueuedMessage] = []
                    for message in batch[index...] {
                        if case .call(_, let pending) = message, settleIfCancelledOrExpired(pending) {
                            page.queuedBytes -= pending.text.utf8.count
                        } else {
                            rest.append(message)
                        }
                    }
                    page.queue.insert(contentsOf: rest, at: 0)
                    if hasCheckFailed { dropQueue() }
                    return
                }
                let message = batch[index]
                index += 1
                switch message {
                case .call(let id, let pending):
                    page.queuedBytes -= pending.text.utf8.count
                    if settleIfCancelledOrExpired(pending) { continue }
                    guard deliveryAllows(page.origin) else {
                        report(.deliveryOriginNotAllowed, "Did not deliver the request \(id) to the page: its origin (\(pageOriginText)) is not allowed for delivery")
                        settle(pending, with: .failure(BridgeError(
                            code: ErrorCode.notConnected,
                            message: "Not connected: the page's origin is not allowed for delivery")))
                        continue
                    }
                    page.outstanding[id] = pending
                    send(pending.text, callId: id, failOnMissingReceiver: true)
                case .event(let name, let text):
                    page.queuedBytes -= text.utf8.count
                    guard deliveryAllows(page.origin) else {
                        report(.deliveryOriginNotAllowed, "Did not deliver the event \(name) to the page: its origin (\(pageOriginText)) is not allowed for delivery")
                        continue
                    }
                    send(text, callId: nil, failOnMissingReceiver: true)
                }
            }
        }
    }

    /// Settles or drops the unsent tail of a flush batch whose page ended
    /// mid-drain: its queued calls are rejected with Not connected (-32004),
    /// since their responses can no longer arrive, and its queued events are
    /// dropped and reported — the treatment a gone page's queue gets (spec
    /// §13.6). The tail's bytes left the total with the page that held them:
    /// the replacement page's state is not touched.
    private func settleUnsentTail(_ tail: ArraySlice<QueuedMessage>) {
        let reason = isDetached ? "the bridge was detached" : "the page went away"
        let gone = BridgeError(code: ErrorCode.notConnected, message: "Not connected: \(reason)")
        for message in tail {
            switch message {
            case .call(_, let pending):
                settle(pending, with: .failure(gone))
            case .event(let name, _):
                report(.eventDropped, "Dropped the event \(name): \(reason)")
            }
        }
    }

    /// Settles `pending` with `result`: cancels its timeout and resumes its
    /// continuation.
    ///
    /// The caller removes it from the state it was in first, before calling:
    /// a settlement removes the call from the state (spec §9.3), and only the
    /// first one settles it.
    private func settle(_ pending: PendingCall, with result: Result<JSONValue, any Error>) {
        pending.timer?.cancel()
        resume(pending, with: result)
    }

    /// Settles the call `id` with `result` if it is still queued or
    /// outstanding, and `generation` is the current page's.
    ///
    /// Every settlement path — a response, the timeout, cancellation, the
    /// page going away, or a failed delivery — goes through here. Request
    /// IDs start over with each new page (spec §7), so a settlement from an
    /// older generation settles nothing. Only the first settlement on the
    /// call's own generation settles the call, because it removes it from
    /// the state (spec §9.3).
    private func settleCall(_ id: String, generation: Int, _ result: Result<JSONValue, any Error>) {
        guard generation == pageGeneration else { return }
        if let pending = page.outstanding.removeValue(forKey: id) {
            settle(pending, with: result)
            return
        }
        if let index = page.queue.firstIndex(where: {
            if case .call(let queuedId, _) = $0 { return queuedId == id }
            return false
        }), case .call(_, let pending) = page.queue.remove(at: index) {
            page.queuedBytes -= pending.text.utf8.count
            settle(pending, with: result)
        }
        // Already settled (a late response, or a duplicate signal): the
        // request is no longer outstanding, so there is nothing to do.
    }

    /// Resumes `pending`'s continuation with `result`.
    private func resume(_ pending: PendingCall, with result: Result<JSONValue, any Error>) {
        switch result {
        case .success(let value):
            pending.continuation.resume(returning: value)
        case .failure(let error):
            pending.continuation.resume(throwing: error)
        }
    }

    /// Starts the call's timeout (spec §9.3).
    ///
    /// The timeout runs from when the call was made, so it can end while the
    /// request is still queued. The task is unstructured (a plain `Task`), so
    /// cancelling the calling task does not end it. It is cancelled when the
    /// call is settled by any path (`settle` cancels it), which includes the
    /// cancellation handler in `call`: cancelling the calling task settles
    /// the call, and settling cancels the timer.
    private func startTimeout(id: String, duration: Duration, deadline: ContinuousClock.Instant, generation: Int) -> Task<Void, Never> {
        return Task { [weak self, generation, deadline] in
            await self?.clock.sleep(until: deadline)
            guard !Task.isCancelled else { return }
            self?.settleCall(
                id,
                generation: generation,
                .failure(BridgeError(
                    code: ErrorCode.timeout,
                    message: "Timeout: no response within \(duration)")))
        }
    }

    // MARK: - Receiving

    /// Handles one message from the page and returns the JSON text of the
    /// response to send back, or `nil` when the message is not answered.
    ///
    /// The size is checked here, the message is parsed on the parse worker,
    /// and it is applied back on the main actor, all in the order in which
    /// messages arrive (spec §10.2). Applying it runs synchronously up to the
    /// handler call, so state changes (such as a hello completing the
    /// handshake) follow that order too.
    ///
    /// - Parameters:
    ///   - body: the message as WebKit delivers it; only a `String` is valid.
    ///   - isMainFrame: whether it came from the main frame.
    ///   - origin: the security origin of the frame it came from, or `nil`
    ///     for an opaque origin.
    func receive(_ body: Any?, isMainFrame: Bool, origin: WebOrigin?) async -> String? {
        let generation = pageGeneration
        guard let outcome = enqueue(body, isMainFrame: isMainFrame, origin: origin) else { return nil }
        switch await outcome.wait() {
        case .drop:
            return nil
        case .reply(let text):
            return text
        case .helloDelivered(let delivery, let result):
            // Exactly one response per request (spec §4): the page that
            // received the hello result over the delivery channel gets no
            // reply, which its bridge treats as no reply. The reply carries
            // the result only when the delivery did not reach the page.
            return await delivery.wait() ? nil : result
        case .dispatch(let id, let handler, let params):
            // This task resumes some time after the message was applied. When
            // the page went away in between, its request must not start work
            // in the app any more.
            guard generation == pageGeneration else { return nil }
            do {
                let resultText = try await handler(params)
                return finish(ProtocolRules.successResponse(id: id, resultText: resultText), id: id, isError: false)
            } catch let error as BridgeError {
                // `data` is written as is, so a number that is not valid JSON
                // number text would make the whole reply unparsable.
                guard error.data?.hasValidNumbers ?? true else {
                    report(.handlerError, "The handler threw a BridgeError whose data has a number that is not valid JSON number text; answered with -32603", error)
                    return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
                }
                return errorResponse(id: id, error)
            } catch let error as ResultEncodingError {
                report(.handlerError, "The handler's result could not be encoded; answered with -32603", error.underlying)
                return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
            } catch {
                report(.handlerError, "The handler threw an error; answered with -32603", error)
                return errorResponse(id: id, BridgeError(code: ErrorCode.internalError, message: "Internal error"))
            }
        }
    }

    /// Checks the size of one message and the bound of the backlog, and
    /// hands the message to the parse worker. Returns what its outcome arrives
    /// in, or `nil` when the message was dropped.
    private func enqueue(_ body: Any?, isMainFrame: Bool, origin: WebOrigin?) -> OneShot<Outcome>? {
        guard let text = body as? String else {
            report(.invalidMessage, "Dropped a message that is not a string")
            return nil
        }
        // Size limit before parsing (spec §10.2).
        let size = text.utf8.count
        guard size <= maxMessageSize else {
            report(.messageTooLarge, "Dropped a message of \(size) bytes; the limit is \(maxMessageSize)")
            return nil
        }
        let backlog = isMainFrame ? page.backlog : page.subframeBacklog
        guard backlog.bytes + size <= backlogSizeLimit, backlog.count < backlogCountLimit else {
            if isMainFrame, page.connection == .checking { backlog.droppedMessage = true }
            report(.parseQueueFull, "Dropped a message of \(size) bytes: \(backlog.count) messages of \(backlog.bytes) bytes already wait to be handled")
            return nil
        }
        let outcome = OneShot<Outcome>()
        let number = backlog.add(outcome, size: size)
        scheduler.parse { [weak self, scheduler] in
            guard !backlog.isDiscarded else { return }
            let parsed = ParsedMessage(text)
            scheduler.post { [weak self] in
                // When the page went away, or the bridge was detached, while
                // the message waited, it belongs to no page any more.
                if let self, !backlog.isDiscarded {
                    let result = self.apply(parsed, isMainFrame: isMainFrame, origin: origin)
                    // It counts until it is applied: a callback that runs a
                    // nested run loop can let more messages in meanwhile.
                    // When a callback ended the page, the backlog is empty and
                    // the wait is over already.
                    if !backlog.isDiscarded {
                        backlog.remove(number, size: size)
                        if isMainFrame { self.checkAgainAfterDrop() }
                    }
                    outcome.finish(result)
                }
                scheduler.parse { parsed.release() }
            }
        }
        return outcome
    }

    /// Applies the rows of spec §11, in order, to one message.
    private func apply(_ parsed: ParsedMessage, isMainFrame: Bool, origin: WebOrigin?) -> Outcome {
        let value: JSONValue
        do {
            value = try parsed.content.get()
        } catch JSONParseError.duplicateMember(let name) {
            report(.duplicateMember, "Dropped a message with a duplicate member name: \(name)")
            return .drop
        } catch JSONParseError.tooDeep {
            // Spec §10: deeper than the implementation's limit, dropped like
            // an oversized message. Not a parse error: the text is valid JSON.
            report(.tooDeep, "Dropped a message nested deeper than \(JSONParser.maxDepth) levels")
            return .drop
        } catch {
            report(.parseError, "Dropped a message that is not valid JSON (-32700)", error)
            return .drop
        }
        guard case .object(let message) = value else {
            report(.notAnObject, "Dropped a message whose top-level value is not an object")
            return .drop
        }

        let hasRequestMember = message.keys.contains("method")
        let hasEventMember = message.keys.contains("event")
        let hasResponseMember = message.keys.contains("result") || message.keys.contains("error")

        if hasRequestMember {
            return processRequest(
                message, hasOtherKinds: hasEventMember || hasResponseMember,
                offeredVersions: parsed.offeredVersions, isMainFrame: isMainFrame, origin: origin)
        }
        if !isMainFrame {
            report(.notMainFrame, "Dropped a message from a frame other than the main frame")
            return .drop
        }
        if hasEventMember {
            processEvent(message, hasOtherKinds: hasResponseMember)
            return .drop
        }
        if hasResponseMember {
            processResponse(message)
            return .drop
        }
        report(.invalidMessage, "Dropped a message that matches no kind")
        return .drop
    }

    private func processRequest(
        _ message: [JSONValue.Key: JSONValue], hasOtherKinds: Bool, offeredVersions: Set<Int>?,
        isMainFrame: Bool, origin: WebOrigin?
    ) -> Outcome {
        guard case .string(let id)? = message["id"], ProtocolRules.isValidId(id) else {
            report(.missingId, "Dropped a request without a valid id")
            return .drop
        }
        if hasOtherKinds {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidMessage, message: "Invalid message: members of several kinds")))
        }
        guard case .string(let method)? = message["method"], ProtocolRules.isValidName(method) else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidMessage, message: "Invalid message: method is not a valid name")))
        }
        let params = message["params"]
        if let params {
            guard case .object = params else {
                return .reply(errorResponse(id: id, BridgeError(
                    code: ErrorCode.invalidParams, message: "Invalid params: params must be an object")))
            }
        }
        // Only the main frame is served, whatever its origin: the page's
        // handshake state belongs to the main frame. Checked before any
        // method lookup (spec §9.2), hello included.
        guard isMainFrame else {
            report(.notMainFrame, "Answered a request from a frame other than the main frame with -32000")
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.originNotAllowed, message: "Origin not allowed: only the main frame may use the bridge")))
        }
        // The `slimbridge` module is not subject to the allowlist (spec §13.3).
        if method == Self.helloMethod {
            return hello(id: id, offered: offeredVersions)
        }
        guard isHandshakeComplete else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.notConnected, message: "Not connected: the handshake is not complete")))
        }
        let isReserved = method.hasPrefix(ProtocolRules.reservedPrefix)
        // A page sends application requests only once it is connected, so this
        // one confirms it, even when it is refused below (spec §13.4).
        if !isReserved {
            let generation = pageGeneration
            confirmPage()
            // A callback that ran while the queue was sent can have ended the
            // page: its request is not answered any more.
            guard generation == pageGeneration else { return .drop }
        }
        let module = String(ProtocolRules.module(of: method))
        // The origin check comes before the method lookup (spec §9.2, §11),
        // so that a disallowed origin cannot learn which methods exist.
        if !isReserved, !(allowedOrigins[module]?.allows(origin) ?? false) {
            let originText = origin?.description ?? "null"
            report(.originNotAllowed, "Answered a request for \(method) from \(originText) with -32000: the origin is not allowed for the module \(module)")
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.originNotAllowed, message: "Origin not allowed: \(originText)")))
        }
        guard !isReserved, let handler = handlers[method] else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.methodNotFound, message: "Method not found: \(method)")))
        }
        return .dispatch(id: id, handler: handler, params: params)
    }

    /// The method of the page's handshake request (spec §13.3).
    private nonisolated static let helloMethod = "slimbridge.hello"

    /// Answers `slimbridge.hello` (spec §13.3, §13.4).
    private func hello(id: String, offered: Set<Int>?) -> Outcome {
        guard let offered else {
            return .reply(errorResponse(id: id, BridgeError(
                code: ErrorCode.invalidParams,
                message: "Invalid params: versions must be a non-empty array of unique positive integers")))
        }
        if let fixed = page.version {
            guard offered.contains(fixed) else {
                return .reply(errorResponse(id: id, Self.versionMismatch([fixed])))
            }
            return accept(id: id, version: fixed)
        }
        guard let version = ProtocolRules.supportedVersions.filter({ offered.contains($0) }).max() else {
            return .reply(errorResponse(id: id, Self.versionMismatch(ProtocolRules.supportedVersions)))
        }
        page.version = version
        return accept(id: id, version: version)
    }

    /// Answers a hello with a hello result, and checks the connection
    /// (spec §13.4).
    private func accept(id: String, version: Int) -> Outcome {
        let result = ProtocolRules.successResponse(id: id, resultText: #"{"version":\#(version)}"#)
        // The page must handle its hello result before the ping, or it would
        // answer that it is not connected: both go over the delivery channel,
        // and WebKit runs `callAsyncJavaScript` jobs in issue order.
        // It is the hello's only response (spec §4): `receive` waits for the
        // delivery, and replies with the result only when the delivery did
        // not reach the page (no receive function, or a failed delivery,
        // which is reported like any other).
        //
        // The check starts before the hello result is delivered: a
        // synchronous delivery failure reports a diagnostic, and a message
        // made by the diagnostic callback joins the queue instead of being
        // sent to a page that may not be connected.
        let generation = pageGeneration
        page.connection = .checking
        page.pingId = nil
        let delivery = OneShot<Bool>()
        page.nextHelloNumber += 1
        let number = page.nextHelloNumber
        page.helloDeliveries[number] = delivery
        send(result, callId: nil, failOnMissingReceiver: true) { [weak self] delivered in
            delivery.finish(delivered)
            guard let self, generation == self.pageGeneration else { return }
            self.page.helloDeliveries[number] = nil
        }
        // That report can have ended the page, or let a newer hello in.
        if generation == pageGeneration, page.connection == .checking, page.pingId == nil { sendPing() }
        return .helloDelivered(delivery, result: result)
    }

    /// The versions in a hello, or `nil` when they are not a non-empty array of
    /// unique integers from 1 to 2147483647.
    private nonisolated static func versions(_ elements: [JSONValue]) -> Set<Int>? {
        guard !elements.isEmpty else { return nil }
        var versions = Set<Int>()
        for element in elements {
            guard case .number(let text) = element,
                  let version = JSONValue.exactInt32(text), version >= 1,
                  versions.insert(Int(version)).inserted else { return nil }
        }
        return versions
    }

    private static func versionMismatch(_ versions: [Int]) -> BridgeError {
        BridgeError(
            code: ErrorCode.unsupportedProtocolVersion,
            message: "Unsupported protocol version: no version in common",
            data: ["versions": .array(versions.map { .number(String($0)) })])
    }

    private func processEvent(_ message: [JSONValue.Key: JSONValue], hasOtherKinds: Bool) {
        guard !hasOtherKinds, !message.keys.contains("id"),
              case .string(let name)? = message["event"], ProtocolRules.isValidName(name) else {
            report(.invalidMessage, "Dropped an invalid event")
            return
        }
        // `slimbridge.ready` is never sent to the native side: dropped as an
        // event with no listener (spec §13.3).
        if name == "slimbridge.ready" { return }
        guard isHandshakeComplete else {
            report(.receivedBeforeHandshake, "Dropped the event \(name): the handshake is not complete")
            return
        }
        // As with a request: it confirms the page (spec §13.4).
        if !name.hasPrefix(ProtocolRules.reservedPrefix) { confirmPage() }
        // No native event listeners exist yet, and `slimbridge.*` events never
        // reach the application: dropped silently (spec §6).
    }

    private func processResponse(_ message: [JSONValue.Key: JSONValue]) {
        guard case .string(let id)? = message["id"], ProtocolRules.isValidId(id) else {
            report(.invalidMessage, "Dropped a response without a valid id")
            return
        }
        guard message.keys.contains("result") != message.keys.contains("error") else {
            report(.invalidMessage, "Dropped a response with both result and error")
            return
        }
        if let error = message["error"] {
            guard case .object(let object) = error,
                  case .number(let code)? = object["code"], JSONValue.exactInt32(code) != nil,
                  case .string(_)? = object["message"] else {
                report(.invalidMessage, "Dropped a response with an invalid error object")
                return
            }
        }
        // The answer to a ping. Only the latest one counts: an older answer,
        // or one from before the page was confirmed, is dropped silently.
        if id.hasPrefix(Self.pingIdPrefix) {
            guard id == page.pingId else { return }
            if case .object(let object)? = message["error"], case .number(let code)? = object["code"] {
                pingAnswered(code: JSONValue.exactInt32(code))
            } else {
                pingAnswered(code: nil)
            }
            return
        }
        // A response to one of the requests this side sent settles the call
        // (spec §5). A response to a request that is still queued cannot be
        // matched, because the page has not received it yet.
        if let pending = page.outstanding.removeValue(forKey: id) {
            // Recheck cancellation and the deadline before accepting the
            // response (spec §9.3): the caller may have cancelled the call, or
            // its deadline may have elapsed, while the settlement job that the
            // cancellation or the timeout scheduled is still waiting for the
            // main actor. Such a call is no longer accepted: it is settled here
            // with the error it must end with, so a late response cannot make
            // a cancelled or expired call look like it succeeded.
            if pending.signal.isCancelled {
                settle(pending, with: .failure(BridgeError(code: ErrorCode.cancelled, message: "Cancelled")))
                return
            }
            if let deadline = pending.deadline, clock.now >= deadline {
                settle(pending, with: .failure(BridgeError(
                    code: ErrorCode.timeout,
                    message: "Timeout: no response within \(pending.timeout)")))
                return
            }
            let result: Result<JSONValue, any Error> = if let result = message["result"] {
                .success(result)
            } else if case .some(.object(let object)) = message["error"],
                      case .number(let code)? = object["code"],
                      let code = JSONValue.exactInt32(code),
                      case .string(let message)? = object["message"] {
                .failure(BridgeError(code: code, message: message, data: object["data"]))
            } else {
                // Unreachable: the error object's shape was validated above.
                fatalError("SlimBridge: an invalid error object reached processResponse")
            }
            settle(pending, with: result)
            return
        }
        // No outstanding request: a late response to a call that timed out or
        // was cancelled, or a response the page made on its own (spec §9.3).
        report(.unknownResponse, "Dropped a response that matches no outstanding request: \(id)")
    }

    // MARK: - Responses

    private func errorResponse(id: String, _ error: BridgeError) -> String {
        finish(ProtocolRules.errorResponse(id: id, error: error), id: id, isError: true)
    }

    /// Applies the size and depth limits to an outgoing response (spec §10.1).
    private func finish(_ response: String, id: String, isError: Bool) -> String {
        let size = response.utf8.count
        let tooLarge = size > maxMessageSize
        let tooDeep = !tooLarge && JSONParser.exceedsNestingDepth(response)
        guard tooLarge || tooDeep else { return response }
        let what = isError ? "error" : "result"
        let why = tooLarge ? "exceeds \(maxMessageSize) bytes" : "nests deeper than \(JSONParser.maxDepth) levels"
        let problem = tooLarge ? "is \(size) bytes" : "nests deeper than \(JSONParser.maxDepth) levels"
        report(.responseTooLarge, "The \(what) for \(id) \(problem); answered with -32003")
        let replacement = BridgeError(
            code: ErrorCode.messageTooLarge,
            message: "Message too large: the \(what) \(why)")
        return ProtocolRules.errorResponse(id: id, error: replacement)
    }

    func report(_ kind: Diagnostic.Kind, _ message: String, _ error: (any Error)? = nil) {
        onDiagnostic?(Diagnostic(kind: kind, message: message, error: error))
    }

    /// Reports the drop of `event` because the pre-handshake queue is full
    /// (spec §13.6). The drop of a message the diagnostics hook made while an
    /// overflow report runs is not reported: the hook's event meets the same full
    /// queue, and reporting its drop too would reenter without end, as with the
    /// delivery refusal on the other adapters.
    private func reportQueueOverflow(_ event: String) {
        guard !reportingQueueOverflow else { return }
        reportingQueueOverflow = true
        defer { reportingQueueOverflow = false }
        report(.eventDropped, "Dropped the event \(event): the pre-handshake queue is full")
    }

    /// Reports the drop of `event` because the page did not turn out to be
    /// connected (spec §13.4). The drop of an event that the diagnostics hook
    /// made while this report runs is not reported, for the same reason as in
    /// `reportQueueOverflow(_:)`.
    private func reportUnconnectedDrop(_ event: String) {
        guard !reportingUnconnectedDrop else { return }
        reportingUnconnectedDrop = true
        defer { reportingUnconnectedDrop = false }
        report(.eventDropped, "Dropped the event \(event): the page is not connected")
    }
}
