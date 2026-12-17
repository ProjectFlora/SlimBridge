//
// The protocol logic of the native side, without WebView2 types, so that it
// runs in unit tests on any OS. The adapter connects it to a CoreWebView2.
//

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

    /// <summary>The handshake state of one page (spec section 13.4).</summary>
    private sealed class PageState
    {
        /// <summary>The version fixed by the first hello result, or <c>null</c> while the handshake is not complete.</summary>
        public int? Version;
    }

    private readonly int _maxMessageSize;
    private readonly Action<Diagnostic>? _onDiagnostic;
    private readonly Action<Action> _post;

    private readonly Dictionary<string, MethodHandler> _handlers = new(StringComparer.Ordinal);

    /// <summary>
    /// The origin allowlist of each module (issue #15). A module without one
    /// is not callable from any origin.
    /// </summary>
    private readonly Dictionary<string, OriginRule> _allowedOrigins = new(StringComparer.Ordinal);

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

    public BridgeCore(int maxMessageSize, Action<Diagnostic>? onDiagnostic, Action<Action> post)
    {
        if (maxMessageSize < ProtocolRules.MinimumMaxMessageSize)
            throw new ArgumentException(
                $"maxMessageSize must be at least {ProtocolRules.MinimumMaxMessageSize} bytes (spec section 10)",
                nameof(maxMessageSize));
        _maxMessageSize = maxMessageSize;
        _onDiagnostic = onDiagnostic;
        _post = post;
    }

    /// <summary>The size limit of this bridge, in UTF-8 bytes.</summary>
    public int MaxMessageSize => _maxMessageSize;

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
    /// Stops answering: later messages are ignored, and handlers still running
    /// get no reply. An intentional detach is not a protocol problem.
    /// </summary>
    public void Detach()
    {
        _detached = true;
        _page = new PageState();
    }

    /// <summary>
    /// Tells the core that a new main-frame page began: the previous page is
    /// gone as far as the protocol is concerned, so its handshake state is
    /// dropped and the page that follows runs its own handshake (spec section
    /// 13.4).
    /// </summary>
    public void PageStarted()
    {
        if (_detached) return;
        // The document generation moves on: a reply to a request of the page
        // that is going away is dropped when it completes, so that it cannot
        // settle a call of the successor that reused the request's id (spec
        // section 7: a caller MAY start its IDs over once its page is gone).
        _generation++;
        _page = new PageState();
    }

    /// <summary>
    /// Sends the ready signal of the current page (spec section 13.4). The
    /// native side sends it at least once in each page, as soon as it can both
    /// receive a hello from the page and send messages to it.
    /// </summary>
    public void SendReady(Action<string> send) => Send(send, ProtocolRules.Event("slimbridge.ready"));

    /// <summary>
    /// Handles one message from the page.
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
        Process(text, sourceUrl, send);
    }

    /// <summary>Applies the rows of spec section 11, in order, to one message.</summary>
    private void Process(string? text, string? sourceUrl, Action<string> send)
    {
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
        JsonValue value;
        try
        {
            value = JsonParser.Parse(text);
        }
        catch (JsonParseException error)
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
        if (value is not JsonObject message)
        {
            Report(DiagnosticKind.NotAnObject, "Dropped a message whose top-level value is not an object");
            return;
        }

        bool hasEvent = message.Contains("event");
        bool hasResponse = message.Contains("result") || message.Contains("error");
        if (message.Contains("method"))
        {
            ProcessRequest(message, hasOtherKinds: hasEvent || hasResponse, sourceUrl, send);
        }
        else if (hasEvent)
        {
            ProcessEvent(message, hasOtherKinds: hasResponse);
        }
        else if (hasResponse)
        {
            ProcessResponse(message);
        }
        else
        {
            Report(DiagnosticKind.InvalidMessage, "Dropped a message that matches no kind");
        }
    }

    private void ProcessRequest(JsonObject message, bool hasOtherKinds, string? sourceUrl, Action<string> send)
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
        if (method == "slimbridge.hello")
        {
            Hello(send, id, paramsValue as JsonObject);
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
            string module = ProtocolRules.ModuleOf(method);
            WebOrigin? origin = WebOrigin.FromDocumentUrl(sourceUrl);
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

    /// <summary>Answers <c>slimbridge.hello</c> (spec sections 13.3 and 13.4).</summary>
    private void Hello(Action<string> send, string id, JsonObject? paramsObject)
    {
        HashSet<int>? offered = Versions(paramsObject?.Get("versions"));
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
                Send(send, ProtocolRules.SuccessResponse(id, $"{{\"version\":{fixedVersion.Value}}}"));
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
        Send(send, ProtocolRules.SuccessResponse(id, $"{{\"version\":{version.Value}}}"));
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

    private void ProcessEvent(JsonObject message, bool hasOtherKinds)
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
        // There are no native event listeners yet (#43), and `slimbridge.*`
        // events never reach the application: dropped silently (spec section 6).
    }

    private void ProcessResponse(JsonObject message)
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
        // The native side makes no calls of its own yet (#43), so no response
        // matches an outstanding request: dropped (spec section 11).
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

    private void Send(Action<string> send, string text)
    {
        // A diagnostic callback may have detached the bridge while this
        // message was being processed: nothing goes out after a detach.
        if (_detached) return;
        try
        {
            send(text);
        }
        catch (Exception error)
        {
            Report(DiagnosticKind.DeliveryError, "A message to the page could not be delivered", error);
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