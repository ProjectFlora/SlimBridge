//
// The diagnostics hook (spec section 1): protocol problems reported locally.
//

package net.projectflora.slimbridge

/**
 * A protocol problem reported to [Bridge.Options.onDiagnostic]. Nothing
 * reported here is sent to the web content.
 *
 * @property kind what happened.
 * @property message a description for logs.
 * @property cause the underlying error, if any.
 */
public class Diagnostic(
    public val kind: Kind,
    public val message: String,
    public val cause: Throwable? = null,
) {
    /** What happened. */
    public enum class Kind {
        /** A message is not valid JSON (-32700). */
        PARSE_ERROR,

        /**
         * A message's arrays and objects nest deeper than 512 levels (spec
         * section 10). Dropped like an oversized message; no answer is sent.
         */
        TOO_DEEP,

        /** An object in a message has two members with the same name. */
        DUPLICATE_MEMBER,

        /** A message's top-level value is not an object. */
        NOT_AN_OBJECT,

        /** A message is not valid: not a string, an invalid response or event, or no kind. */
        INVALID_MESSAGE,

        /** A request has no valid `id`, so it cannot be answered. */
        MISSING_ID,

        /** A received message is larger than the size limit. */
        MESSAGE_TOO_LARGE,

        /** An application event arrived before the page's handshake completed. */
        RECEIVED_BEFORE_HANDSHAKE,

        /** A response matches no outstanding request. */
        UNKNOWN_RESPONSE,

        /** A message came from a frame other than the main frame. */
        NOT_MAIN_FRAME,

        /**
         * A request came from an origin that the method's module does not allow
         * (spec section 9.2). Answered with -32000.
         */
        ORIGIN_NOT_ALLOWED,

        /** A handler threw an error other than [BridgeError]. The page receives -32603 without details. */
        HANDLER_ERROR,

        /**
         * A response was larger than the size limit, or nested deeper than
         * the depth limit, and was replaced with -32003.
         */
        RESPONSE_TOO_LARGE,

        /**
         * An event was larger than the size limit, or nested deeper than the
         * depth limit, and was not sent. [Bridge.emit] also throws -32003 for
         * it.
         */
        EVENT_TOO_LARGE,

        /**
         * An event was dropped because the page went away (spec section 13.6)
         * or did not turn out to be connected (spec section 13.4), or because
         * the queue was full. Events never carry a reply, so the drop is only
         * visible here.
         */
        EVENT_DROPPED,

        /** A message to the page could not be delivered. */
        DELIVERY_ERROR,

        /**
         * An event or a call from the app was not delivered, because the
         * page's origin is not on the delivery allowlist
         * ([Bridge.setDeliveryAllowedOrigins], spec section 12.1). The event
         * is dropped; the call fails with -32004 and its request is never
         * sent. A message that [Bridge.Options.onDiagnostic] itself sends
         * while it handles this report is refused the same way, but not
         * reported again.
         */
        DELIVERY_ORIGIN_NOT_ALLOWED,

        /**
         * A received message was dropped, because too many messages already
         * wait to be handled (spec section 10.2): more than 16 MiB, or the
         * message size limit if that is larger, or more than 65,536 messages.
         * No answer is sent, so a dropped call ends with its timeout in the
         * page.
         */
        PARSE_QUEUE_FULL,
    }

    /** The kind and the message, for logs. */
    override fun toString(): String = "Diagnostic($kind: $message)"
}
