//
// The protocol logic of the native side, without WebView2 types, so that it
// runs in unit tests on any OS. The adapter connects it to a CoreWebView2.
//

using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace ProjectFlora.SlimBridge;

/// <summary>
/// A method handler: receives the request's <c>params</c> as a
/// <see cref="JsonElement"/> (an empty object when the request had none)
/// and returns the result, which System.Text.Json serializes. Return
/// <c>null</c> for a method that returns nothing (spec section 5).
/// </summary>
/// <remarks>
/// Throw a <see cref="BridgeException"/> to answer with that error object;
/// any other exception answers -32603 (Internal error) without details and
/// is reported to the diagnostics hook.
/// </remarks>
public delegate Task<object?> MethodHandler(JsonElement parameters);

/// <summary>
/// The native side of the protocol for one web view: answers the page's
/// requests and runs the handshake of each page (spec sections 11 and 13).
///
/// Every method runs on one thread, the UI thread on Windows. Handlers start
/// there; their results are handed back through the post delegate the
/// transport provides before the response is sent, wherever the handler
/// completed.
/// </summary>
internal sealed class BridgeCore
{
    /// <summary>
    /// Whether a page is known to be connected (spec section 13.4, "Connection
    /// check"). It decides only whether application messages go out: how the
    /// page's requests are answered depends on the handshake alone.
    /// </summary>
    private enum Connection
    {
        /// <summary>No hello result was sent in this page yet.</summary>
        Unchecked,

        /// <summary>The answer to a ping is awaited, or the retry step waits.</summary>
        Checking,

        /// <summary>The page showed that it is connected.</summary>
        Confirmed,

        /// <summary>The check ended without a confirmation.</summary>
        Failed,
    }

    /// <summary>The handshake state of one page (spec section 13.4).</summary>
    private sealed class PageState
    {
        /// <summary>The version fixed by the first hello result, or <c>null</c> while the handshake is not complete.</summary>
        public int? Version;

        /// <summary>Whether the page is known to be connected.</summary>
        public Connection Connection = Connection.Unchecked;

        /// <summary>
        /// The id of the latest ping while its answer is awaited. An answer to
        /// any other ping counts for nothing.
        /// </summary>
        public string? PingId;

        /// <summary>The retries sent after a -32004 answer, until the page is confirmed: a hello does not reset them.</summary>
        public int CheckRetries;

        /// <summary>
        /// The number of the next request id the native side generates. Ids
        /// start over with each new page, and are never reused within one
        /// (spec section 7).
        /// </summary>
        public int NextRequestNumber;

        /// <summary>
        /// The calls the native side made and waits for the answer of, by
        /// request id (spec sections 4, 12).
        /// </summary>
        public Dictionary<string, PendingCall> Outstanding = new(StringComparer.Ordinal);

        /// <summary>
        /// The calls and events made before the page is confirmed, in order:
        /// they are sent, in order, once it is (spec section 13.6).
        /// </summary>
        public List<QueuedMessage> Queue = new();

        /// <summary>
        /// The total UTF-8 size of the messages in <see cref="Queue"/>, in
        /// bytes, counted against the queue bound (spec section 13.6).
        /// </summary>
        public long QueuedBytes;

        /// <summary>
        /// Whether the queue is being flushed: a message
        /// made while the drain runs joins the queue instead of being sent
        /// ahead of the queued messages (spec section 13.6).
        /// </summary>
        public bool Flushing;

        /// <summary>
        /// The origin of the page's top-level document, recorded from the
        /// <c>slimbridge.hello</c> that completed its handshake, or <c>null</c>
        /// while it is not known or opaque. Application-level messages are
        /// delivered only while the delivery allowlist allows it (spec section
        /// 12.1).
        /// </summary>
        public WebOrigin? Origin;

        /// <summary>
        /// Whether the page's document committed before its
        /// <c>Content-Security-Policy</c> classification was known (issue
        /// #196): its messages are not authorized by their URL's origin, and
        /// the delivery origin recorded from its hello is withheld. What the
        /// withheld origin does to delivery depends on the delivery allowlist
        /// (<see cref="DeliveryWaitsForClassification"/>): a rule that could
        /// still make delivery eligible once the origin is known — a nonempty
        /// set of exact origins — holds application-level messages in the
        /// page's queue, those queued before the hello and those made after
        /// it alike, in one order, until the transport reports the
        /// classification (<see cref="BridgeCore.DocumentClassification"/>);
        /// one that allows an opaque origin delivers to the document as an
        /// opaque origin's from the start, and one that can never allow any
        /// origin (an empty list) refuses the messages at once, like a closed
        /// delivery's — neither waits for a classification that cannot make
        /// delivery eligible.
        /// </summary>
        public bool ClassificationPending;

        /// <summary>
        /// Whether the transport reported the page's document as sandboxed
        /// into an opaque origin. A message that arrived before the report and
        /// is handled after it is judged by the opaque origin, not by the URL
        /// it arrived with.
        /// </summary>
        public bool Sandboxed;

        /// <summary>The messages received from the page and not handled yet (spec section 10.2).</summary>
        public readonly Backlog Backlog = new();
    }

    /// <summary>
    /// The messages of one page that wait to be parsed and applied (spec
    /// section 10.2). A message counts from when it is received until it is
    /// applied, parsed or not, so that parsed messages cannot pile up while
    /// the web view's thread is busy.
    /// </summary>
    private sealed class Backlog
    {
        /// <summary>The number of waiting messages.</summary>
        public int Count;

        /// <summary>The total UTF-8 size of the waiting messages, in bytes.</summary>
        public long Bytes;

        /// <summary>
        /// The number of the step that waits for the messages received before
        /// it (<see cref="AfterWaitingMessages"/>), or 0.
        /// </summary>
        public int WaitingStep;

        /// <summary>The number of the last such step.</summary>
        public int LastStep;

        /// <summary>Whether the waiting step sends the ready signal in any case.</summary>
        public bool ReadyWaiting;

        /// <summary>Whether a message was dropped unread since the latest ping: it could have been the answer.</summary>
        public bool DroppedMessage;

        /// <summary>
        /// Whether the page is gone: its messages are neither parsed nor
        /// applied any more. The parse worker reads it.
        /// </summary>
        public volatile bool Discarded;
    }

    /// <summary>What the parse worker read from one message.</summary>
    private sealed class ParsedMessage
    {
        /// <summary>The message, or <c>null</c> when <see cref="Error"/> says why it could not be parsed.</summary>
        public JsonValue? Value { get; init; }

        /// <summary>Why the message could not be parsed.</summary>
        public JsonParseException? Error { get; init; }

        /// <summary>
        /// The versions a <c>slimbridge.hello</c> offers, or <c>null</c> when
        /// they are not valid or the message is another one. The worker reads
        /// them: a page of any origin may send a hello, with a list as long
        /// as the size limit allows.
        /// </summary>
        public HashSet<int>? OfferedVersions { get; init; }
    }

    /// <summary>
    /// A call the native side made and waits for the answer of (spec sections
    /// 4, 9.3): the request text, the task that settles it, and the state of
    /// its timeout and cancellation.
    /// </summary>
    private sealed class PendingCall
    {
        public PendingCall(string text, TaskCompletionSource<JsonValue> completion, int generation)
        {
            Text = text;
            Completion = completion;
            Generation = generation;
        }

        /// <summary>The JSON text of the request.</summary>
        public string Text { get; }

        /// <summary>Settles the call: with the page's result, or with the error it fails with.</summary>
        public TaskCompletionSource<JsonValue> Completion { get; }

        /// <summary>The document generation the call belongs to: a settlement of an older generation settles nothing (spec section 7).</summary>
        public int Generation { get; }

        /// <summary>The caller's token: cancelling it fails the call with -32002 (spec section 9.3).</summary>
        public CancellationToken CallerToken { get; set; }

        /// <summary>Unregisters the caller's cancellation callback when the call is settled.</summary>
        public CancellationTokenRegistration CallerRegistration { get; set; }

        /// <summary>
        /// The source of the timeout: cancelled when the deadline elapses, and
        /// disposed when the call is settled by any other path. <c>null</c>
        /// when the timeout is disabled.
        /// </summary>
        public CancellationTokenSource? Timeout { get; set; }

        /// <summary>
        /// The deadline of the timeout as a <see cref="Stopwatch"/> timestamp,
        /// or 0 when the timeout is disabled. It is rechecked when the response
        /// arrives, because the timer callback may not have run yet.
        /// </summary>
        public long Deadline { get; set; }

        /// <summary>The timeout the call was made with, for its message.</summary>
        public TimeSpan EffectiveTimeout { get; set; }
    }

    /// <summary>A message waiting in the page's queue (spec section 13.6).</summary>
    private abstract class QueuedMessage
    {
        protected QueuedMessage(long bytes) => Bytes = bytes;

        /// <summary>The JSON text of the message.</summary>
        public abstract string Text { get; }

        /// <summary>
        /// The message's UTF-8 size in bytes (spec section 10), counted against
        /// the queue bound (spec section 13.6).
        /// </summary>
        public long Bytes { get; }

        /// <summary>
        /// Whether the diagnostics hook made the message while it was reporting
        /// a refused delivery: a refusal of this message is not reported again,
        /// so a hook that forwards diagnostics to the page cannot keep the
        /// drain running forever.
        /// </summary>
        public bool QuietRefusal { get; init; }
    }

    /// <summary>A call waiting until the page is confirmed (spec section 13.6).</summary>
    private sealed class QueuedCall : QueuedMessage
    {
        public QueuedCall(string id, PendingCall pending)
            : base(ProtocolRules.Utf8Size(pending.Text)) =>
            (Id, Pending) = (id, pending);

        /// <summary>The request's id.</summary>
        public string Id { get; }

        /// <summary>The call's pending state.</summary>
        public PendingCall Pending { get; }

        /// <summary>The request text.</summary>
        public override string Text => Pending.Text;
    }

    /// <summary>An event waiting until the page is confirmed (spec section 13.6).</summary>
    private sealed class QueuedEvent : QueuedMessage
    {
        public QueuedEvent(string name, string text)
            : base(ProtocolRules.Utf8Size(text)) =>
            (Name, Text) = (name, text);

        /// <summary>The event's name, for the drop report.</summary>
        public string Name { get; }

        /// <summary>The event text.</summary>
        public override string Text { get; }
    }

    private readonly int _maxMessageSize;
    private readonly Action<Diagnostic>? _onDiagnostic;
    private readonly Action<Action> _post;
    private readonly Action<Action> _parse;

    private readonly Dictionary<string, MethodHandler> _handlers = new(StringComparer.Ordinal);

    /// <summary>
    /// The origin allowlist of each module (issue #15). A module without one
    /// is not callable from any origin.
    /// </summary>
    private readonly Dictionary<string, OriginRule> _allowedOrigins = new(StringComparer.Ordinal);

    /// <summary>
    /// The origin allowlist for native-to-JS delivery (spec section 12.1).
    /// <c>null</c>, the default, delivers no application-level message.
    /// </summary>
    private OriginRule? _deliveryOrigins;

    /// <summary>
    /// Whether a refused delivery is being reported. A message the diagnostics
    /// hook makes meanwhile is still refused when its page is not allowed, but
    /// that refusal is not reported again: a hook that forwards every
    /// diagnostic to the page would otherwise reenter itself without end.
    /// </summary>
    private bool _reportingDeliveryRefusal;

    /// <summary>
    /// Whether a queue-overflow drop is being reported. A diagnostics hook that
    /// forwards every diagnostic to the page as an event would otherwise reenter
    /// itself without end: the forwarded event meets the same full queue and is
    /// dropped with another report, and on .NET the recursion ends in a
    /// StackOverflowException that no handler can catch. As with the delivery
    /// refusal, the drop made while an overflow report runs is not reported
    /// again.
    /// </summary>
    private bool _reportingQueueOverflow;

    /// <summary>The same for an event dropped because the page is not connected.</summary>
    private bool _reportingUnconnectedDrop;

    /// <summary>
    /// The number of the latest ping. It is never reset, so that a late answer
    /// from an earlier page cannot match a ping to this one.
    /// </summary>
    private long _lastPingNumber;

    /// <summary>
    /// The page native-to-JS messages go to. A navigation or a reload replaces
    /// it with a fresh state (<see cref="PageStarted"/>): the handshake state
    /// lasts for the lifetime of the page (spec section 13.4).
    /// </summary>
    private PageState _page = new();

    /// <summary>
    /// The document generation: moved on by <see cref="PageStarted"/> every
    /// time a new page begins. A request remembers the generation it was
    /// received in, and its reply goes out only while that generation is still
    /// the current one.
    /// </summary>
    private int _generation;

    private bool _detached;

    /// <summary>A core with the size limit <paramref name="maxMessageSize"/>.</summary>
    /// <param name="maxMessageSize">The size limit, in UTF-8 bytes.</param>
    /// <param name="onDiagnostic">Receives protocol problems.</param>
    /// <param name="post">Runs an action on the thread that owns the web view.</param>
    /// <param name="parse">Runs the parsing of a message, one at a time and in
    /// order: on a worker in the bridge, and in place by default. It must
    /// parse in place when <paramref name="post"/> cannot come back to the
    /// thread that owns the web view.</param>
    public BridgeCore(int maxMessageSize, Action<Diagnostic>? onDiagnostic, Action<Action> post, Action<Action>? parse = null)
    {
        if (maxMessageSize < ProtocolRules.MinimumMaxMessageSize)
            throw new ArgumentException(
                $"maxMessageSize must be at least {ProtocolRules.MinimumMaxMessageSize} bytes (spec section 10)",
                nameof(maxMessageSize));
        _maxMessageSize = maxMessageSize;
        QueueSizeLimit = Math.Max(ProtocolRules.QueueSizeLimit, maxMessageSize);
        BacklogSizeLimit = QueueSizeLimit;
        _onDiagnostic = onDiagnostic;
        _post = post;
        _parse = parse ?? (static action => action());
    }

    /// <summary>The size limit of this bridge, in UTF-8 bytes.</summary>
    public int MaxMessageSize => _maxMessageSize;

    /// <summary>
    /// The pre-handshake queue size bound (spec section 13.6): the larger of
    /// 16 MiB and <see cref="MaxMessageSize"/>, so a message within the size
    /// limit always fits in an empty queue. Tests lower it to fill a small
    /// queue; it is not a public option.
    /// </summary>
    internal long QueueSizeLimit { get; set; }

    /// <summary>
    /// The total UTF-8 size of the current page's queued messages, in bytes
    /// (spec section 13.6). Tests read this to check the queue bound's
    /// accounting: that the total goes up as messages join and down as they
    /// leave.
    /// </summary>
    internal long QueuedBytes => _page.QueuedBytes;

    /// <summary>Whether the current page is known to be connected, for the tests.</summary>
    internal bool IsPageConfirmed => _page.Connection == Connection.Confirmed;

    /// <summary>Whether the connection check of the current page failed, for the tests.</summary>
    internal bool HasCheckFailed => _page.Connection == Connection.Failed;

    /// <summary>
    /// The bound on the total size of the received messages that wait (spec
    /// section 10.2): the larger of 16 MiB and <see cref="MaxMessageSize"/>.
    /// Tests lower it; it is not a public option.
    /// </summary>
    internal long BacklogSizeLimit { get; set; }

    /// <summary>The bound on the number of the received messages that wait (spec section 10.2). Tests lower it.</summary>
    internal int BacklogCountLimit { get; set; } = ProtocolRules.BacklogCountLimit;

    /// <summary>The total UTF-8 size of the current page's messages that wait, in bytes, for the tests.</summary>
    internal long BacklogBytes => _page.Backlog.Bytes;

    /// <summary>
    /// Registers the handler for a method name (<c>module.member</c>,
    /// lowerCamelCase segments, at most 128 characters).
    /// </summary>
    /// <exception cref="BridgeRegistrationException">For an invalid name, a name in the reserved
    /// <c>slimbridge</c> module, or a name that already has a handler.</exception>
    public void Register(string method, MethodHandler handler)
    {
        if (!ProtocolRules.IsValidName(method))
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.InvalidName, method, $"Not a valid method name: {method}");
        if (method.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal))
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.ReservedName, method, $"The slimbridge module is reserved: {method}");
        if (_handlers.ContainsKey(method))
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.AlreadyRegistered, method, $"A handler is already registered for {method}");
        _handlers[method] = handler;
    }

    /// <summary>Removes the handler for <paramref name="method"/>. Later requests get -32601. Returns whether it had one.</summary>
    public bool Unregister(string method) => _handlers.Remove(method);

    /// <summary>
    /// Replaces the origin allowlist of <paramref name="module"/>: the origins
    /// whose documents may call its methods. A module without an allowlist is
    /// not callable from any origin.
    /// </summary>
    /// <exception cref="BridgeRegistrationException">With
    /// <see cref="BridgeRegistrationException.Reason.InvalidModule"/> when
    /// <paramref name="module"/> is not one lowerCamelCase segment, with
    /// <see cref="BridgeRegistrationException.Reason.ReservedName"/> for
    /// <c>slimbridge</c>, or with
    /// <see cref="BridgeRegistrationException.Reason.InvalidOrigin"/> when an
    /// entry of <paramref name="allowed"/> is not an origin. Nothing changes
    /// then.</exception>
    public void SetAllowedOrigins(string module, AllowedOrigins allowed)
    {
        ArgumentNullException.ThrowIfNull(module);
        ArgumentNullException.ThrowIfNull(allowed);
        if (!ProtocolRules.IsValidModuleName(module))
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.InvalidModule, module, $"Not a valid module name: {module}");
        if (module == ProtocolRules.ReservedModule)
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.ReservedName, module, $"The slimbridge module is reserved: {module}");
        try
        {
            _allowedOrigins[module] = OriginRule.Parse(allowed);
        }
        catch (BridgeOriginException error)
        {
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.InvalidOrigin, error.Entry, error.Message);
        }
    }

    /// <summary>Removes the origin allowlist of <paramref name="module"/>: no origin may call it. Returns whether it had one.</summary>
    public bool RemoveAllowedOrigins(string module) => _allowedOrigins.Remove(module);

    /// <summary>
    /// Replaces the delivery allowlist: the origins of the pages that
    /// application-level messages (<see cref="Emit"/>, <see cref="CallAsync"/>)
    /// may be delivered to (spec section 12.1). It applies to the next message
    /// sent, including messages already queued. When the new rule no longer
    /// holds delivery for a connected page's unknown CSP classification
    /// (issue #196) — one that allows an opaque origin does not, and neither
    /// does one that can never make delivery eligible, an explicitly empty
    /// list of exact origins — the messages held for that classification are
    /// flushed here, in order, like <see cref="DocumentClassification"/>'s
    /// flush: a queued call whose deadline elapsed or that was cancelled is
    /// settled instead of sent, a message the new rule refuses is refused like
    /// any closed delivery's, and a classification that never arrives cannot
    /// strand the page's queue. A diagnostic callback of a failed delivery
    /// that tightens the rule back to a holding rule while the flush runs
    /// re-holds the unsent messages instead of the flush refusing them: they
    /// wait for the classification, like any held message.
    /// </summary>
    /// <param name="allowed">The delivery allowlist that replaces the previous
    /// one.</param>
    /// <param name="send">Sends the queued messages the flush delivers.</param>
    /// <exception cref="BridgeRegistrationException">With
    /// <see cref="BridgeRegistrationException.Reason.InvalidOrigin"/> when an
    /// entry of <paramref name="allowed"/> is not an origin. Nothing changes
    /// then.</exception>
    public void SetDeliveryAllowedOrigins(AllowedOrigins allowed, Action<string> send)
    {
        ArgumentNullException.ThrowIfNull(allowed);
        try
        {
            _deliveryOrigins = OriginRule.Parse(allowed);
        }
        catch (BridgeOriginException error)
        {
            throw new BridgeRegistrationException(
                BridgeRegistrationException.Reason.InvalidOrigin, error.Entry, error.Message);
        }
        // The new rule can lift the hold on a page whose document's CSP
        // classification is still unknown (issue #196): a rule that decides
        // delivery without the withheld origin — one that allows an opaque
        // origin, or one that allows no origin at all (an explicitly empty
        // list), so that the classification could never make delivery
        // eligible — ends the hold, and the held messages are settled here,
        // in order, like the classification's flush: deliverable ones are
        // sent, refused ones are refused like any closed delivery's — a
        // queued call has its deadline and cancellation rechecked by the
        // flush like any queued message's — instead of stranding them until
        // a classification that may never arrive. A queue that is not held
        // needs no flush: messages made before the page is confirmed are
        // flushed when it is, a running flush rechecks every message against the new rule, and
        // otherwise the queue is empty.
        DrainReleasedQueue(send);
    }

    /// <summary>
    /// Removes the delivery allowlist: no application-level message is
    /// delivered until <see cref="SetDeliveryAllowedOrigins"/> sets one again.
    /// Returns whether there was one. The messages a holding rule left in the
    /// queue — waiting for a classification that can no longer make delivery
    /// eligible — are settled or dropped here, like the gate refuses them,
    /// instead of stranding them until the page goes away. Each one is checked
    /// against the rule that stands when its turn comes: a diagnostic callback
    /// of a refusal that sets an allowlist again decides the remaining ones.
    /// </summary>
    /// <param name="send">Sends the queued messages that such a callback makes
    /// deliverable again.</param>
    public bool RemoveDeliveryAllowedOrigins(Action<string> send)
    {
        if (_deliveryOrigins == null) return false;
        _deliveryOrigins = null;
        // Closing delivery ends the hold: the classification cannot make
        // delivery eligible any more, so the held messages are refused like
        // the gate refuses any message of a closed delivery, in the order the
        // queue kept. A queue that is not held is empty where it matters: a
        // message queued before the page is confirmed waits for that, and the
        // flush then gates it under the rule that stands then, so an
        // allowlist set later still covers it; a running flush rechecks every
        // message against the closed allowlist itself.
        DrainReleasedQueue(send);
        return true;
    }

    /// <summary>
    /// Drains the queue of a confirmed page: when it is confirmed, when its
    /// document is classified, and after a change of the delivery allowlist.
    /// The queue stays while the rule that stands now holds it for the
    /// document's unknown CSP classification (issue #196). A running flush is
    /// left to finish: it rechecks every message against the new rule.
    /// </summary>
    private void DrainReleasedQueue(Action<string> send)
    {
        PageState page = _page;
        if (_detached || page.Connection != Connection.Confirmed || page.Flushing || DeliveryWaitsForClassification(page)) return;
        page.Flushing = true;
        try
        {
            FlushQueue(send);
        }
        finally
        {
            page.Flushing = false;
        }
    }

    /// <summary>Whether the delivery allowlist allows the origin recorded for <paramref name="page"/> (spec section 12.1). Closed without an allowlist.</summary>
    private bool DeliveryAllows(PageState page) => _deliveryOrigins?.Allows(page.Origin) ?? false;

    /// <summary>
    /// Whether delivery to <paramref name="page"/> waits for its document's
    /// CSP classification (issue #196): the classification is unknown, so the
    /// delivery origin is withheld, and the delivery allowlist can still make
    /// delivery eligible once the document's origin is known — only a rule
    /// with a nonempty set of exact origins can. A rule that allows an opaque
    /// origin (<see cref="AllowedOrigins.AnyOrigin"/>) decides delivery without it:
    /// the document is then opaque for delivery for good, like a classified
    /// sandboxed one's — the gate allows its messages exactly as it allows an
    /// opaque document's — and a classification that never arrives cannot
    /// strand the page's queue. An explicitly empty list decides it the same
    /// way for the other reason: it allows no origin at all, so no
    /// classification could make delivery eligible under it. Delivery that is
    /// closed (no allowlist) never waits either: the classification cannot
    /// make delivery eligible, so the gate refuses the messages at once, like
    /// a classified page's, instead of retaining them for a classification
    /// that may never arrive. A document that is never classified stays
    /// withheld for its whole life under a rule that waits (fail-closed).
    /// </summary>
    private bool DeliveryWaitsForClassification(PageState page) =>
        _deliveryOrigins != null && page.ClassificationPending && _deliveryOrigins.HasExactOrigins;

    /// <summary>
    /// Whether a message made now goes straight to the transport instead of
    /// joining the page's queue: the page is confirmed, no flush is
    /// running, nothing waits in the queue — a message never overtakes one
    /// that waits (spec section 13.6), even when the delivery allowlist
    /// changed while the page waited for its classification — and delivery
    /// does not wait for the document's unknown CSP classification (issue
    /// #196, <see cref="DeliveryWaitsForClassification"/>).
    /// </summary>
    private bool SendsImmediately(PageState page) =>
        page.Connection == Connection.Confirmed && !page.Flushing && page.Queue.Count == 0 && !DeliveryWaitsForClassification(page);

    /// <summary>
    /// Reports a refused delivery of <paramref name="what"/> to
    /// <paramref name="page"/> (spec section 12.1). The refusal of a message
    /// the diagnostics hook made while reporting a refusal is not reported:
    /// <paramref name="quiet"/> for a queued message made then, or a refusal
    /// that happens while a report runs.
    /// </summary>
    private void ReportDeliveryRefused(string what, PageState page, bool quiet = false)
    {
        if (quiet || _reportingDeliveryRefusal) return;
        _reportingDeliveryRefusal = true;
        try
        {
            Report(DiagnosticKind.DeliveryOriginNotAllowed,
                $"Did not deliver {what} to the page: its origin ({page.Origin?.ToString() ?? "null"}) is not allowed for delivery");
        }
        finally
        {
            _reportingDeliveryRefusal = false;
        }
    }

    /// <summary>
    /// Reports the drop of <paramref name="eventName"/> because the
    /// pre-handshake queue is full (spec section 13.6). The drop of a message
    /// the diagnostics hook made while an overflow report runs is not reported:
    /// the hook's event meets the same full queue, and reporting its drop too
    /// would reenter without end, as with the delivery refusal.
    /// </summary>
    private void ReportQueueOverflow(string eventName)
    {
        if (_reportingQueueOverflow) return;
        _reportingQueueOverflow = true;
        try
        {
            Report(DiagnosticKind.EventDropped, $"Dropped the event {eventName}: the pre-handshake queue is full");
        }
        finally
        {
            _reportingQueueOverflow = false;
        }
    }

    /// <summary>
    /// Reports the drop of <paramref name="eventName"/> because the page did
    /// not turn out to be connected (spec section 13.4). The drop of an event
    /// the diagnostics hook made while this report runs is not reported, for
    /// the same reason as in <see cref="ReportQueueOverflow"/>.
    /// </summary>
    private void ReportUnconnectedDrop(string eventName)
    {
        if (_reportingUnconnectedDrop) return;
        _reportingUnconnectedDrop = true;
        try
        {
            Report(DiagnosticKind.EventDropped, $"Dropped the event {eventName}: the page is not connected");
        }
        finally
        {
            _reportingUnconnectedDrop = false;
        }
    }

    /// <summary>The -32004 error of a call refused by the delivery allowlist (spec section 12.1).</summary>
    private static BridgeException DeliveryRefused() =>
        NotConnected("the page's origin is not allowed for delivery");

    /// <summary>
    /// Stops answering: later messages are ignored, and handlers still running
    /// get no reply. The page's queued and outstanding calls are rejected with
    /// Not connected (-32004), as when the page goes away, since their
    /// responses can no longer arrive, and its queued events are dropped and
    /// reported. An intentional detach is not a protocol problem.
    /// </summary>
    public void Detach()
    {
        if (_detached) return;
        _detached = true;
        PageState gone = _page;
        _page = new PageState();
        SettlePageGone(gone, "the bridge was detached");
    }

    /// <summary>
    /// Tells the core that a new main-frame page began: the previous page is
    /// gone as far as the protocol is concerned, so its handshake state is
    /// dropped and the page that follows runs its own handshake (spec section
    /// 13.4). Its queued and outstanding calls are rejected with Not connected
    /// (-32004), and its queued events are dropped and reported (spec section
    /// 13.6).
    /// </summary>
    public void PageStarted()
    {
        if (_detached) return;
        // The document generation moves on: a reply to a request of the page
        // that is going away is dropped when it completes, so that it cannot
        // settle a call of the successor that reused the request's id (spec
        // section 7: a caller MAY start its IDs over once its page is gone).
        _generation++;
        // The new state is in place before the old one is settled and reported:
        // a diagnostic callback that makes a call or an event while the report
        // runs belongs to the new page, where it waits for the handshake.
        PageState gone = _page;
        _page = new PageState();
        SettlePageGone(gone, "the page went away");
    }

    /// <summary>
    /// Settles what a page left behind: its calls are rejected with Not
    /// connected (-32004) and its queued events are dropped and reported (spec
    /// section 13.6).
    /// </summary>
    private void SettlePageGone(PageState gone, string reason)
    {
        gone.Backlog.Discarded = true;
        foreach (PendingCall pending in gone.Outstanding.Values)
            Settle(pending, NotConnected(reason));
        foreach (QueuedMessage message in gone.Queue)
            SettleQueued(message, reason);
    }

    /// <summary>Settles one queued message as when its page went away (spec section 13.6).</summary>
    private void SettleQueued(QueuedMessage message, string reason)
    {
        if (message is QueuedCall call) Settle(call.Pending, NotConnected(reason));
        else Report(DiagnosticKind.EventDropped, $"Dropped the event {((QueuedEvent)message).Name}: {reason}");
    }

    /// <summary>
    /// Settles a queued call whose caller cancelled it or whose deadline
    /// elapsed while it waited, like every flush recheck does (spec section
    /// 9.3). Returns whether the call was settled here, so that its delivery
    /// gate is not consulted.
    /// </summary>
    private static bool SettleCancelledOrExpiredCall(QueuedCall call)
    {
        if (call.Pending.CallerToken.IsCancellationRequested)
        {
            Settle(call.Pending, CancelledError());
            return true;
        }
        // The timer can fire slightly before the timestamp reaches the
        // deadline: a timeout that already fired counts as elapsed too.
        if (call.Pending.Timeout is { IsCancellationRequested: true }
            || (call.Pending.Deadline != 0 && Stopwatch.GetTimestamp() >= call.Pending.Deadline))
        {
            Settle(call.Pending, TimeoutError(call.Pending.EffectiveTimeout));
            return true;
        }
        return false;
    }

    /// <summary>
    /// Applies the delivery gate of spec section 12.1 to one queued message
    /// the gate refuses: the call is settled with the -32004 of a refused
    /// delivery, the event is dropped, and both are reported — unless the
    /// message made the refusal quiet.
    /// </summary>
    private void RefuseQueued(QueuedMessage message, PageState page)
    {
        if (message is QueuedCall call)
        {
            ReportDeliveryRefused($"the request {call.Id}", page, call.QuietRefusal);
            Settle(call.Pending, DeliveryRefused());
        }
        else
        {
            QueuedEvent queuedEvent = (QueuedEvent)message;
            ReportDeliveryRefused($"the event {queuedEvent.Name}", page, queuedEvent.QuietRefusal);
        }
    }

    /// <summary>
    /// Sends the ready signal of the current page (spec section 13.4). The
    /// native side sends it at least once in each page, as soon as it can both
    /// receive a hello from the page and send messages to it.
    ///
    /// The signal never overtakes the messages received before it: a page
    /// that gets it before the result of its hello would send a second hello.
    /// </summary>
    public void SendReady(Action<string> send)
    {
        PageState page = _page;
        Backlog backlog = page.Backlog;
        // One signal is enough for the page, however often it is asked for.
        if (backlog.WaitingStep != 0)
        {
            backlog.ReadyWaiting = true;
            return;
        }
        if (backlog.Count == 0)
        {
            Send(send, ProtocolRules.Event("slimbridge.ready"));
            return;
        }
        backlog.ReadyWaiting = true;
        AfterWaitingMessages(page, send);
    }

    /// <summary>
    /// Runs the waiting step once the messages received so far are applied:
    /// the ready signal that was asked for, and the retry of the connection
    /// check (spec section 13.4).
    ///
    /// A newer step replaces one that still waits, so that the page gets one
    /// ready signal, behind everything that either of them waits for.
    /// </summary>
    private void AfterWaitingMessages(PageState page, Action<string> send)
    {
        Backlog backlog = page.Backlog;
        int step = ++backlog.LastStep;
        backlog.WaitingStep = step;
        _parse(() => _post(() =>
        {
            if (backlog.Discarded || backlog.WaitingStep != step) return;
            backlog.WaitingStep = 0;
            bool sendsReady = backlog.ReadyWaiting;
            backlog.ReadyWaiting = false;
            // A retry is due when no ping is awaited. A message that was
            // applied meanwhile can have confirmed the page or, with a hello,
            // started a newer check: the retry is off then.
            bool retries = RetryIsDue(page);
            if (!sendsReady && !retries) return;
            // Counted here: a retry that is off was never made.
            if (retries) page.CheckRetries++;
            Send(send, ProtocolRules.Event("slimbridge.ready"));
            // The report of a failed delivery can have retired the page, or
            // let a hello in.
            if (!backlog.Discarded && RetryIsDue(page)) SendPing(page, send);
        }));
    }

    /// <summary>Whether <paramref name="page"/> is being checked without a ping whose answer is awaited.</summary>
    private static bool RetryIsDue(PageState page) => page.Connection == Connection.Checking && page.PingId == null;

    // Sending (native to JS)

    /// <summary>
    /// Sends an event to the page (spec section 6).
    ///
    /// The event is fire and forget: it is never answered, so this returns when
    /// the event is queued or handed to the transport, not when the page
    /// received it. Events made before the page is confirmed to be connected
    /// wait in the queue and are sent, in order, once it is (spec sections 13.4
    /// and 13.6). Events made after a detach are dropped silently. An event to a
    /// page whose origin the delivery allowlist does not allow is dropped and
    /// reported as <see cref="DiagnosticKind.DeliveryOriginNotAllowed"/> (spec
    /// section 12.1).
    /// </summary>
    /// <param name="eventName">A valid, non-reserved event name (spec section 8).</param>
    /// <param name="data">The payload: <c>null</c> omits the <c>data</c> member;
    /// <see cref="JsonNull.Instance"/> sends an explicit <c>null</c> (spec section 6).</param>
    /// <param name="send">Sends the event to the page. A failure is reported as
    /// <see cref="DiagnosticKind.DeliveryError"/>.</param>
    /// <exception cref="ArgumentException">When the name is invalid or in the reserved
    /// <c>slimbridge</c> module.</exception>
    /// <exception cref="BridgeException">With -32003 (Message too large) when the
    /// event is over the size limit or nests deeper than the depth limit (spec
    /// section 10.1); the event is not sent and the problem is reported as
    /// <see cref="DiagnosticKind.EventTooLarge"/>.</exception>
    public void Emit(string eventName, JsonValue? data, Action<string> send)
    {
        if (!ProtocolRules.IsValidName(eventName))
            throw new ArgumentException($"Not a valid event name: {eventName}", nameof(eventName));
        if (eventName.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal))
            throw new ArgumentException($"The slimbridge module is reserved: {eventName}", nameof(eventName));
        // A detached bridge sends nothing; an intentional detach is not a
        // protocol problem, so the event is dropped without a diagnostic.
        if (_detached) return;
        string text = BuildEvent(eventName, data);
        if (_page.Connection == Connection.Failed)
        {
            ReportUnconnectedDrop(eventName);
            return;
        }
        // The immediate-send path, and the queue otherwise: a message made
        // while the flush runs or before the page is confirmed joins the
        // queue, and so does one made while delivery waits for the
        // document's unknown classification (issue #196, SendsImmediately) —
        // under an exact-origin allowlist the event then joins the messages
        // queued before it, instead of going out ahead of them or being
        // refused against the origin withheld from the page, and under
        // AllowedOrigins.AnyOrigin it goes out at once, as an opaque document's
        // messages do, without waiting for a classification that may never
        // arrive.
        if (SendsImmediately(_page))
        {
            // The delivery gate of spec section 12.1: a refused event is
            // dropped and reported, never sent. A queued event is checked when
            // the queue flushes instead.
            if (!DeliveryAllows(_page))
            {
                ReportDeliveryRefused($"the event {eventName}", _page);
                return;
            }
            Send(send, text);
        }
        else
        {
            QueuedEvent queued = new(eventName, text) { QuietRefusal = _reportingDeliveryRefusal && _page.Flushing };
            // The queue bound (spec section 13.6): an event that does not fit is
            // dropped and reported, and never queued.
            if (_page.QueuedBytes + queued.Bytes > QueueSizeLimit)
            {
                ReportQueueOverflow(eventName);
                return;
            }
            _page.QueuedBytes += queued.Bytes;
            _page.Queue.Add(queued);
        }
    }

    /// <summary>
    /// The JSON text of an event, within the size and depth limits (spec section
    /// 10.1). An event over them is not sent: it is reported as
    /// <see cref="DiagnosticKind.EventTooLarge"/>, and -32003 is thrown, as the
    /// spec asks of an API that can return an error.
    /// </summary>
    private string BuildEvent(string eventName, JsonValue? data)
    {
        var output = new StringBuilder();
        output.Append("{\"event\":").Append(JsonWriter.Quoted(eventName));
        if (data != null)
        {
            output.Append(",\"data\":");
            // The event object adds one level and its closing brace.
            long budget = _maxMessageSize - ProtocolRules.Utf8Size(output.ToString()) - 1;
            JsonWriter.Outcome outcome = budget < 0
                ? JsonWriter.Outcome.TooLarge
                : JsonWriter.Write(data, output, JsonParser.MaxDepth - 1, budget);
            if (outcome != JsonWriter.Outcome.Written) TooLargeEvent(eventName, outcome);
        }
        output.Append('}');
        if (ProtocolRules.Utf8Size(output.ToString()) > _maxMessageSize) TooLargeEvent(eventName, JsonWriter.Outcome.TooLarge);
        return output.ToString();
    }

    /// <summary>Reports an event that is over the limits and throws -32003 for it (spec section 10.1).</summary>
    private void TooLargeEvent(string eventName, JsonWriter.Outcome outcome)
    {
        string why = outcome == JsonWriter.Outcome.TooDeep
            ? $"it nests deeper than {JsonParser.MaxDepth} levels"
            : $"it exceeds {_maxMessageSize} bytes";
        Report(DiagnosticKind.EventTooLarge, $"Did not send the event {eventName}: {why}");
        throw new BridgeException(ErrorCode.MessageTooLarge, $"Message too large: the event {why}");
    }

    /// <summary>
    /// Runs a method the page registered (spec sections 4, 9.3).
    ///
    /// The request is sent when the page is confirmed to be connected; calls
    /// made before that wait in the queue and are sent, in order, once it is
    /// (spec sections 13.4 and 13.6). Its timeout runs from when the call is
    /// made, even while the request is still queued (spec section 9.3).
    /// </summary>
    /// <param name="method">A valid, non-reserved method name (spec section 8).</param>
    /// <param name="parameters">The <c>params</c> object, or <c>null</c> for none (spec section 4).</param>
    /// <param name="timeout">How long to wait for the response. <c>null</c> uses
    /// the 30 second default; <see cref="TimeSpan.Zero"/> disables the timeout.
    /// The maximum is 4,294,967,294 milliseconds (about 49.7 days, the limit of
    /// the timer the timeout runs on); a longer timeout is rejected.</param>
    /// <param name="cancellationToken">Cancels the call: it fails with -32002 and,
    /// while it is still queued, is never sent (spec section 9.3).</param>
    /// <param name="send">Sends the request to the page. A failure settles the call
    /// with -32004.</param>
    /// <returns>The task completes with the page's <c>result</c>, which may be
    /// <see cref="JsonNull.Instance"/>, and faults with the errors the remarks
    /// list.</returns>
    /// <exception cref="ArgumentException">For an invalid or reserved name,
    /// a negative <paramref name="timeout"/>, or a <paramref name="timeout"/>
    /// over the maximum of 4,294,967,294 milliseconds (about 49.7 days).</exception>
    /// <remarks>The task faults with a <see cref="BridgeException"/>: the page's
    /// error object when it answers with one (<see cref="BridgeException.ErrorData"/>
    /// carries its <c>data</c>), or -32003 (Message too large, spec section
    /// 10.1), -32001 (Timeout), -32002 (Cancelled), and -32004 (Not connected:
    /// the page went away or did not turn out to be connected, the request was
    /// not delivered, the page's origin is not on the delivery allowlist, or
    /// the bridge was detached; spec sections 9.3, 12.1, 13.4, 13.6).</remarks>
    public Task<JsonValue> CallAsync(string method, JsonObject? parameters, TimeSpan? timeout, CancellationToken cancellationToken, Action<string> send)
    {
        // Everything runs synchronously on the calling thread: the returned
        // task completes when the response, the timeout, the cancellation, or
        // the page going away settles the call. A validation failure faults the
        // task, like any other outcome.
        try
        {
            return StartCall(method, parameters, timeout, cancellationToken, send);
        }
        catch (Exception error)
        {
            return Task.FromException<JsonValue>(error);
        }
    }

    private Task<JsonValue> StartCall(string method, JsonObject? parameters, TimeSpan? timeout, CancellationToken cancellationToken, Action<string> send)
    {
        if (!ProtocolRules.IsValidName(method))
            throw new ArgumentException($"Not a valid method name: {method}", nameof(method));
        if (method.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal))
            throw new ArgumentException($"The slimbridge module is reserved: {method}", nameof(method));
        TimeSpan effective = timeout ?? ProtocolRules.DefaultCallTimeout;
        if (effective < TimeSpan.Zero)
            throw new ArgumentOutOfRangeException(nameof(timeout), timeout, "The timeout must not be negative");
        // CancelAfter on .NET 10 cannot run a delay longer than the timer's
        // maximum supported timeout (4,294,967,294 milliseconds): reject it
        // here, so the call fails with a clear argument error instead of an
        // exception from the timer.
        if (effective > ProtocolRules.MaxCallTimeout)
            throw new ArgumentOutOfRangeException(
                nameof(timeout), timeout,
                $"The timeout must be at most {ProtocolRules.MaxCallTimeout.TotalMilliseconds:N0} milliseconds (about 49.7 days)");
        // A detached bridge sends nothing, so a request could never be answered:
        // fail it now instead of queuing it for a handshake that cannot come.
        if (_detached) throw NotConnected("the bridge was detached");

        // The id and the size and depth checks happen when the call is made,
        // before the request is queued (spec sections 7, 10.1).
        _page.NextRequestNumber++;
        string id = ProtocolRules.RequestIdPrefix + _page.NextRequestNumber;
        string text = BuildRequest(id, method, parameters);

        // Nothing waits for a page that did not turn out to be connected. A
        // caller that already cancelled gets -32002, as below.
        if (_page.Connection == Connection.Failed)
        {
            if (cancellationToken.IsCancellationRequested) throw CancelledError();
            throw NotConnected(PageNotConnected);
        }

        // The delivery gate of spec section 12.1, on the immediate-send path:
        // a refused call is settled locally with -32004 before it is
        // registered, so no timeout starts and the request is never sent. A
        // call queued before the page is confirmed, or while delivery waits
        // for the document's unknown classification (issue #196,
        // SendsImmediately), is checked when the queue flushes instead. A
        // caller that already cancelled gets -32002, as on an allowed page and
        // on the queued path, and nothing is reported.
        if (SendsImmediately(_page) && !DeliveryAllows(_page))
        {
            if (cancellationToken.IsCancellationRequested) throw CancelledError();
            ReportDeliveryRefused($"the request {id}", _page);
            throw DeliveryRefused();
        }

        // The queue bound (spec section 13.6): a call that would join the
        // queue but does not fit is rejected with -32004, before any timeout
        // task or queue entry is created for it. A caller that already
        // cancelled gets -32002 instead, as the delivery gate above and the
        // queued path below give it: the bound must not turn the caller's own
        // cancellation into a connection failure (spec section 9.3).
        if (!SendsImmediately(_page))
        {
            long bytes = ProtocolRules.Utf8Size(text);
            if (_page.QueuedBytes + bytes > QueueSizeLimit)
            {
                if (cancellationToken.IsCancellationRequested) throw CancelledError();
                throw NotConnected("the pre-handshake queue is full");
            }
        }

        // The page generation the call belongs to: request ids start over with
        // each new page (spec section 7), so a settlement that outlived its
        // page must not settle the new page's call with the same id.
        int generation = _generation;
        var completion = new TaskCompletionSource<JsonValue>(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending = new PendingCall(text, completion, generation)
        {
            CallerToken = cancellationToken,
            EffectiveTimeout = effective,
            Deadline = effective > TimeSpan.Zero
                ? Stopwatch.GetTimestamp() + (long)(effective.Ticks * (double)Stopwatch.Frequency / TimeSpan.TicksPerSecond)
                : 0,
        };
        if (effective > TimeSpan.Zero)
        {
            CancellationTokenSource timeoutSource = new();
            pending.Timeout = timeoutSource;
            timeoutSource.Token.Register(() => _post(() => SettleCall(id, generation, TimeoutError(effective))));
            timeoutSource.CancelAfter(effective);
        }
        // The same one delivery policy as above (SendsImmediately): under an
        // exact-origin allowlist the request waits in the queue with the
        // messages queued before the hello (issue #196), instead of going out
        // ahead of them; under AllowedOrigins.AnyOrigin it is sent at once, as an
        // opaque document's calls are.
        if (SendsImmediately(_page))
        {
            _page.Outstanding[id] = pending;
            pending.CallerRegistration = cancellationToken.Register(() => _post(() => SettleCall(id, generation, CancelledError())));
            if (cancellationToken.IsCancellationRequested)
            {
                // The caller cancelled while the call was being registered:
                // settle it here, so a cancelled caller cannot make the page
                // run a request with side effects (spec section 9.3).
                SettleCall(id, generation, CancelledError());
                return completion.Task;
            }
            if (!TrySend(send, text)) SettleCall(id, generation, NotConnected("the message was not delivered to the page"));
            return completion.Task;
        }
        QueuedCall queuedCall = new(id, pending) { QuietRefusal = _reportingDeliveryRefusal && _page.Flushing };
        _page.QueuedBytes += queuedCall.Bytes;
        _page.Queue.Add(queuedCall);
        pending.CallerRegistration = cancellationToken.Register(() => _post(() => SettleCall(id, generation, CancelledError())));
        if (cancellationToken.IsCancellationRequested) SettleCall(id, generation, CancelledError());
        return completion.Task;
    }

    /// <summary>
    /// The JSON text of a request, within the size and depth limits (spec section
    /// 10.1). A request over them is not sent: the call is rejected with -32003
    /// where the call was made.
    /// </summary>
    private string BuildRequest(string id, string method, JsonObject? parameters)
    {
        var output = new StringBuilder();
        output.Append("{\"id\":").Append(JsonWriter.Quoted(id)).Append(",\"method\":").Append(JsonWriter.Quoted(method));
        if (parameters != null)
        {
            output.Append(",\"params\":");
            // The request object adds one level and its closing brace.
            long budget = _maxMessageSize - ProtocolRules.Utf8Size(output.ToString()) - 1;
            JsonWriter.Outcome outcome = budget < 0
                ? JsonWriter.Outcome.TooLarge
                : JsonWriter.Write(parameters, output, JsonParser.MaxDepth - 1, budget);
            if (outcome != JsonWriter.Outcome.Written) throw TooLargeRequest(outcome);
        }
        output.Append('}');
        if (ProtocolRules.Utf8Size(output.ToString()) > _maxMessageSize) throw TooLargeRequest(JsonWriter.Outcome.TooLarge);
        return output.ToString();
    }

    /// <summary>The -32003 error of a request that is over the limits (spec section 10.1).</summary>
    private BridgeException TooLargeRequest(JsonWriter.Outcome outcome) => new(
        ErrorCode.MessageTooLarge,
        outcome == JsonWriter.Outcome.TooDeep
            ? $"Message too large: the request nests deeper than {JsonParser.MaxDepth} levels"
            : $"Message too large: the request exceeds {_maxMessageSize} bytes");

    /// <summary>Settles the call with this id, if it is still outstanding or queued and the generation is still the current one (spec sections 7, 9.3).</summary>
    private void SettleCall(string id, int generation, BridgeException error)
    {
        if (generation != _generation) return;
        if (_page.Outstanding.TryGetValue(id, out PendingCall? pending))
        {
            _page.Outstanding.Remove(id);
            Settle(pending, error);
            return;
        }
        for (int i = 0; i < _page.Queue.Count; i++)
        {
            if (_page.Queue[i] is QueuedCall queued && queued.Id == id)
            {
                _page.QueuedBytes -= queued.Bytes;
                _page.Queue.RemoveAt(i);
                Settle(queued.Pending, error);
                return;
            }
        }
        // Already settled, or the page is gone: the request is no longer
        // outstanding, so there is nothing to do.
    }

    /// <summary>Settles one call with the page's result: cancels its timeout and ends its task. Only the first settlement counts (spec section 9.3).</summary>
    private static void Settle(PendingCall pending, JsonValue result)
    {
        CancelTimers(pending);
        pending.Completion.TrySetResult(result);
    }

    /// <summary>Settles one call with an error: cancels its timeout and ends its task. Only the first settlement counts (spec section 9.3).</summary>
    private static void Settle(PendingCall pending, BridgeException error)
    {
        CancelTimers(pending);
        pending.Completion.TrySetException(error);
    }

    /// <summary>Unregisters the call's callbacks and stops its timeout.</summary>
    private static void CancelTimers(PendingCall pending)
    {
        pending.CallerRegistration.Dispose();
        pending.Timeout?.Cancel();
        pending.Timeout?.Dispose();
    }

    /// <summary>Sends the whole queue, in order (spec section 13.6). Runs synchronously on the thread that owns the web view. Every entry is rechecked before it is sent: if the delivery allowlist was tightened while the drain runs — by a diagnostic callback of a failed delivery — back to a rule that holds the page's unknown CSP classification (issue #196), the unsent entries go back to the head of the queue, ahead of the messages the callback made, and the drain ends: they wait for the classification, and its flush delivers them in order. Throughout the drain the total keeps the unsent entries' bytes counted, so a message a diagnostic callback makes cannot consume the capacity a re-hold puts back in the queue (spec section 13.6). The same happens when a hello starts a new connection check meanwhile, which a diagnostic callback with a nested loop can let in: the rest waits for that check.</summary>
    private void FlushQueue(Action<string> send)
    {
        PageState page = _page;
        while (page.Queue.Count > 0 && page.Connection == Connection.Confirmed && !page.Backlog.Discarded)
        {
            // Each batch leaves the queue in one step, so a message made while
            // the drain runs — by a diagnostic callback of a failed delivery —
            // joins the queue and the drain picks it up, keeping the FIFO order.
            // The batch's bytes stay in the total while its entries are in it,
            // and each entry takes its bytes out as it leaves the queue for
            // processing, so the bound of spec section 13.6 stays exact: a
            // message a callback makes cannot consume the capacity the unsent
            // entries still hold, which the re-hold below puts back in the
            // queue.
            List<QueuedMessage> batch = page.Queue;
            page.Queue = new List<QueuedMessage>();
            for (int i = 0; i < batch.Count; i++)
            {
                if (page.Backlog.Discarded)
                {
                    // Detached, or the page went away, while the drain runs (by
                    // a diagnostic callback): the rest of the batch is settled
                    // like the page's queue.
                    string reason = _detached ? "the bridge was detached" : "the page went away";
                    for (int j = i; j < batch.Count; j++) SettleQueued(batch[j], reason);
                    return;
                }
                if (page.Connection == Connection.Failed)
                {
                    // A new check started and failed meanwhile.
                    batch.RemoveRange(0, i);
                    SettleUnconnected(page, batch);
                    return;
                }
                if (page.Connection != Connection.Confirmed || DeliveryWaitsForClassification(page))
                {
                    // A new check runs: the unsent entries wait for it. Or:
                    // The delivery allowlist was tightened while the drain runs —
                    // by the diagnostic callback of a failed delivery — back to a
                    // rule that does not allow the withheld origin, while the
                    // document's classification is still unknown: the hold is back.
                    // The unsent entries go back to the head of the queue, ahead
                    // of the messages the callback made, and the drain ends: like
                    // any held message they wait for the classification, and its
                    // flush delivers them in order, instead of the drain refusing
                    // them against an origin the document does not have yet.
                    // A call cancelled or expired while it was in the batch is
                    // settled first: its callback may have run already and
                    // found it nowhere, so nothing else would settle it.
                    batch.RemoveRange(0, i);
                    for (int k = batch.Count - 1; k >= 0; k--)
                    {
                        if (batch[k] is QueuedCall call && SettleCancelledOrExpiredCall(call))
                        {
                            page.QueuedBytes -= batch[k].Bytes;
                            batch.RemoveAt(k);
                        }
                    }
                    // The unsent entries go back to the queue with their bytes
                    // still counted: they never left the total, so the message a
                    // diagnostic callback made while the drain ran could not
                    // consume their capacity (spec section 13.6).
                    page.Queue.InsertRange(0, batch);
                    return;
                }
                // The entry has passed the last point where it can go back to
                // the queue — the hold check above — so its bytes leave the
                // total now, before the switch runs code that can call back:
                // the diagnostic callback of a failed delivery, a refusal
                // report. The message a callback makes is then measured
                // against the capacity the unsent tail still holds, and the
                // entry just processed holds none of it (spec section 13.6).
                page.QueuedBytes -= batch[i].Bytes;
                switch (batch[i])
                {
                    case QueuedCall call:
                        // A queued call is rechecked before it is sent (spec section
                        // 9.3): the caller may have cancelled it, or its deadline
                        // may have elapsed, while it waited in the queue. Such
                        // a call is settled here instead, so the page does not run a
                        // request that is cancelled or expired.
                        if (SettleCancelledOrExpiredCall(call)) break;
                        // Each queued message is checked against the delivery
                        // allowlist when it leaves the queue (spec section 12.1).
                        if (!DeliveryAllows(page))
                        {
                            RefuseQueued(call, page);
                            break;
                        }
                        page.Outstanding[call.Id] = call.Pending;
                        // The same settlement path as an immediate send: the
                        // failed request is removed from the page's outstanding
                        // calls, not just settled, so with a disabled timeout
                        // (no callback would ever remove it) repeated delivery
                        // failures do not accumulate entries.
                        if (!TrySend(send, call.Pending.Text)) SettleCall(call.Id, call.Pending.Generation, NotConnected("the message was not delivered to the page"));
                        break;
                    case QueuedEvent queuedEvent:
                        if (!DeliveryAllows(page))
                        {
                            RefuseQueued(queuedEvent, page);
                            break;
                        }
                        // Fire and forget: a delivery failure is reported as DeliveryError.
                        TrySend(send, queuedEvent.Text);
                        break;
                }
            }
        }
    }

    private static BridgeException CancelledError() => new(ErrorCode.Cancelled, "Cancelled");

    private static BridgeException TimeoutError(TimeSpan timeout) => new(ErrorCode.Timeout, $"Timeout: no response within {timeout}");

    private static BridgeException NotConnected(string reason) => new(ErrorCode.NotConnected, $"Not connected: {reason}");

    /// <summary>
    /// Handles one message from the page: checks its size here, parses it on
    /// the parse worker, and applies it back on the thread that owns the web
    /// view, in the order the messages arrived (spec section 10.2).
    /// </summary>
    /// <param name="text">The message, or <c>null</c> when it is not a string.</param>
    /// <param name="sourceUrl">The URL of the document that sent it, as the
    /// transport reports it (<c>CoreWebView2WebMessageReceivedEventArgs.Source</c>).
    /// Its origin is checked against the allowlist of the requested method's
    /// module; a URL without a tuple origin is treated as opaque.</param>
    /// <param name="send">Sends a response or event back to the page. Exceptions are reported as
    /// <see cref="DiagnosticKind.DeliveryError"/>.</param>
    public void Receive(string? text, string? sourceUrl, Action<string> send)
    {
        if (_detached) return;
        if (text == null)
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a message that is not a string");
            return;
        }
        // Size limit before parsing (spec section 10.2).
        long size = ProtocolRules.Utf8Size(text);
        if (size > _maxMessageSize)
        {
            Report(DiagnosticKind.MessageTooLarge, $"Dropped a message of {size} bytes; the limit is {_maxMessageSize}");
            return;
        }
        PageState page = _page;
        Backlog backlog = page.Backlog;
        if (backlog.Bytes + size > BacklogSizeLimit || backlog.Count >= BacklogCountLimit)
        {
            backlog.DroppedMessage = true;
            Report(DiagnosticKind.ParseQueueFull,
                $"Dropped a message of {size} bytes: {backlog.Count} messages of {backlog.Bytes} bytes already wait to be handled");
            return;
        }
        backlog.Count++;
        backlog.Bytes += size;
        _parse(() =>
        {
            if (backlog.Discarded) return;
            ParsedMessage parsed = Parse(text);
            _post(() =>
            {
                // The page went away, or the bridge was detached, while the
                // message waited: it belongs to no page any more.
                if (backlog.Discarded) return;
                // It counts until it is applied: a callback that runs a nested
                // loop can let more messages in meanwhile.
                try
                {
                    Apply(parsed, sourceUrl, send);
                }
                finally
                {
                    backlog.Count--;
                    backlog.Bytes -= size;
                }
                CheckAgainAfterDrop(page, send);
            });
        });
    }

    /// <summary>Parses one message. It runs on the parse worker, so it uses no state of the core.</summary>
    private static ParsedMessage Parse(string text)
    {
        JsonValue value;
        try
        {
            value = JsonParser.Parse(text);
        }
        catch (JsonParseException error)
        {
            return new ParsedMessage { Error = error };
        }
        bool isHello = value is JsonObject message && message.Get("method") is JsonString { Value: HelloMethod };
        return new ParsedMessage
        {
            Value = value,
            OfferedVersions = isHello ? Versions((((JsonObject)value).Get("params") as JsonObject)?.Get("versions")) : null,
        };
    }

    /// <summary>Applies the rows of spec section 11, in order, to one message.</summary>
    private void Apply(ParsedMessage parsed, string? sourceUrl, Action<string> send)
    {
        if (parsed.Error is { } error)
        {
            switch (error.Kind)
            {
                case JsonParseException.Reason.Syntax:
                    Report(DiagnosticKind.ParseError, "Dropped a message that is not valid JSON (-32700)", error);
                    break;
                case JsonParseException.Reason.DuplicateMember:
                    Report(DiagnosticKind.DuplicateMember, "Dropped a message with a duplicate member name", error);
                    break;
                default:
                    // Spec section 10: dropped like an oversized message. Not a
                    // parse error: the text may be valid JSON.
                    Report(DiagnosticKind.TooDeep, $"Dropped a message nested deeper than {JsonParser.MaxDepth} levels", error);
                    break;
            }
            return;
        }
        if (parsed.Value is not JsonObject message)
        {
            Report(DiagnosticKind.NotAnObject, "Dropped a message whose top-level value is not an object");
            return;
        }

        bool hasEvent = message.Contains("event");
        bool hasResponse = message.Contains("result") || message.Contains("error");
        if (message.Contains("method"))
        {
            ProcessRequest(message, hasOtherKinds: hasEvent || hasResponse, parsed.OfferedVersions, sourceUrl, send);
        }
        else if (hasEvent)
        {
            ProcessEvent(message, hasOtherKinds: hasResponse, send);
        }
        else if (hasResponse)
        {
            ProcessResponse(message, send);
        }
        else
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a message that matches no kind");
        }
    }

    private void ProcessRequest(JsonObject message, bool hasOtherKinds, HashSet<int>? offeredVersions, string? sourceUrl, Action<string> send)
    {
        string? id = message.Get("id") is JsonString idValue ? idValue.Value : null;
        if (id == null || !ProtocolRules.IsValidId(id))
        {
            Report(DiagnosticKind.MissingId, "Dropped a request without a valid id");
            return;
        }
        if (hasOtherKinds)
        {
            SendError(send, id, new BridgeException(ErrorCode.InvalidMessage, "Invalid message: members of several kinds"));
            return;
        }
        string? method = message.Get("method") is JsonString methodValue ? methodValue.Value : null;
        if (method == null || !ProtocolRules.IsValidName(method))
        {
            SendError(send, id, new BridgeException(ErrorCode.InvalidMessage, "Invalid message: method is not a valid name"));
            return;
        }
        JsonValue? paramsValue = message.Get("params");
        if (paramsValue != null && paramsValue is not JsonObject)
        {
            SendError(send, id, new BridgeException(ErrorCode.InvalidParams, "Invalid params: params must be an object"));
            return;
        }
        if (method == HelloMethod)
        {
            Hello(send, id, offeredVersions, sourceUrl);
            return;
        }
        if (_page.Version == null)
        {
            SendError(send, id, new BridgeException(ErrorCode.NotConnected, "Not connected: the handshake is not complete"));
            return;
        }
        // The origin check comes before the method lookup (spec section 9.2),
        // so that a disallowed origin cannot learn which methods exist. The
        // `slimbridge` module is not subject to the allowlist (spec section
        // 13.3); the reserved names other than hello are answered with
        // -32601 below.
        bool isReserved = method.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal);
        if (!isReserved)
        {
            // A page sends application requests only once it is connected, so
            // this one confirms it, even when it is refused below (spec
            // section 13.4).
            PageState page = _page;
            Confirm(page, send);
            // A diagnostic callback may have retired the page while its queue
            // was sent.
            if (page.Backlog.Discarded) return;
            string module = ProtocolRules.ModuleOf(method);
            // While the document's CSP classification is unknown (issue
            // #196), its messages are not authorized by their URL's origin:
            // the document's own origin is not known yet, and the previous
            // document's classification cannot authorize it either.
            WebOrigin? origin = DocumentOrigin(sourceUrl);
            if (!_allowedOrigins.TryGetValue(module, out OriginRule? rule) || !rule.Allows(origin))
            {
                string originText = origin?.ToString() ?? "null";
                Report(DiagnosticKind.OriginNotAllowed,
                    $"Answered a request for {method} from {originText} with -32000: the origin is not allowed for the module {module}");
                SendError(send, id, new BridgeException(ErrorCode.OriginNotAllowed, $"Origin not allowed: {originText}"));
                return;
            }
        }
        if (isReserved || !_handlers.TryGetValue(method, out MethodHandler? handler))
        {
            SendError(send, id, new BridgeException(ErrorCode.MethodNotFound, $"Method not found: {method}"));
            return;
        }
        Dispatch(send, id, handler, paramsValue);
    }

    /// <summary>The method of the page's handshake request (spec section 13.3).</summary>
    private const string HelloMethod = "slimbridge.hello";

    /// <summary>
    /// The origin of the current document, which sent a message with
    /// <paramref name="sourceUrl"/>, or <c>null</c> when it is opaque or not
    /// known (issue #196): while the document's classification is unknown,
    /// and once it was reported as sandboxed.
    /// </summary>
    private WebOrigin? DocumentOrigin(string? sourceUrl) =>
        _page.ClassificationPending || _page.Sandboxed ? null : WebOrigin.FromDocumentUrl(sourceUrl);

    /// <summary>Answers <c>slimbridge.hello</c> (spec sections 13.3 and 13.4).</summary>
    private void Hello(Action<string> send, string id, HashSet<int>? offered, string? sourceUrl)
    {
        if (offered == null)
        {
            SendError(send, id, new BridgeException(
                ErrorCode.InvalidParams, "Invalid params: versions must be a non-empty array of unique positive integers"));
            return;
        }
        int? fixedVersion = _page.Version;
        if (fixedVersion != null)
        {
            if (offered.Contains(fixedVersion.Value))
            {
                Accept(send, id, fixedVersion.Value, _page);
            }
            else
            {
                SendError(send, id, VersionMismatch(new[] { fixedVersion.Value }));
            }
            return;
        }
        int? version = null;
        foreach (int supported in ProtocolRules.SupportedVersions)
            if (offered.Contains(supported) && (version == null || supported > version))
                version = supported;
        if (version == null)
        {
            SendError(send, id, VersionMismatch(ProtocolRules.SupportedVersions.ToArray()));
            return;
        }
        _page.Version = version;
        // The page's origin, for the delivery gate (spec section 12.1): the
        // document that completed the handshake is the one application-level
        // messages go to. Nothing application-level is delivered before this
        // point (it waits in the queue), so the gate always has it — except
        // while the document's CSP classification is unknown (issue #196):
        // the hello's source cannot authorize delivery, the origin is
        // withheld, and the classification notification records it then.
        _page.Origin = DocumentOrigin(sourceUrl);
        Accept(send, id, version.Value, _page);
    }

    /// <summary>Answers a hello with a hello result, and checks the connection (spec section 13.4).</summary>
    private void Accept(Action<string> send, string id, int version, PageState page)
    {
        // The check starts before the result is sent: a message that a
        // diagnostic callback makes meanwhile joins the queue.
        page.Connection = Connection.Checking;
        page.PingId = null;
        Send(send, ProtocolRules.SuccessResponse(id, $"{{\"version\":{version}}}"));
        if (!page.Backlog.Discarded && RetryIsDue(page)) SendPing(page, send);
    }

    // The connection check (spec section 13.4)

    private const string PingIdPrefix = "native-ping-";

    /// <summary>
    /// How often a page that answers a ping with -32004 is asked to start its
    /// handshake again (spec section 13.4).
    /// </summary>
    private const int MaxCheckRetries = 3;

    /// <summary>The reason of the -32004 error of a call to a page that did not turn out to be connected.</summary>
    private const string PageNotConnected = "the page is not connected";

    /// <summary>Sends a ping to <paramref name="page"/>. From now on, only the answer to this one counts.</summary>
    private void SendPing(PageState page, Action<string> send)
    {
        string id = PingIdPrefix + ++_lastPingNumber;
        // Recorded before the ping is sent: the delivery can fail at once.
        page.Connection = Connection.Checking;
        page.PingId = id;
        page.Backlog.DroppedMessage = false;
        bool delivered = TrySend(send, $"{{\"id\":\"{id}\",\"method\":\"slimbridge.ping\"}}");
        if (!delivered && !page.Backlog.Discarded && page.PingId == id) FailCheck(page);
    }

    /// <summary>
    /// Handles the answer to the latest ping of <paramref name="page"/>: the
    /// <paramref name="code"/> of its error, or <c>null</c> for a result.
    /// </summary>
    private void PingAnswered(PageState page, int? code, Action<string> send)
    {
        page.PingId = null;
        // Only -32004 says that the page is not connected. A connected page
        // answers with another error, or a later version with a result.
        if (code != ErrorCode.NotConnected)
        {
            Confirm(page, send);
            return;
        }
        if (page.CheckRetries >= MaxCheckRetries)
        {
            FailCheck(page);
            return;
        }
        // The page is asked to start its handshake again, and checked again.
        // The messages received before now are applied first: a hello among
        // them starts a newer check.
        AfterWaitingMessages(page, send);
    }

    /// <summary><paramref name="page"/> showed that it is connected: sends its queue first, in order.</summary>
    private void Confirm(PageState page, Action<string> send)
    {
        if (page.Connection is not (Connection.Checking or Connection.Failed)) return;
        page.Connection = Connection.Confirmed;
        page.PingId = null;
        page.CheckRetries = 0;
        // While delivery waits for the document's classification (issue #196),
        // the queue keeps its place, and the classification flushes it.
        DrainReleasedQueue(send);
    }

    /// <summary><paramref name="page"/> is not connected, or cannot be reached: nothing waits for it any more.</summary>
    private void FailCheck(PageState page)
    {
        page.Connection = Connection.Failed;
        page.PingId = null;
        List<QueuedMessage> queue = page.Queue;
        page.Queue = new List<QueuedMessage>();
        SettleUnconnected(page, queue);
    }

    /// <summary>Settles messages that left the queue of <paramref name="page"/> because it did not turn out to be connected.</summary>
    private void SettleUnconnected(PageState page, List<QueuedMessage> messages)
    {
        foreach (QueuedMessage message in messages) page.QueuedBytes -= message.Bytes;
        foreach (QueuedMessage message in messages)
        {
            if (message is QueuedEvent queuedEvent) ReportUnconnectedDrop(queuedEvent.Name);
            else if (message is QueuedCall call && !SettleCancelledOrExpiredCall(call))
                Settle(call.Pending, NotConnected(PageNotConnected));
        }
    }

    /// <summary>
    /// Sends a new ping when a message of <paramref name="page"/> was dropped
    /// unread while the answer to the latest one was awaited, and none waits
    /// any more: the dropped one could have been that answer.
    /// </summary>
    private void CheckAgainAfterDrop(PageState page, Action<string> send)
    {
        Backlog backlog = page.Backlog;
        if (!backlog.DroppedMessage || backlog.Count > 0 || backlog.Discarded) return;
        backlog.DroppedMessage = false;
        // Without a ping that is awaited, the retry step sends one anyway.
        if (page.Connection == Connection.Checking && page.PingId != null) SendPing(page, send);
    }

    /// <summary>
    /// Reports the CSP sandbox classification of the current top-level
    /// document to the core (issue #196), as the transport observes it:
    /// <c>null</c> is unknown — the document committed before its response was
    /// seen, and its origin is withheld until the response is classified. A
    /// known classification ends the withholding: a sandboxed document is
    /// opaque (no origin to deliver by), and a plain one takes its URL's
    /// origin. A page whose hello ran while the classification was unknown, and
    /// whose delivery the withholding holds (an allowlist that does not allow an
    /// opaque origin, <see cref="DeliveryWaitsForClassification"/>), has its
    /// held messages flushed then, in order (spec section 13.6) — those queued
    /// before the hello and those made after it alike: they wait for the
    /// classification instead of being judged by an origin the document does not
    /// have yet. Under an allowlist that allows an opaque origin delivery does
    /// not wait: the document was delivered to as an opaque origin's from its
    /// hello on, and a classification arriving late — or never — changes nothing
    /// about what the page received.
    /// </summary>
    /// <param name="sandboxed">Whether the document is sandboxed into an
    /// opaque origin, or <c>null</c> while its classification is unknown.</param>
    /// <param name="documentUrl">The document's URL, which records its origin
    /// once it is classified as not sandboxed and its handshake is already
    /// complete. It is not used while the classification is unknown, for a
    /// sandboxed document, or when the handshake is not complete — the hello
    /// carries the URL then.</param>
    /// <param name="send">Sends the queued messages the flush delivers.</param>
    public void DocumentClassification(bool? sandboxed, string? documentUrl, Action<string> send)
    {
        if (_detached) return;
        if (sandboxed == null)
        {
            _page.ClassificationPending = true;
            return;
        }
        bool wasPending = _page.ClassificationPending;
        _page.ClassificationPending = false;
        _page.Sandboxed = sandboxed.Value;
        if (sandboxed.Value)
        {
            // Sandboxed into an opaque origin: there is no origin to deliver
            // by, whatever the hello's source was.
            _page.Origin = null;
        }
        else if (_page.Version != null && _page.Origin == null)
        {
            // The delayed response classified a document whose hello ran while
            // the classification was unknown: its origin is its URL's.
            _page.Origin = WebOrigin.FromDocumentUrl(documentUrl);
        }
        // The withheld flush of a confirmed page: the queue kept its place and
        // is sent now, in order, each message checked against the delivery
        // allowlist like any flush (spec section 12.1).
        if (wasPending) DrainReleasedQueue(send);
    }

    /// <summary>The versions in a hello, or <c>null</c> unless they are a non-empty array of unique integers from 1 to 2147483647.</summary>
    private static HashSet<int>? Versions(JsonValue? value)
    {
        if (value is not JsonArray array || array.Count == 0) return null;
        var versions = new HashSet<int>();
        foreach (JsonValue element in array)
        {
            if (element is not JsonNumber number) return null;
            int? version = number.ToInt32OrNull();
            if (version == null || version < 1 || version > int.MaxValue || !versions.Add(version.Value)) return null;
        }
        return versions;
    }

    private static BridgeException VersionMismatch(int[] versions) =>
        new(ErrorCode.UnsupportedProtocolVersion, "Unsupported protocol version: no version in common", new { versions });

    private void ProcessEvent(JsonObject message, bool hasOtherKinds, Action<string> send)
    {
        string? name = message.Get("event") is JsonString nameValue ? nameValue.Value : null;
        if (hasOtherKinds || message.Contains("id") || name == null || !ProtocolRules.IsValidName(name))
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped an invalid event");
            return;
        }
        // `slimbridge.ready` is never sent to the native side: dropped as an
        // event with no listener (spec section 13.3).
        if (name == "slimbridge.ready") return;
        if (_page.Version == null)
        {
            Report(DiagnosticKind.ReceivedBeforeHandshake, $"Dropped the event {name}: the handshake is not complete");
            return;
        }
        // As with a request: it confirms the page (spec section 13.4).
        if (!name.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal)) Confirm(_page, send);
        // There are no native event listeners, and `slimbridge.*`
        // events never reach the application: dropped silently (spec section 6).
    }

    private void ProcessResponse(JsonObject message, Action<string> send)
    {
        string? id = message.Get("id") is JsonString idValue ? idValue.Value : null;
        if (id == null || !ProtocolRules.IsValidId(id))
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a response without a valid id");
            return;
        }
        if (message.Contains("result") == message.Contains("error"))
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a response with both result and error");
            return;
        }
        // The error object of a response must carry an integer code and a string
        // message (spec section 9.1); one that does not matches no kind.
        JsonValue? error = message.Get("error");
        if (error != null
            && (error is not JsonObject errorObject
                || errorObject.Get("code") is not JsonNumber code || code.ToInt32OrNull() == null
                || errorObject.Get("message") is not JsonString))
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a response with an invalid error object");
            return;
        }
        // The answer to a ping. Only the latest one counts: an older answer, or
        // one from before the page was confirmed, is dropped silently.
        if (id.StartsWith(PingIdPrefix, StringComparison.Ordinal))
        {
            if (id == _page.PingId)
                PingAnswered(_page, ((error as JsonObject)?.Get("code") as JsonNumber)?.ToInt32OrNull(), send);
            return;
        }
        // A response to one of the requests this side sent settles the call
        // (spec section 5). A response to a request that is still queued cannot
        // match, because the page has not received it yet.
        if (_page.Outstanding.TryGetValue(id, out PendingCall? pending))
        {
            _page.Outstanding.Remove(id);
            // Recheck cancellation and the deadline before accepting the
            // response (spec section 9.3): the caller may have cancelled the
            // call, or its deadline may have elapsed, while the settlement the
            // cancellation or the timeout scheduled is still waiting for the
            // web view's thread. Such a call is no longer accepted: it is
            // settled here with the error it must end with.
            if (pending.CallerToken.IsCancellationRequested)
            {
                Settle(pending, CancelledError());
                return;
            }
            if (pending.Deadline != 0 && Stopwatch.GetTimestamp() >= pending.Deadline)
            {
                Settle(pending, TimeoutError(pending.EffectiveTimeout));
                return;
            }
            if (message.Contains("result"))
            {
                Settle(pending, message.Get("result") ?? JsonNull.Instance);
            }
            else
            {
                // The error object's shape was validated above.
                JsonObject answer = (JsonObject)message.Get("error")!;
                int answerCode = ((JsonNumber)answer.Get("code")!).ToInt32OrNull()!.Value;
                string answerMessage = ((JsonString)answer.Get("message")!).Value;
                Settle(pending, new BridgeException(answerCode, answerMessage, answer.Get("data")));
            }
            return;
        }
        // No outstanding request: a late response to a call that timed out or
        // was cancelled, or a response the page made on its own (spec section 9.3).
        Report(DiagnosticKind.UnknownResponse, $"Dropped a response that matches no outstanding request: {id}");
    }

    /// <summary>Runs <paramref name="handler"/> and answers with its result or error once it finishes.</summary>
    private void Dispatch(Action<string> send, string id, MethodHandler handler, JsonValue? paramsValue)
    {
        // The params reach the handler as a System.Text.Json element; the
        // document stays alive until the handler finishes.
        string paramsText = (paramsValue ?? JsonObject.Empty).ToJsonText();
        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(paramsText, new JsonDocumentOptions { MaxDepth = JsonParser.MaxDepth });
        }
        catch (JsonException)
        {
            // Unreachable for a value this parser produced within the limits;
            // answered as any handler failure.
            Report(DiagnosticKind.HandlerError, "Could not read the params of a request; answered with -32603");
            SendError(send, id, new BridgeException(ErrorCode.InternalError, "Internal error"));
            return;
        }
        // The reply belongs to the document that sent the request: if the
        // document goes away while the handler runs, the reply is dropped, so
        // that it cannot settle a call of the successor that reused the
        // request's id (spec section 7).
        int generation = _generation;
        _ = RunAsync();

        async Task RunAsync()
        {
            object? result;
            try
            {
                result = await handler(document.RootElement).ConfigureAwait(false);
            }
            catch (Exception error)
            {
                _post(() =>
                {
                    // The document backs the params the handler saw, and any
                    // element it returned or put in the error data: it is
                    // released only once the answer went out.
                    using (document)
                    {
                        if (_detached || generation != _generation) return;
                        if (error is BridgeException bridgeError)
                        {
                            SendError(send, id, bridgeError);
                        }
                        else
                        {
                            Report(DiagnosticKind.HandlerError, "The handler of a request threw; answered with -32603", error);
                            SendError(send, id, new BridgeException(ErrorCode.InternalError, "Internal error"));
                        }
                    }
                });
                return;
            }
            _post(() =>
            {
                using (document)
                {
                    if (_detached || generation != _generation) return;
                    SendResult(send, id, result);
                }
            });
        }
    }

    // Responses

    private void SendResult(Action<string> send, string id, object? value)
    {
        string resultText;
        try
        {
            resultText = JsonSerializer.Serialize(value, SerializerOptions);
        }
        catch (JsonException error) when (IsDepthFailure(error))
        {
            // The result nests deeper than the protocol's depth limit: a
            // message no receiver may take, answered with -32003 (spec section
            // 10.1). The serializer's cycle detection is depth-based, so a
            // cyclic object graph fails the same way.
            TooLarge(send, id, "result", $"nests deeper than {JsonParser.MaxDepth} levels");
            return;
        }
        catch (Exception error)
        {
            // Any other serialization failure, including a JsonException a
            // converter throws of its own: the handler's result cannot be sent.
            Report(DiagnosticKind.HandlerError, "The result of a request could not be serialized; answered with -32603", error);
            SendError(send, id, new BridgeException(ErrorCode.InternalError, "Internal error"));
            return;
        }
        JsonValue result;
        try
        {
            result = JsonParser.Parse(resultText);
        }
        catch (JsonParseException error) when (error.Kind == JsonParseException.Reason.TooDeep)
        {
            TooLarge(send, id, "result", $"nests deeper than {JsonParser.MaxDepth} levels");
            return;
        }
        catch (JsonParseException error)
        {
            Report(DiagnosticKind.HandlerError, "The result of a request is not valid JSON; answered with -32603", error);
            SendError(send, id, new BridgeException(ErrorCode.InternalError, "Internal error"));
            return;
        }
        var response = new StringBuilder();
        response.Append("{\"id\":").Append(JsonWriter.Quoted(id)).Append(",\"result\":");
        // The response object adds one level and its closing brace.
        long budget = _maxMessageSize - ProtocolRules.Utf8Size(response.ToString()) - 1;
        JsonWriter.Outcome outcome = budget < 0 ? JsonWriter.Outcome.TooLarge : JsonWriter.Write(result, response, JsonParser.MaxDepth - 1, budget);
        switch (outcome)
        {
            case JsonWriter.Outcome.Written:
                Send(send, response.Append('}').ToString());
                break;
            case JsonWriter.Outcome.TooDeep:
                TooLarge(send, id, "result", $"nests deeper than {JsonParser.MaxDepth} levels");
                break;
            default:
                TooLarge(send, id, "result", $"exceeds {_maxMessageSize} bytes");
                break;
        }
    }

    private void SendError(Action<string> send, string id, BridgeException error)
    {
        var response = new StringBuilder();
        response.Append("{\"id\":").Append(JsonWriter.Quoted(id))
            .Append(",\"error\":{\"code\":").Append(error.Code).Append(",\"message\":");
        object? data = error.ErrorData;
        string? dataText = null;
        if (data != null)
        {
            try
            {
                dataText = JsonSerializer.Serialize(data, SerializerOptions);
            }
            catch (JsonException depthError) when (IsDepthFailure(depthError))
            {
                // The data nests deeper than the protocol's depth limit (its
                // cycle detection is depth-based, so a cyclic graph fails the
                // same way): the error response is replaced with -32003 and
                // no data (spec section 10.1).
                TooLarge(send, id, "error", $"nests deeper than {JsonParser.MaxDepth} levels");
                return;
            }
            catch (Exception serializationError)
            {
                // Any other serialization failure, including a JsonException a
                // converter throws of its own: the error still goes out,
                // without its data, rather than not at all.
                Report(DiagnosticKind.HandlerError,
                    "The data of an error could not be serialized; sent the error without it", serializationError);
                data = null;
            }
        }
        JsonValue? parsedData = null;
        if (dataText != null)
        {
            try
            {
                parsedData = JsonParser.Parse(dataText);
            }
            catch (JsonParseException parseError) when (parseError.Kind == JsonParseException.Reason.TooDeep)
            {
                TooLarge(send, id, "error", $"nests deeper than {JsonParser.MaxDepth} levels");
                return;
            }
            catch (JsonParseException parseError)
            {
                Report(DiagnosticKind.HandlerError, "The data of an error is not valid JSON; sent the error without it", parseError);
                dataText = null;
                parsedData = null;
            }
        }
        // The message is written within the budget too, keeping room for the
        // two closing braces, so a huge message costs no more than the limit.
        long messageBudget = _maxMessageSize - ProtocolRules.Utf8Size(response.ToString()) - 2;
        JsonWriter.Outcome outcome;
        if (JsonWriter.WriteString(error.Message, response, messageBudget) < 0)
        {
            outcome = JsonWriter.Outcome.TooLarge;
        }
        else if (parsedData == null)
        {
            outcome = JsonWriter.Outcome.Written;
        }
        else
        {
            response.Append(",\"data\":");
            // The error object and the response add two levels and two closing braces.
            long dataBudget = _maxMessageSize - ProtocolRules.Utf8Size(response.ToString()) - 2;
            outcome = dataBudget < 0
                ? JsonWriter.Outcome.TooLarge
                : JsonWriter.Write(parsedData, response, JsonParser.MaxDepth - 2, dataBudget);
        }
        switch (outcome)
        {
            case JsonWriter.Outcome.Written:
                Send(send, response.Append("}}").ToString());
                break;
            case JsonWriter.Outcome.TooDeep:
                TooLarge(send, id, "error", $"nests deeper than {JsonParser.MaxDepth} levels");
                break;
            default:
                TooLarge(send, id, "error", $"exceeds {_maxMessageSize} bytes");
                break;
        }
    }

    /// <summary>Answers with -32003 in place of a response over the size or depth limit (spec section 10.1).</summary>
    private void TooLarge(Action<string> send, string id, string what, string why)
    {
        Report(DiagnosticKind.ResponseTooLarge, $"The {what} for {id} {why}; answered with -32003");
        Send(send, ProtocolRules.ErrorResponse(id, new BridgeException(ErrorCode.MessageTooLarge, $"Message too large: the {what} {why}"), string.Empty));
    }

    private void Send(Action<string> send, string text) => TrySend(send, text);

    /// <summary>
    /// Hands one outgoing message to the transport, and returns whether it was
    /// delivered: a delivery failure is reported as
    /// <see cref="DiagnosticKind.DeliveryError"/>. A call whose request is not
    /// delivered can never be answered, so its caller settles it with Not
    /// connected (-32004; spec section 13.6).
    /// </summary>
    private bool TrySend(Action<string> send, string text)
    {
        // A diagnostic callback may have detached the bridge while this
        // message was being processed: nothing goes out after a detach.
        if (_detached) return false;
        try
        {
            send(text);
            return true;
        }
        catch (Exception error)
        {
            Report(DiagnosticKind.DeliveryError, "A message to the page could not be delivered", error);
            return false;
        }
    }

    private void Report(DiagnosticKind kind, string message, Exception? cause = null)
    {
        try
        {
            _onDiagnostic?.Invoke(new Diagnostic(kind, message, cause));
        }
        catch (Exception)
        {
            // A bad message must never stop the receiver (spec section 11):
            // a callback that throws neither skips the response that follows
            // the report nor escapes into the WebView's message callback.
        }
    }

    /// <summary>
    /// Whether <paramref name="error"/> is the serializer's depth or cycle
    /// failure. System.Text.Json reports both with this one message — its
    /// cycle detection is the depth limit, so the two cannot be told apart —
    /// and it has worded it the same since .NET Core 3.0. The message is the
    /// only signal the exception carries: a converter's own <see
    /// cref="JsonException"/> says whatever the converter says, and is not a
    /// depth failure.
    /// </summary>
    private static bool IsDepthFailure(JsonException error) =>
        error.Message.StartsWith("A possible object cycle was detected", StringComparison.Ordinal);

    /// <summary>
    /// The options System.Text.Json serializes handler results and error data
    /// with: the web defaults, so property names are camelCase and the text
    /// is escaped as JavaScript expects, not with HTML escapes.
    ///
    /// <see cref="JsonSerializerOptions.MaxDepth"/> is the protocol's depth
    /// limit (spec section 10): a result that nests deeper than it, or a
    /// cyclic object graph, fails serialization with a <see
    /// cref="JsonException"/> and is answered with -32003, like a result the
    /// bounded writer would reject for the same limit. Any other serialization
    /// failure is answered with -32603.
    /// </summary>
    private static readonly JsonSerializerOptions SerializerOptions =
        new(JsonSerializerDefaults.Web) { MaxDepth = JsonParser.MaxDepth };
}
