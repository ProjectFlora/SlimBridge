using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>The protocol engine: registration, the handshake, the rows of spec
/// section 11, the size limits, and the handler dispatch (#42, step 4).</summary>
public class BridgeCoreTests
{
    /// <summary>A core under test: its messages out, its diagnostics, and a send that never fails.</summary>
    private sealed class Harness
    {
        public BridgeCore Core { get; }

        /// <summary>Everything except the pings of the connection check.</summary>
        public List<string> Sent { get; } = new();
        public List<Diagnostic> Diagnostics { get; } = new();

        /// <summary>The document the messages come from, unless a test passes another one.</summary>
        public const string PageUrl = "https://app.example/index.html";

        /// <summary>
        /// A core whose <c>device</c> and <c>camera</c> modules allow the
        /// origin of <see cref="PageUrl"/>, so tests that are not about the
        /// allowlist reach the handlers.
        /// </summary>
        public Harness(int maxMessageSize = ProtocolRules.MinimumMaxMessageSize)
        {
            Core = new BridgeCore(maxMessageSize, Diagnostics.Add, action => action());
            Core.SetAllowedOrigins("device", AllowedOrigins.Origins("https://app.example"));
            Core.SetAllowedOrigins("camera", AllowedOrigins.Origins("https://app.example"));
        }

        public void Receive(string? text) => Receive(text, PageUrl);

        public void Receive(string? text, string? sourceUrl) => Core.Receive(text, sourceUrl, Send);

        private void Send(string text)
        {
            if (!text.Contains("slimbridge.ping", StringComparison.Ordinal)) Sent.Add(text);
        }

        /// <summary>Runs the hello handshake and answers, so requests are served.</summary>
        public void Connect() => Receive("{\"id\":\"js-hello\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");

        public List<DiagnosticKind> Kinds => Diagnostics.Select(d => d.Kind).ToList();
    }

    private static MethodHandler Echo => parameters => Task.FromResult<object?>(parameters);

    // Registration

    [Theory]
    [InlineData("getInfo")]
    [InlineData("Device.getInfo")]
    [InlineData("device.")]
    [InlineData("")]
    public void RefusesAnInvalidName(string method) =>
        Assert.Equal(BridgeRegistrationException.Reason.InvalidName,
            Assert.Throws<BridgeRegistrationException>(() => new Harness().Core.Register(method, Echo)).Kind);

    [Fact]
    public void RefusesTheReservedModule() =>
        Assert.Equal(BridgeRegistrationException.Reason.ReservedName,
            Assert.Throws<BridgeRegistrationException>(() => new Harness().Core.Register("slimbridge.hello", Echo)).Kind);

    [Fact]
    public void RefusesASecondHandlerForTheSameName()
    {
        var core = new Harness().Core;
        core.Register("device.getInfo", Echo);
        Assert.Equal(BridgeRegistrationException.Reason.AlreadyRegistered,
            Assert.Throws<BridgeRegistrationException>(() => core.Register("device.getInfo", Echo)).Kind);
    }

    [Fact]
    public void UnregisterRemovesTheHandler()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", Echo);
        Assert.True(harness.Core.Unregister("device.getInfo"));
        Assert.False(harness.Core.Unregister("device.getInfo"));
    }

    [Fact]
    public void RefusesASizeLimitBelowOneMiB() =>
        Assert.Throws<ArgumentException>(() => new BridgeCore(ProtocolRules.MinimumMaxMessageSize - 1, null, action => action()));

    // Requests and responses

    [Fact]
    public void AnswersARequestWithItsResult()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(new { name = "app" }));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Equal("{\"id\":\"js-1\",\"result\":{\"name\":\"app\"}}", Assert.Single(harness.Sent.Skip(1)));
    }

    [Fact]
    public void TheHandlerSeesAnEmptyObjectWhenTheRequestHasNoParams()
    {
        var harness = new Harness();
        // The element is only valid while the handler runs: read the facts there.
        JsonValueKind? kind = null;
        int memberCount = -1;
        harness.Core.Register("device.getInfo", parameters =>
        {
            kind = parameters.ValueKind;
            memberCount = parameters.EnumerateObject().Count();
            return Task.FromResult<object?>(null);
        });
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Equal(JsonValueKind.Object, kind);
        Assert.Equal(0, memberCount);
        Assert.Equal("{\"id\":\"js-1\",\"result\":null}", harness.Sent[1]);
    }

    [Fact]
    public void TheHandlerSeesTheParamsObject()
    {
        var harness = new Harness();
        harness.Core.Register("camera.takePhoto", parameters =>
            Task.FromResult<object?>(new { quality = parameters.GetProperty("quality").GetDouble() }));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"camera.takePhoto\",\"params\":{\"quality\":0.8}}");
        Assert.Equal("{\"id\":\"js-1\",\"result\":{\"quality\":0.8}}", harness.Sent[1]);
    }

    [Fact]
    public void AnswersAnUnknownMethodWithMinus32601()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32601", harness.Sent[1]);
    }

    [Theory]
    [InlineData("{\"id\":\"js-1\",\"method\":\"getInfo\"}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"event\":\"x.y\"}")]
    public void AnswersAnInvalidRequestWithMinus32600(string request)
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive(request);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32600", harness.Sent[1]);
    }

    [Theory]
    [InlineData("{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"params\":[]}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"params\":null}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"params\":\"x\"}")]
    public void AnswersParamsThatAreNotAnObjectWithMinus32602(string request)
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive(request);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32602", harness.Sent[1]);
    }

    [Theory]
    [InlineData("{\"method\":\"device.getInfo\"}")]
    [InlineData("{\"id\":1,\"method\":\"device.getInfo\"}")]
    [InlineData("{\"id\":\"\",\"method\":\"device.getInfo\"}")]
    [InlineData("{\"id\":\"with space\",\"method\":\"device.getInfo\"}")]
    public void DropsARequestWithoutAValidId(string request)
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive(request);
        Assert.Single(harness.Sent); // only the hello result
        Assert.Contains(DiagnosticKind.MissingId, harness.Kinds);
    }

    // Handshake (spec section 13)

    [Fact]
    public void TheFirstHelloFixesTheVersion()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        Assert.Equal("{\"id\":\"js-1\",\"result\":{\"version\":1}}", Assert.Single(harness.Sent));
    }

    [Fact]
    public void ARequestBeforeTheHandshakeGetsMinus32004()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", Echo);
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32004", Assert.Single(harness.Sent));
    }

    [Fact]
    public void ARequestForAnUnknownMethodBeforeTheHandshakeGetsMinus32004Too()
    {
        // Checked before the method lookup, so it tells nothing about what exists (spec section 9.2).
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.nothing\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32004", Assert.Single(harness.Sent));
    }

    [Fact]
    public void ALaterHelloKeepsTheFixedVersion()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        Assert.Equal("{\"id\":\"js-2\",\"result\":{\"version\":1}}", harness.Sent[1]);
    }

    [Fact]
    public void AHelloWithoutACommonVersionGetsMinus32005WithTheSupportedVersions()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2]}}");
        string sent = Assert.Single(harness.Sent);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32005", sent);
        Assert.Contains("\"versions\":[1]", sent);
    }

    [Fact]
    public void AHelloAfterTheVersionIsFixedAndMissingItGetsMinus32005WithOnlyTheFixedVersion()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[2]}}");
        Assert.Contains("\"versions\":[1]", harness.Sent[1]);
        // The page keeps working on the fixed version.
        harness.Core.Register("device.getInfo", Echo);
        harness.Receive("{\"id\":\"js-3\",\"method\":\"device.getInfo\"}");
        Assert.Equal("{\"id\":\"js-3\",\"result\":{}}", harness.Sent[2]);
    }

    [Theory]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\"}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{}}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[]}}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[0]}}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1,1]}}")]
    [InlineData("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":\"1\"}}")]
    public void AHelloWithBadVersionsGetsMinus32602(string hello)
    {
        var harness = new Harness();
        harness.Receive(hello);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32602", Assert.Single(harness.Sent));
    }

    [Fact]
    public void ANewPageStartsANewHandshake()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        harness.Core.PageStarted();
        // The new page is not connected until it answers its own hello.
        harness.Receive("{\"id\":\"js-2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        Assert.Equal("{\"id\":\"js-2\",\"result\":{\"version\":1}}", harness.Sent[1]);
    }

    [Fact]
    public void SendReadySendsTheReadyEvent()
    {
        var harness = new Harness();
        harness.Core.SendReady(harness.Sent.Add);
        Assert.Equal("{\"event\":\"slimbridge.ready\"}", Assert.Single(harness.Sent));
    }

    // Malformed messages (spec section 11)

    [Fact]
    public void DropsInvalidJsonWithAParseError()
    {
        var harness = new Harness();
        harness.Receive("not json");
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.ParseError }, harness.Kinds);
    }

    [Fact]
    public void DropsADuplicateMemberEvenWithAnId()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\",\"method\":\"device.other\"}");
        Assert.Single(harness.Sent); // no answer: the two readers would disagree
        Assert.Contains(DiagnosticKind.DuplicateMember, harness.Kinds);
    }

    [Theory]
    [InlineData("[]")]
    [InlineData("42")]
    [InlineData("\"text\"")]
    [InlineData("null")]
    public void DropsATopLevelValueThatIsNotAnObject(string text)
    {
        var harness = new Harness();
        harness.Receive(text);
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.NotAnObject }, harness.Kinds);
    }

    [Fact]
    public void DropsAMessageThatMatchesNoKind()
    {
        var harness = new Harness();
        harness.Receive("{\"unknown\":1}");
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.InvalidMessage }, harness.Kinds);
    }

    [Fact]
    public void DropsAResponseThatMatchesNoOutstandingRequest()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive("{\"id\":\"native-1\",\"result\":1}");
        Assert.Single(harness.Sent);
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    [Fact]
    public void DropsAResponseWithBothResultAndError()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"result\":1,\"error\":{\"code\":-32603,\"message\":\"x\"}}");
        Assert.Empty(harness.Sent);
        Assert.Contains(DiagnosticKind.InvalidMessage, harness.Kinds);
    }

    [Fact]
    public void DropsAnInvalidEventSilentlyOrWithADiagnosticButNeverAnswers()
    {
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-1\",\"event\":\"page.changed\"}"); // an event with an id
        harness.Receive("{\"event\":\"NotAName\"}");
        harness.Receive("{\"event\":\"page.changed\"}"); // before the handshake
        Assert.Empty(harness.Sent);
        Assert.Contains(DiagnosticKind.ReceivedBeforeHandshake, harness.Kinds);
    }

    [Fact]
    public void DropsTheReadyEventFromThePageSilently()
    {
        var harness = new Harness();
        harness.Receive("{\"event\":\"slimbridge.ready\"}");
        Assert.Empty(harness.Sent);
        Assert.Empty(harness.Diagnostics);
    }

    [Fact]
    public void AThrowingDiagnosticCallbackNeverStopsTheReceiver()
    {
        var core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, _ => throw new InvalidOperationException(), action => action());
        var sent = new List<string>();
        core.Receive("not json", Harness.PageUrl, sent.Add);
        core.Receive("{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}", Harness.PageUrl, sent.Add);
        Assert.Equal(
            new[] { "{\"id\":\"js-1\",\"result\":{\"version\":1}}", "{\"id\":\"native-ping-1\",\"method\":\"slimbridge.ping\"}" },
            sent);
    }

    // Size limits (spec section 10)

    [Fact]
    public void DropsAnOversizedMessageWithoutParsingIt()
    {
        var harness = new Harness();
        string text = "{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1],\"pad\":\"" + new string('x', ProtocolRules.MinimumMaxMessageSize) + "\"}}";
        Assert.True(text.Length > ProtocolRules.MinimumMaxMessageSize);
        harness.Receive(text);
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.MessageTooLarge }, harness.Kinds);
    }

    [Fact]
    public void AcceptsAMessageOfExactlyOneMiB()
    {
        var harness = new Harness();
        string hello = "{\"id\":\"js-1\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1],\"pad\":\"";
        string text = hello + new string('x', ProtocolRules.MinimumMaxMessageSize - Encoding.UTF8.GetByteCount(hello) - 3) + "\"}}";
        Assert.Equal(ProtocolRules.MinimumMaxMessageSize, ProtocolRules.Utf8Size(text));
        harness.Receive(text);
        Assert.Equal("{\"id\":\"js-1\",\"result\":{\"version\":1}}", Assert.Single(harness.Sent));
    }

    [Fact]
    public void DropsAMessageNestedDeeperThanTheLimitLikeAnOversizedOne()
    {
        var harness = new Harness();
        string text = new string('[', 513) + new string(']', 513);
        harness.Receive(text);
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.TooDeep }, harness.Kinds);
    }

    [Fact]
    public void AnswersMinus32003InPlaceOfATooLargeResult()
    {
        var harness = new Harness();
        harness.Core.Register("device.big", _ => Task.FromResult<object?>(new string('x', ProtocolRules.MinimumMaxMessageSize)));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.big\"}");
        string sent = harness.Sent[1];
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32003", sent);
        Assert.Contains(DiagnosticKind.ResponseTooLarge, harness.Kinds);
    }

    [Fact]
    public void AnswersMinus32003InPlaceOfATooDeepResult()
    {
        var harness = new Harness();
        object? deep = 1;
        for (int i = 0; i < 600; i++) deep = new[] { deep };
        harness.Core.Register("device.deep", _ => Task.FromResult<object?>(deep));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.deep\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32003", harness.Sent[1]);
    }

    [Fact]
    public void AnswersMinus32003ForAResultDeeperThanTheSerializerLimit()
    {
        var harness = new Harness();
        // Deeper than the serializer's limit (the protocol's depth limit):
        // still -32003 (spec section 10.1), not a serialization failure.
        object? deep = 1;
        for (int i = 0; i < 2000; i++) deep = new[] { deep };
        harness.Core.Register("device.deep", _ => Task.FromResult<object?>(deep));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.deep\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32003", harness.Sent[1]);
    }

    [Fact]
    public void ReplacesAnErrorWhoseDataNestsTooDeepWithMinus32003AndNoData()
    {
        var harness = new Harness();
        object? deep = 1;
        for (int i = 0; i < 600; i++) deep = new[] { deep };
        harness.Core.Register("device.getInfo", _ => throw new BridgeException(1001, "Camera permission denied", deep));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Equal(
            "{\"id\":\"js-1\",\"error\":{\"code\":-32003,\"message\":\"Message too large: the error nests deeper than 512 levels\"}}",
            harness.Sent[1]);
    }

    [Fact]
    public void AnswersMinus32603WhenAConverterThrowsJsonExceptionOfItsOwn()
    {
        // A JsonException that is not the serializer's depth failure keeps
        // the -32603 mapping: the result cannot be sent, for the converter's
        // reason, not because it nests too deep.
        var harness = new Harness();
        harness.Core.Register("device.bad", _ => Task.FromResult<object?>(new BadValue()));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.bad\"}");
        Assert.Equal("{\"id\":\"js-1\",\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}", harness.Sent[1]);
    }

    [Fact]
    public void SendsTheOriginalErrorWithoutDataWhenTheErrorDataFailsSerialization()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => throw new BridgeException(1001, "Camera permission denied", new BadValue()));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Equal("{\"id\":\"js-1\",\"error\":{\"code\":1001,\"message\":\"Camera permission denied\"}}", harness.Sent[1]);
    }

    /// <summary>A value whose converter throws a JsonException of its own.</summary>
    [JsonConverter(typeof(BadValueConverter))]
    private sealed class BadValue { }

    private sealed class BadValueConverter : JsonConverter<BadValue>
    {
        public override BadValue Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
            throw new NotSupportedException();

        public override void Write(Utf8JsonWriter writer, BadValue value, JsonSerializerOptions options) =>
            throw new JsonException("The converter failed on purpose");
    }

    // Handler errors

    [Fact]
    public void AThrownBridgeExceptionBecomesItsErrorObject()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ =>
            throw new BridgeException(1001, "Camera permission denied", new { permission = "camera" }));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        string sent = harness.Sent[1];
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":1001,\"message\":\"Camera permission denied\"", sent);
        Assert.Contains("\"data\":{\"permission\":\"camera\"}", sent);
        Assert.EndsWith("}}", sent);
    }

    [Fact]
    public void AnyOtherExceptionBecomesMinus32603WithoutDetails()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => throw new InvalidOperationException("secret detail"));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Equal("{\"id\":\"js-1\",\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}", harness.Sent[1]);
        Assert.Contains(DiagnosticKind.HandlerError, harness.Kinds);
        Assert.DoesNotContain("secret detail", string.Join("\n", harness.Sent));
    }

    [Fact]
    public void AHandlerThatThrowsBeforeItsFirstAwaitStillAnswers()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => throw new BridgeException(ErrorCode.InvalidParams, "Invalid params: a must be a number"));
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32602", harness.Sent[1]);
    }

    // Origin allowlist (#44)

    private const string GetInfo = "{\"id\":\"js-1\",\"method\":\"device.getInfo\"}";

    [Theory]
    [InlineData("https://app.example/")]
    [InlineData("https://app.example/deep/page.html?q=1#top")]
    [InlineData("HTTPS://APP.example:443/")]
    public void ServesAnAllowedOrigin(string sourceUrl)
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(new { ok = true }));
        harness.Connect();
        harness.Receive(GetInfo, sourceUrl);
        Assert.Equal("{\"id\":\"js-1\",\"result\":{\"ok\":true}}", harness.Sent[1]);
        Assert.Empty(harness.Diagnostics);
    }

    [Theory]
    [InlineData("https://evil.example/", "https://evil.example")]
    [InlineData("http://app.example/", "http://app.example")]
    [InlineData("https://www.app.example/", "https://www.app.example")]
    [InlineData("https://app.example:8443/", "https://app.example:8443")]
    [InlineData("about:blank", "null")]
    [InlineData("data:text/html,hi", "null")]
    [InlineData("file:///C:/app/index.html", "null")]
    [InlineData("file://server/share/index.html", "null")]
    [InlineData(null, "null")]
    public void RefusesAnOriginTheModuleDoesNotAllow(string? sourceUrl, string originText)
    {
        var harness = new Harness();
        int calls = 0;
        harness.Core.Register("device.getInfo", _ =>
        {
            calls++;
            return Task.FromResult<object?>(null);
        });
        harness.Connect();
        harness.Receive(GetInfo, sourceUrl);
        Assert.Equal($"{{\"id\":\"js-1\",\"error\":{{\"code\":-32000,\"message\":\"Origin not allowed: {originText}\"}}}}", harness.Sent[1]);
        Assert.Equal(0, calls);
        Assert.Equal(new[] { DiagnosticKind.OriginNotAllowed }, harness.Kinds);
    }

    [Fact]
    public void ChecksTheOriginBeforeTheMethodLookup()
    {
        // A disallowed origin gets -32000 whether or not the method exists
        // (spec section 9.2), so it cannot probe which methods exist.
        var harness = new Harness();
        harness.Core.Register("device.getInfo", Echo);
        harness.Connect();
        harness.Receive(GetInfo, "https://evil.example/");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"device.missing\"}", "https://evil.example/");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32000", harness.Sent[1]);
        Assert.StartsWith("{\"id\":\"js-2\",\"error\":{\"code\":-32000", harness.Sent[2]);
        // From an allowed origin, the unknown method is -32601.
        harness.Receive("{\"id\":\"js-3\",\"method\":\"device.missing\"}");
        Assert.StartsWith("{\"id\":\"js-3\",\"error\":{\"code\":-32601", harness.Sent[3]);
    }

    [Fact]
    public void AnswersNotConnectedBeforeTheOriginCheck()
    {
        // Row order of spec section 11: the handshake check comes first.
        var harness = new Harness();
        harness.Receive(GetInfo, "https://evil.example/");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32004", harness.Sent[0]);
    }

    [Fact]
    public void RefusesAModuleWithoutAnAllowlist()
    {
        var harness = new Harness();
        harness.Core.Register("storage.get", Echo);
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"storage.get\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32000", harness.Sent[1]);
        Assert.Contains("the module storage", harness.Diagnostics[0].Message);
    }

    [Fact]
    public void AnEmptyAllowlistAllowsNoOrigin()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", Echo);
        harness.Core.SetAllowedOrigins("device", AllowedOrigins.Origins(Array.Empty<string>()));
        harness.Connect();
        harness.Receive(GetInfo);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32000", harness.Sent[1]);
    }

    [Fact]
    public void AnyAllowsEveryOriginOpaqueIncluded()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        harness.Core.SetAllowedOrigins("device", AllowedOrigins.AnyOrigin);
        harness.Connect();
        harness.Receive(GetInfo, "https://evil.example/");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"device.getInfo\"}", "about:blank");
        Assert.Equal("{\"id\":\"js-1\",\"result\":null}", harness.Sent[1]);
        Assert.Equal("{\"id\":\"js-2\",\"result\":null}", harness.Sent[2]);
    }

    [Fact]
    public void AllowlistsArePerModule()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        harness.Core.Register("camera.takePhoto", _ => Task.FromResult<object?>(null));
        harness.Core.SetAllowedOrigins("camera", AllowedOrigins.Origins("https://other.example"));
        harness.Connect();
        harness.Receive(GetInfo, "https://other.example/");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"camera.takePhoto\"}", "https://other.example/");
        harness.Receive("{\"id\":\"js-3\",\"method\":\"camera.takePhoto\"}");
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32000", harness.Sent[1]);
        Assert.Equal("{\"id\":\"js-2\",\"result\":null}", harness.Sent[2]);
        Assert.StartsWith("{\"id\":\"js-3\",\"error\":{\"code\":-32000", harness.Sent[3]);
    }

    [Fact]
    public void RemovingTheAllowlistRefusesTheModuleAgain()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        harness.Connect();
        Assert.True(harness.Core.RemoveAllowedOrigins("device"));
        Assert.False(harness.Core.RemoveAllowedOrigins("device"));
        harness.Receive(GetInfo);
        Assert.StartsWith("{\"id\":\"js-1\",\"error\":{\"code\":-32000", harness.Sent[1]);
    }

    [Fact]
    public void TheReservedModuleIsNotSubjectToTheAllowlist()
    {
        // Hello is answered for any origin (spec section 13.3), and other
        // reserved names stay -32601, not -32000.
        var harness = new Harness();
        harness.Receive("{\"id\":\"js-hello\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}", "https://evil.example/");
        harness.Receive("{\"id\":\"js-2\",\"method\":\"slimbridge.other\"}", "https://evil.example/");
        Assert.Equal("{\"id\":\"js-hello\",\"result\":{\"version\":1}}", harness.Sent[0]);
        Assert.StartsWith("{\"id\":\"js-2\",\"error\":{\"code\":-32601", harness.Sent[1]);
        Assert.Empty(harness.Diagnostics);
    }

    [Theory]
    [InlineData("", BridgeRegistrationException.Reason.InvalidModule)]
    [InlineData("Device", BridgeRegistrationException.Reason.InvalidModule)]
    [InlineData("device.getInfo", BridgeRegistrationException.Reason.InvalidModule)]
    [InlineData("my-module", BridgeRegistrationException.Reason.InvalidModule)]
    [InlineData("slimbridge", BridgeRegistrationException.Reason.ReservedName)]
    public void RefusesAnAllowlistForAnInvalidModule(string module, BridgeRegistrationException.Reason reason)
    {
        var error = Assert.Throws<BridgeRegistrationException>(() =>
            new Harness().Core.SetAllowedOrigins(module, AllowedOrigins.AnyOrigin));
        Assert.Equal(reason, error.Kind);
        Assert.Equal(module, error.Name);
    }

    [Fact]
    public void RefusesAnInvalidOriginAndKeepsTheAllowlist()
    {
        var harness = new Harness();
        harness.Core.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        var error = Assert.Throws<BridgeRegistrationException>(() =>
            harness.Core.SetAllowedOrigins("device", AllowedOrigins.Origins("https://other.example", "https://*.example")));
        Assert.Equal(BridgeRegistrationException.Reason.InvalidOrigin, error.Kind);
        Assert.Equal("https://*.example", error.Name);
        // The previous allowlist still applies.
        harness.Connect();
        harness.Receive(GetInfo);
        Assert.Equal("{\"id\":\"js-1\",\"result\":null}", harness.Sent[1]);
    }

    // Lifecycle

    [Fact]
    public void ADetachedBridgeAnswersNothingAndItsHandlersGetNoReply()
    {
        var harness = new Harness();
        var completion = new TaskCompletionSource<object?>();
        harness.Core.Register("device.getInfo", _ => completion.Task);
        harness.Connect();
        harness.Core.Detach();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.getInfo\"}");
        Assert.Single(harness.Sent); // only the hello result
        completion.SetResult(1);
        Assert.Single(harness.Sent); // the late result goes nowhere
    }

    [Fact]
    public void ANonStringMessageIsDroppedAsInvalid()
    {
        var harness = new Harness();
        harness.Receive(null);
        Assert.Empty(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.InvalidMessage }, harness.Kinds);
    }

    [Fact]
    public void AReplyIsDroppedAfterTheDocumentIsGone()
    {
        // The successor page may reuse the request's id (spec section 7), so
        // a reply that completes after its document went away is dropped
        // instead of settling the successor's call.
        var harness = new Harness();
        var gate = new TaskCompletionSource<object?>();
        harness.Core.Register("device.slow", _ => gate.Task);
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.slow\"}");
        harness.Core.PageStarted();
        gate.SetResult(1);
        Assert.Single(harness.Sent); // only the hello result: the late reply went nowhere
    }
}
