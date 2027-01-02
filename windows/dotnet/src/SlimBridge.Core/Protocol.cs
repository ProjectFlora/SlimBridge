//
// Protocol constants, the error object, and name and ID rules
// (spec/protocol.md).
//

namespace ProjectFlora.SlimBridge;

/// <summary>
/// The error codes reserved by the protocol (spec section 9.2). Applications
/// may use any code outside -32768..-32000; positive codes are recommended.
/// </summary>
public static class ErrorCode
{
    /// <summary>The message is not valid JSON. Reported to the diagnostics hook only.</summary>
    public const int ParseError = -32700;

    /// <summary>The message is JSON but not a valid request.</summary>
    public const int InvalidMessage = -32600;

    /// <summary>No method with this name is registered.</summary>
    public const int MethodNotFound = -32601;

    /// <summary><c>params</c> is not an object, or the method rejected the parameters.</summary>
    public const int InvalidParams = -32602;

    /// <summary>The handler failed.</summary>
    public const int InternalError = -32603;

    /// <summary>The origin of the web content may not use this method's module.</summary>
    public const int OriginNotAllowed = -32000;

    /// <summary>No response arrived within the caller's timeout (local only).</summary>
    public const int Timeout = -32001;

    /// <summary>The caller cancelled the request (local only).</summary>
    public const int Cancelled = -32002;

    /// <summary>A message exceeded the size limit or the depth limit.</summary>
    public const int MessageTooLarge = -32003;

    /// <summary>The handshake has not completed.</summary>
    public const int NotConnected = -32004;

    /// <summary>The two sides have no protocol version in common.</summary>
    public const int UnsupportedProtocolVersion = -32005;
}

/// <summary>
/// An error object (spec section 9.1), sent to the web content as the
/// <c>error</c> of a response. Throw it from a handler to answer with this
/// error. <see cref="M:System.Exception.Message"/> and <see cref="ErrorData"/>
/// reach the web content, so they must not contain secrets.
/// </summary>
public sealed class BridgeException : Exception
{
    /// <summary>
    /// What went wrong. Use a code outside -32768..-32000 (positive codes are
    /// recommended) unless the error is one the protocol defines
    /// (<see cref="ErrorCode"/>).
    /// </summary>
    public int Code { get; }

    /// <summary>
    /// Extra information, serialized to the error's <c>data</c> member with
    /// System.Text.Json, or <c>null</c> for no <c>data</c> member. When the
    /// exception is the page's answer to a call (the <c>CallAsync</c> task
    /// faults with it), this is the error's <c>data</c> as a
    /// <see cref="JsonValue"/>, or <c>null</c> when the error had none.
    /// </summary>
    /// <remarks>Named apart from <see cref="System.Exception.Data"/>, which
    /// is the exception's own diagnostic dictionary.</remarks>
    public object? ErrorData { get; }

    /// <summary>An error without a <c>data</c> member.</summary>
    public BridgeException(int code, string message) : base(message) => Code = code;

    /// <summary>An error with the extra <c>data</c> of <paramref name="errorData"/>.</summary>
    public BridgeException(int code, string message, object? errorData) : base(message)
    {
        Code = code;
        ErrorData = errorData;
    }
}

/// <summary>Why <c>Bridge.Register</c> refused a method.</summary>
public sealed class BridgeRegistrationException : ArgumentException
{
    /// <summary>The reasons.</summary>
    public enum Reason
    {
        /// <summary>
        /// The name does not follow spec section 8: two or more lowerCamelCase
        /// segments separated by <c>.</c>, at most 128 characters.
        /// </summary>
        InvalidName,

        /// <summary>The name is in the <c>slimbridge</c> module, which the protocol reserves.</summary>
        ReservedName,

        /// <summary>A handler is already registered for this name.</summary>
        AlreadyRegistered,

        /// <summary>
        /// The module name of an origin allowlist is not one lowerCamelCase
        /// segment (spec section 8).
        /// </summary>
        InvalidModule,

        /// <summary>
        /// An entry of an origin allowlist is not an origin of the form
        /// <c>scheme://host</c> or <c>scheme://host:port</c>.
        /// <see cref="Name"/> is that entry.
        /// </summary>
        InvalidOrigin,
    }

    /// <summary>Why it was refused.</summary>
    public Reason Kind { get; }

    /// <summary>The method name, the module name, or the allowlist entry that was refused.</summary>
    public string Name { get; }

    internal BridgeRegistrationException(Reason kind, string name, string message) : base(message, name) =>
        (Kind, Name) = (kind, name);
}

/// <summary>Protocol-level rules shared by the core and its API.</summary>
internal static class ProtocolRules
{
    /// <summary>The protocol versions this package supports (spec section 13.2).</summary>
    public static readonly IReadOnlyList<int> SupportedVersions = new[] { 1 };

    /// <summary>The minimum size limit every implementation accepts (spec section 10).</summary>
    public const int MinimumMaxMessageSize = 1_048_576;

    /// <summary>
    /// The default pre-handshake queue size bound (spec section 13.6): 16 MiB.
    /// The effective bound is the larger of this and the message size limit, so
    /// a message within the size limit always fits in an empty queue.
    /// </summary>
    public const long QueueSizeLimit = 16L * 1024 * 1024;

    /// <summary>
    /// How many received messages of a page may wait to be handled (spec
    /// section 10.2). Their total size has a bound too, but small messages
    /// take more memory than their size says.
    /// </summary>
    public const int BacklogCountLimit = 65_536;

    /// <summary>
    /// The default timeout of a call the native side makes: how long it waits
    /// for the page's response (spec section 9.3).
    /// </summary>
    public static readonly TimeSpan DefaultCallTimeout = TimeSpan.FromSeconds(30);

    /// <summary>
    /// The longest timeout a call may set: the timeout runs on
    /// <c>CancellationTokenSource.CancelAfter</c>, whose delay on .NET 10 is
    /// limited to 4,294,967,294 milliseconds (about 49.7 days), the timer's
    /// internal maximum supported timeout. A longer timeout is rejected with
    /// <see cref="ArgumentOutOfRangeException"/> before the call is queued or
    /// sent.
    /// </summary>
    public static readonly TimeSpan MaxCallTimeout = TimeSpan.FromMilliseconds(4_294_967_294);

    /// <summary>The reserved module prefix (spec section 8).</summary>
    public const string ReservedPrefix = "slimbridge.";

    /// <summary>The reserved module (spec section 8).</summary>
    public const string ReservedModule = "slimbridge";

    /// <summary>The prefix of the request IDs the native side generates (spec section 7).</summary>
    public const string RequestIdPrefix = "native-";

    /// <summary>The longest method or event name (spec section 8).</summary>
    private const int MaxNameLength = 128;

    /// <summary>The longest ID (spec section 7).</summary>
    private const int MaxIdLength = 64;

    /// <summary>
    /// Whether <paramref name="name"/> is a valid method or event name
    /// (spec section 8): <c>^[a-z][a-zA-Z0-9]*([.][a-z][a-zA-Z0-9]*)+$</c>,
    /// at most 128 characters.
    /// </summary>
    public static bool IsValidName(string name)
    {
        if (name.Length > MaxNameLength) return false;
        int index = 0;
        int segments = 0;
        while (true)
        {
            if (index >= name.Length || name[index] is < 'a' or > 'z') return false;
            index++;
            while (index < name.Length && name[index] is >= 'a' and <= 'z' or >= 'A' and <= 'Z' or >= '0' and <= '9') index++;
            segments++;
            if (index == name.Length) break;
            if (name[index] != '.') return false;
            index++;
        }
        return segments >= 2;
    }

    /// <summary>
    /// Whether <paramref name="module"/> is a valid module name: one segment of
    /// a method name (spec section 8), <c>^[a-z][a-zA-Z0-9]*$</c>.
    /// </summary>
    public static bool IsValidModuleName(string module)
    {
        if (module.Length == 0 || module.Length > MaxNameLength || module[0] is < 'a' or > 'z') return false;
        foreach (char c in module)
            if (c is not (>= 'a' and <= 'z' or >= 'A' and <= 'Z' or >= '0' and <= '9')) return false;
        return true;
    }

    /// <summary>The module of a valid method name: its first segment (<c>math</c> for <c>math.add</c>).</summary>
    public static string ModuleOf(string name) => name.Substring(0, name.IndexOf('.'));

    /// <summary>Whether <paramref name="id"/> is a valid ID (spec section 7): 1 to 64 characters from U+0021 to U+007E.</summary>
    public static bool IsValidId(string id)
    {
        if (id.Length is < 1 or > MaxIdLength) return false;
        foreach (char c in id)
            if (c is < '!' or > '~') return false;
        return true;
    }

    /// <summary>The JSON text of a success response.</summary>
    public static string SuccessResponse(string id, string resultText) =>
        $"{{\"id\":{JsonWriter.Quoted(id)},\"result\":{resultText}}}";

    /// <summary>The JSON text of an error response.</summary>
    public static string ErrorResponse(string id, BridgeException error, string dataText) =>
        $"{{\"id\":{JsonWriter.Quoted(id)},\"error\":{{\"code\":{error.Code},\"message\":{JsonWriter.Quoted(error.Message)}{dataText}}}}}";

    /// <summary>The JSON text of an event without data (spec section 6).</summary>
    public static string Event(string name) => $"{{\"event\":{JsonWriter.Quoted(name)}}}";

    /// <summary>
    /// The size of <paramref name="text"/> in UTF-8 bytes (spec section 10).
    /// A lone surrogate counts as U+FFFD (3 bytes), as TextEncoder encodes it.
    /// </summary>
    public static long Utf8Size(string text)
    {
        long size = 0;
        int index = 0;
        while (index < text.Length)
        {
            char c = text[index];
            if (c < 0x80)
            {
                size += 1;
            }
            else if (c < 0x800)
            {
                size += 2;
            }
            else if (char.IsHighSurrogate(c) && index + 1 < text.Length && char.IsLowSurrogate(text[index + 1]))
            {
                index++;
                size += 4;
            }
            else
            {
                // A lone surrogate: U+FFFD, 3 bytes, as TextEncoder writes it.
                size += 3;
            }
            index++;
        }
        return size;
    }
}
