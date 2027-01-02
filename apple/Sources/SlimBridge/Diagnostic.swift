//
// The diagnostics hook (spec §1): protocol problems reported locally.
//

/// A protocol problem reported to ``Bridge/Options/onDiagnostic``. Nothing
/// reported here is sent to the web content.
public struct Diagnostic: Sendable {
    /// What happened.
    public enum Kind: String, Sendable {
        /// A message is not valid JSON (-32700).
        case parseError
        /// A message's arrays and objects nest deeper than the implementation's
        /// depth limit (spec §10). Dropped without parsing, like an oversized
        /// message; no answer is sent.
        case tooDeep
        /// An object in a message has two members with the same name.
        case duplicateMember
        /// A message's top-level value is not an object.
        case notAnObject
        /// A message is not valid: not a string, an invalid response or event,
        /// or no kind.
        case invalidMessage
        /// A request has no valid `id`, so it cannot be answered.
        case missingId
        /// A received message is larger than the size limit.
        case messageTooLarge
        /// A received message was dropped because too many messages already
        /// wait to be parsed and handled (spec §10.2). No answer is sent.
        case parseQueueFull
        /// An application event arrived before the page's handshake completed.
        case receivedBeforeHandshake
        /// A response matches no outstanding request.
        case unknownResponse
        /// A message came from a frame other than the main frame.
        case notMainFrame
        /// A message came from a web view other than the one the bridge
        /// serves: a second web view was created from the same configuration
        /// (such as a popup), and its messages are dropped, without touching
        /// the served web view's handshake state, instead of taking it over.
        /// A message that carries no web view — its sending web view was
        /// released before the message was handled — is dropped the same way,
        /// because it cannot be attributed to the served web view.
        case unexpectedWebView
        /// A request came from an origin that the method's module does not
        /// allow. The page receives -32000.
        case originNotAllowed
        /// A handler threw an error other than ``BridgeError``, threw a
        /// ``BridgeError`` whose `data` has a number that is not valid JSON
        /// number text, or its result could not be encoded. The page receives
        /// -32603 without details.
        case handlerError
        /// A response was over the size limit or nested deeper than the depth
        /// limit, and was replaced with -32003.
        case responseTooLarge
        /// An event was over the size limit or nested deeper than the depth
        /// limit, and was not sent.
        /// ``Bridge/emit`` also returns -32003 for it.
        case eventTooLarge
        /// An event was dropped because the page went away (spec §13.6) or did
        /// not turn out to be connected (spec §13.4), or because the queue was
        /// full. Events never carry a reply, so the drop is only visible here.
        case eventDropped
        /// An application-level message was not delivered to the page because
        /// the page's origin is not on the delivery allowlist
        /// (``Bridge/setDeliveryAllowedOrigins(_:)``, spec §12.1). A refused
        /// call is settled with -32004; a refused event is dropped.
        case deliveryOriginNotAllowed
        /// A message to the page could not be delivered.
        case deliveryError
    }

    /// The protocol problem that was reported.
    public let kind: Kind
    /// A description for logs.
    public let message: String
    /// The underlying error, if any.
    public let error: (any Error)?

    /// Creates a diagnostic.
    ///
    /// - Parameters:
    ///   - kind: The protocol problem that was reported.
    ///   - message: A description for logs.
    ///   - error: The underlying error, if any.
    public init(kind: Kind, message: String, error: (any Error)? = nil) {
        self.kind = kind
        self.message = message
        self.error = error
    }
}
