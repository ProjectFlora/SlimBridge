//
// The native test API of the conformance suite (conformance/README.md,
// "Native test API"), registered on the Windows adapter under test.
//

using System.Text;
using System.Text.Json;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Registers the <c>conformance</c> module on the <see cref="Bridge"/> under
/// test, and allows the runner page for it — an exact origin, or any origin
/// for a page that loads before the attach (see <see cref="Register"/>).
///
/// Every method checks its params as conformance/README.md's table says; params
/// that do not follow it are answered with -32602 (Invalid params).
/// <c>conformance.events</c> is not registered: the Windows adapter has no
/// native event listener, so the harness does not offer the
/// <c>nativeEvents</c> capability.
///
/// The handlers run on the thread that owns the web view (like every bridge
/// method): each one calls its bridge method before its first <c>await</c>, or
/// not at all after one.
/// </summary>
internal static class ConformanceNative
{
    /// <summary>The module every method of the native test API belongs to.</summary>
    public const string Module = "conformance";

    /// <summary>The default timeout of <c>conformance.callJs</c>, in milliseconds.</summary>
    private const int DefaultCallTimeoutMs = 5000;

    /// <summary>
    /// The options the result values of <c>conformance.callJs</c> and
    /// <c>conformance.slowReply</c> convert through: the protocol's depth limit
    /// (spec section 10), as the adapter serializes handler results with.
    /// </summary>
    private static readonly JsonSerializerOptions ConvertOptions =
        new(JsonSerializerDefaults.Web) { MaxDepth = JsonParser.MaxDepth };

    /// <summary>
    /// Registers the native test API on <paramref name="bridge"/>, and allows
    /// the runner page for the <c>conformance</c> module and for native-to-JS
    /// delivery (spec section 12.1), which <c>conformance.emit</c> and
    /// <c>conformance.callJs</c> use. Must run on the thread that owns the web
    /// view, like every bridge method.
    ///
    /// A page that loads before the attach (<paramref name="afterLoad"/>)
    /// commits its document before the adapter's subscriptions exist, and
    /// WebView2 offers no API to classify it after the fact: its document
    /// stays unknown — reported without an origin — until the next observed
    /// navigation (issue #196). No exact origin can ever match it, so the
    /// module and delivery allow <see cref="AllowedOrigins.AnyOrigin"/> there — the
    /// case tests the late-attachment handshake contract, not an allowlist —
    /// while every other page keeps its exact origin.
    /// </summary>
    public static void Register(Bridge bridge, string allowedOrigin, bool afterLoad)
    {
        AllowedOrigins origins = afterLoad ? AllowedOrigins.AnyOrigin : AllowedOrigins.Origins(allowedOrigin);
        bridge.SetAllowedOrigins(Module, origins);
        bridge.SetDeliveryAllowedOrigins(origins);

        // An absent `params` already arrives as `{}` (spec section 4), and the
        // params element answers directly: the document backing it lives until
        // the response goes out (BridgeCore.Dispatch).
        bridge.Register($"{Module}.echo", parameters => Task.FromResult<object?>(parameters));

        bridge.Register($"{Module}.fail", parameters =>
        {
            Dictionary<string, JsonElement> members = ObjectMembers(parameters, "code", "message", "data");
            if (!members.TryGetValue("code", out JsonElement code) || !TryInt32(code, out int codeValue))
                throw InvalidParams("code must be a 32-bit integer");
            if (!members.TryGetValue("message", out JsonElement message) || message.ValueKind != JsonValueKind.String)
                throw InvalidParams("message must be a string");
            // A `data` member sends the element as the error's `data`, an
            // explicit `null` included (spec section 9.1); an absent one sends
            // no `data` member.
            members.TryGetValue("data", out JsonElement data);
            throw new BridgeException(
                codeValue, message.GetString()!,
                data.ValueKind == JsonValueKind.Undefined ? null : data);
        });

        bridge.Register($"{Module}.emit", parameters =>
        {
            Dictionary<string, JsonElement> members = ObjectMembers(parameters, "event", "data");
            if (!members.TryGetValue("event", out JsonElement eventElement) ||
                eventElement.ValueKind != JsonValueKind.String)
                throw InvalidParams("event must be a valid name");
            string eventName = eventElement.GetString()!;
            if (!ProtocolRules.IsValidName(eventName) ||
                eventName.StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal))
                throw InvalidParams("event must be a valid name");
            JsonValue? data = null;
            if (members.TryGetValue("data", out JsonElement dataElement))
            {
                try
                {
                    data = JsonValue.Parse(dataElement.GetRawText());
                }
                catch (JsonParseException)
                {
                    throw InvalidParams("data must be within the protocol's limits");
                }
            }
            // The event is queued (or handed to the page) before the handler
            // returns, so it reaches the page before the response (spec section 6).
            bridge.Emit(eventName, data);
            return Task.FromResult<object?>(null);
        });

        bridge.Register($"{Module}.callJs", parameters =>
        {
            Dictionary<string, JsonElement> members = ObjectMembers(parameters, "method", "params", "timeoutMs");
            if (!members.TryGetValue("method", out JsonElement methodElement) ||
                methodElement.ValueKind != JsonValueKind.String)
                throw InvalidParams("method must be a valid name");
            string method = methodElement.GetString()!;
            if (!ProtocolRules.IsValidName(method))
                throw InvalidParams("method must be a valid name");
            JsonObject? callParams = null;
            if (members.TryGetValue("params", out JsonElement paramsElement))
            {
                if (paramsElement.ValueKind != JsonValueKind.Object)
                    throw InvalidParams("params must be an object");
                callParams = (JsonObject)ParseValue(paramsElement);
            }
            int timeoutMs = DefaultCallTimeoutMs;
            if (members.TryGetValue("timeoutMs", out JsonElement timeoutElement))
            {
                if (!TryInt32(timeoutElement, out int timeout) || timeout <= 0)
                    throw InvalidParams("timeoutMs must be a positive integer");
                timeoutMs = timeout;
            }
            // The call starts before the first `await`: it runs on the thread
            // that owns the web view, like every bridge method.
            Task<JsonValue> call = bridge.CallAsync(method, callParams, TimeSpan.FromMilliseconds(timeoutMs));
            return CallOutcomeAsync(call);
        });

        bridge.Register($"{Module}.slowReply", parameters =>
        {
            Dictionary<string, JsonElement> members = ObjectMembers(parameters, "delayMs", "result");
            if (!members.TryGetValue("delayMs", out JsonElement delayElement) ||
                !TryInt32(delayElement, out int delayMs) || delayMs < 0)
                throw InvalidParams("delayMs must be a non-negative integer");
            members.TryGetValue("result", out JsonElement result);
            return SlowReplyAsync(delayMs, result);
        });
    }

    /// <summary>
    /// The result of <c>conformance.callJs</c>: the call's value, or its
    /// failure. The call's failure is the result, so that the case sees what
    /// the native side received (including a locally produced -32001).
    /// </summary>
    private static async Task<object?> CallOutcomeAsync(Task<JsonValue> call)
    {
        try
        {
            JsonValue result = await call;
            // The wrapper is what the core would send as the `result` member of
            // the callJs response: a result over the depth limit nests deeper
            // than the limit with this object around it, and the core's bounded
            // writer answers -32003 instead of sending it (spec section 10.1).
            return ToElement("{\"result\":" + result.ToJsonText() + "}");
        }
        catch (BridgeException error)
        {
            var errorObject = new StringBuilder();
            errorObject.Append("{\"code\":").Append(error.Code)
                .Append(",\"message\":").Append(JsonSerializer.Serialize(error.Message, ConvertOptions));
            if (error.ErrorData is JsonValue data)
            {
                errorObject.Append(",\"data\":").Append(data.ToJsonText());
            }
            errorObject.Append('}');
            return ToElement("{\"error\":" + errorObject + "}");
        }
        catch (ArgumentException)
        {
            // The adapter refuses a name the page could not register either,
            // such as one in the reserved `slimbridge` module.
            throw InvalidParams("method must be a name the adapter can call");
        }
    }

    /// <summary>
    /// Waits <paramref name="delayMs"/> milliseconds without blocking other
    /// messages, then answers with the params' <c>result</c> element, or with
    /// <c>null</c> when it is absent.
    /// </summary>
    private static async Task<object?> SlowReplyAsync(int delayMs, JsonElement result)
    {
        await Task.Delay(delayMs);
        return result.ValueKind == JsonValueKind.Undefined ? null : result;
    }

    /// <summary>The members of `params`, which may only have the `allowed` names.</summary>
    private static Dictionary<string, JsonElement> ObjectMembers(JsonElement parameters, params string[] allowed)
    {
        var members = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (JsonProperty property in parameters.EnumerateObject())
        {
            if (Array.IndexOf(allowed, property.Name) < 0)
                throw InvalidParams($"unknown parameter {property.Name}");
            members[property.Name] = property.Value;
        }
        return members;
    }

    /// <summary>
    /// The value of a JSON number that is an integer in the <see cref="int"/>
    /// range, as <c>Number.isInteger</c> sees it (<c>1.0</c> is 1), or
    /// <c>false</c> for anything else.
    /// </summary>
    private static bool TryInt32(JsonElement value, out int result)
    {
        result = 0;
        if (value.ValueKind != JsonValueKind.Number) return false;
        if (value.TryGetInt32(out result)) return true;
        // A number the reader cannot hold as an int: an integer only when the
        // double it reads as is one in range (1.0 is 1; 1.5, 2^31, and 1e300
        // are not).
        double asDouble;
        try
        {
            asDouble = value.GetDouble();
        }
        catch (Exception error) when (error is OverflowException or FormatException)
        {
            return false;
        }
        if (asDouble >= int.MinValue && asDouble <= int.MaxValue && asDouble == Math.Floor(asDouble))
        {
            result = (int)asDouble;
            return true;
        }
        return false;
    }

    /// <summary>A params element as the protocol's JSON model (the text is valid JSON within the limits: it came from a parsed message).</summary>
    private static JsonValue ParseValue(JsonElement element) => JsonValue.Parse(element.GetRawText());

    /// <summary>An element that serializes to exactly this JSON text, for the core to answer with.</summary>
    private static object ToElement(string text) => JsonSerializer.Deserialize<JsonElement>(text, ConvertOptions);

    private static BridgeException InvalidParams(string detail) =>
        new(ErrorCode.InvalidParams, $"Invalid params: {detail}");
}
