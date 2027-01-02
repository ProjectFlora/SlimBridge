//
// The diagnostics hook (spec section 1): protocol problems reported locally.
//

namespace ProjectFlora.SlimBridge;

/// <summary>What a <see cref="Diagnostic"/> reports.</summary>
public enum DiagnosticKind
{
    /// <summary>A message is not valid JSON (-32700).</summary>
    ParseError,

    /// <summary>
    /// A message's arrays and objects nest deeper than 512 levels (spec
    /// section 10). Dropped like an oversized message; no answer is sent.
    /// </summary>
    TooDeep,

    /// <summary>An object in a message has two members with the same name.</summary>
    DuplicateMember,

    /// <summary>A message's top-level value is not an object.</summary>
    NotAnObject,

    /// <summary>A message is not valid: an invalid response or event, or no kind.</summary>
    InvalidMessage,

    /// <summary>A request has no valid <c>id</c>, so it cannot be answered.</summary>
    MissingId,

    /// <summary>A received message is larger than the size limit.</summary>
    MessageTooLarge,

    /// <summary>An application event arrived before the page's handshake completed.</summary>
    ReceivedBeforeHandshake,

    /// <summary>A response matches no outstanding request.</summary>
    UnknownResponse,

    /// <summary>A handler threw an error other than <see cref="BridgeException"/>. The page receives -32603 without details.</summary>
    HandlerError,

    /// <summary>
    /// A response was larger than the size limit, or nested deeper than
    /// the depth limit, and was replaced with -32003.
    /// </summary>
    ResponseTooLarge,

    /// <summary>A message to the page could not be delivered.</summary>
    DeliveryError,

    /// <summary>
    /// A request came from an origin that the allowlist of its method's
    /// module does not allow, and was answered with -32000 (Origin not
    /// allowed).
    /// </summary>
    OriginNotAllowed,

    // New members go at the end: a consumer compiled against an earlier
    // assembly has the numeric values of the members it knows embedded in
    // its code, so inserting a member ahead of DeliveryError or
    // OriginNotAllowed would shift their values and misclassify a kind.

    /// <summary>
    /// An event the application emitted was larger than the size limit, or
    /// nested deeper than the depth limit, and was not sent; the emitter gets
    /// -32003 (spec section 10.1).
    /// </summary>
    EventTooLarge,

    /// <summary>
    /// An event was dropped: its page went away, or the bridge was detached,
    /// before the event could be sent, or the queue was full (spec section
    /// 13.6), or the page did not turn out to be connected (spec section 13.4).
    /// </summary>
    EventDropped,

    /// <summary>
    /// An event the application emitted, or a call it made, was not delivered
    /// because the page's origin is not on the delivery allowlist (spec
    /// section 12.1). A refused event is dropped; a refused call faults with
    /// -32004 (Not connected) and its request is never sent. A message the
    /// diagnostics hook makes while it handles this report is refused the same
    /// way but not reported again, so the hook cannot reenter itself.
    /// </summary>
    DeliveryOriginNotAllowed,

    /// <summary>
    /// A received message was dropped, because too many messages of the page
    /// already wait to be handled (spec section 10.2): more than 16 MiB, or
    /// the message size limit if that is larger, or more than 65,536 messages.
    /// No answer is sent, so a dropped call ends with its timeout in the page.
    /// </summary>
    ParseQueueFull,
}

/// <summary>
/// A protocol problem reported to the diagnostics hook. Nothing reported here
/// is sent to the web content.
/// </summary>
public sealed class Diagnostic
{
    /// <summary>What happened.</summary>
    public DiagnosticKind Kind { get; }

    /// <summary>A description for logs.</summary>
    public string Message { get; }

    /// <summary>The underlying error, if any.</summary>
    public Exception? Cause { get; }

    /// <summary>A protocol problem, reported to the diagnostics hook.</summary>
    public Diagnostic(DiagnosticKind kind, string message, Exception? cause = null)
    {
        Kind = kind;
        Message = message;
        Cause = cause;
    }

    /// <summary>The kind and the message, for logs.</summary>
    public override string ToString() => $"Diagnostic({Kind}: {Message})";
}
