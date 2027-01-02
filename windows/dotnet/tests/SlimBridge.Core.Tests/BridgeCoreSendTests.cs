using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>The core's sending side (native to JS): events, calls, the queue
/// before the handshake, timeouts and cancellation, and the settlement of the
/// native side's own requests (#43).</summary>
public class BridgeCoreSendTests
{
    /// <summary>A core under test: its messages out, its diagnostics, and a
    /// send that records what the page would receive.
    /// <see cref="FailFirstSend"/> makes the first delivery throw, as a failed
    /// delivery does; <see cref="OnReported"/> is what a diagnostic callback
    /// does.</summary>
    private sealed class Harness
    {
        public BridgeCore Core { get; }

        /// <summary>Everything except the pings of the connection check.</summary>
        public List<string> Sent { get; } = new();

        /// <summary>The ids of the pings (spec section 13.4) that the page has not answered yet.</summary>
        private readonly Queue<string> _pings = new();

        public List<Diagnostic> Diagnostics { get; } = new();

        public Action<Diagnostic>? OnReported { get; set; }

        public bool FailFirstSend { get; set; }

        /// <summary>When set, a delivery whose text contains this string
        /// throws, as a failed delivery does: any send, not only the first.</summary>
        public string? FailSendContaining { get; set; }

        /// <summary>A core whose <c>conformance</c> module allows the test
        /// page's origin, so the tests that are not about the allowlist
        /// (#44) reach the handler. Delivery is allowed to the test page's
        /// origin too, unless <paramref name="delivery"/> is <c>false</c>, so
        /// the tests that are not about the delivery allowlist (#198) reach
        /// the page.</summary>
        public Harness(bool delivery = true)
        {
            Core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, Report, action => action());
            Core.SetAllowedOrigins("conformance", AllowedOrigins.Origins("https://app.example"));
            if (delivery) Core.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"), Send);
        }

        private void Report(Diagnostic diagnostic)
        {
            Diagnostics.Add(diagnostic);
            OnReported?.Invoke(diagnostic);
        }

        private void Send(string text)
        {
            if (text.Contains("slimbridge.ping", StringComparison.Ordinal))
            {
                _pings.Enqueue(text.Split('"')[3]);
                return;
            }
            Sent.Add(text);
            if (FailFirstSend && Sent.Count == 1) throw new InvalidOperationException("The delivery failed");
            if (FailSendContaining != null && text.Contains(FailSendContaining, StringComparison.Ordinal))
                throw new InvalidOperationException("The delivery failed");
        }

        /// <summary>The page sends the hello, and the handshake completes.</summary>
        public void Connect() => Receive("{\"id\":\"js-hello\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");

        public void Receive(string? text) => ReceiveFrom(text, "https://app.example/index.html");

        /// <summary>The page at <paramref name="sourceUrl"/> sends <paramref name="text"/>; <c>null</c> is a message without a source. It answers the pings it gets, as a connected page does.</summary>
        public void ReceiveFrom(string? text, string? sourceUrl)
        {
            Core.Receive(text, sourceUrl, Send);
            while (_pings.TryDequeue(out string? id))
                Core.Receive("{\"id\":\"" + id + "\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}", sourceUrl, Send);
        }

        /// <summary>The page at <paramref name="sourceUrl"/> sends the hello, and the handshake completes.</summary>
        public void ConnectFrom(string? sourceUrl) =>
            ReceiveFrom("{\"id\":\"js-hello\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}", sourceUrl);

        /// <summary>The transport reports the document's CSP sandbox
        /// classification to the core (issue #196): <c>null</c> is unknown —
        /// the document committed before its response was seen.</summary>
        public void Classify(bool? sandboxed, string? documentUrl = null) =>
            Core.DocumentClassification(sandboxed, documentUrl, Send);

        /// <summary>The app replaces the delivery allowlist (spec section
        /// 12.1), with the harness's send for a flush the switch releases.</summary>
        public void SetDelivery(AllowedOrigins allowed) => Core.SetDeliveryAllowedOrigins(allowed, Send);

        /// <summary>The app removes the delivery allowlist, with the harness's
        /// send for a message a diagnostic callback makes deliverable again.</summary>
        public bool RemoveDelivery() => Core.RemoveDeliveryAllowedOrigins(Send);

        public void Emit(string eventName, JsonValue? data = null) => Core.Emit(eventName, data, Send);

        public Task<JsonValue> Call(string method, JsonObject? parameters = null, TimeSpan? timeout = null, CancellationToken cancellationToken = default) =>
            Core.CallAsync(method, parameters, timeout, cancellationToken, Send);

        /// <summary>The page answers the native request with this id and this result text.</summary>
        public void Answer(string id, string resultText) => Receive($"{{\"id\":\"{id}\",\"result\":{resultText}}}");

        /// <summary>The page answers the native request with this id and this error text.</summary>
        public void AnswerError(string id, string errorText) => Receive($"{{\"id\":\"{id}\",\"error\":{errorText}}}");

        public List<DiagnosticKind> Kinds => Diagnostics.Select(d => d.Kind).ToList();
    }

    /// <summary>A string with the characters the issue names: quotes,
    /// newlines, and non-ASCII text.</summary>
    private const string Awkward = "a \"quote\" and 'tick' a \\backslash\na newline\tat abreak \0a NUL é ✓ 漢字 \U0001F600 emoji";

    /// <summary>An object with these members, in order.</summary>
    private static JsonObject Params(params (string Name, JsonValue Value)[] members)
    {
        var obj = new JsonObject();
        foreach ((string name, JsonValue value) in members) obj.Set(name, value);
        return obj;
    }

    /// <summary>A value nested <paramref name="depth"/> arrays deep, around 1.</summary>
    private static JsonValue Nest(int depth)
    {
        JsonValue value = JsonNumber.Of(1);
        for (int i = 0; i < depth; i++) value = new JsonArray(value);
        return value;
    }

    /// <summary>The nesting depth of a value: each array or object adds one.</summary>
    private static int DepthOf(JsonValue value) => value switch
    {
        JsonArray array => array.Count == 0 ? 1 : 1 + array.Select(DepthOf).Max(),
        JsonObject obj => obj.Count == 0 ? 1 : 1 + obj.Values.Select(DepthOf).Max(),
        _ => 0,
    };

    // Events

    [Fact]
    public void AnEmittedEventIsSentWithItsData()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("page.changed", Params(("online", JsonBool.False)));
        Assert.Equal("{\"event\":\"page.changed\",\"data\":{\"online\":false}}", Assert.Single(harness.Sent.Skip(1)));
    }

    [Fact]
    public void AnEventWithoutDataOmitsTheMember()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("app.didBecomeActive");
        Assert.Equal("{\"event\":\"app.didBecomeActive\"}", Assert.Single(harness.Sent.Skip(1)));
    }

    [Fact]
    public void AnEventWithJsonNullDataSendsAnExplicitNull()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("app.changed", JsonNull.Instance);
        Assert.Equal("{\"event\":\"app.changed\",\"data\":null}", Assert.Single(harness.Sent.Skip(1)));
    }

    [Fact]
    public void AnEventPayloadPassesUnchanged()
    {
        var harness = new Harness();
        harness.Connect();
        JsonValue data = Params(("text", new JsonString(Awkward)), ("count", JsonNumber.Of(3)));
        harness.Emit("page.changed", data);
        string sent = Assert.Single(harness.Sent.Skip(1));
        // The text escapes as JSON.stringify writes it: no raw control
        // characters, non-ASCII written as it is.
        Assert.DoesNotContain('\n', sent);
        Assert.DoesNotContain('\t', sent);
        Assert.DoesNotContain('\0', sent);
        Assert.Contains("\\n", sent);
        Assert.Contains("\\u0000", sent);
        Assert.Contains("é", sent);
        Assert.Contains("漢字", sent);
        // And it reads back unchanged.
        JsonObject parsed = Assert.IsType<JsonObject>(JsonValue.Parse(sent));
        Assert.Equal(data, parsed.Get("data"));
    }

    [Fact]
    public void EventsAreSentInTheOrderTheyWereMade()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("app.one");
        harness.Emit("app.two", JsonNumber.Of(2));
        harness.Emit("app.three");
        Assert.Equal(
            new[] { "{\"event\":\"app.one\"}", "{\"event\":\"app.two\",\"data\":2}", "{\"event\":\"app.three\"}" },
            harness.Sent.Skip(1).ToArray());
    }

    [Fact]
    public void AnEventBeforeTheHandshakeWaitsForTheHelloResult()
    {
        var harness = new Harness();
        harness.Emit("app.early", JsonNumber.Of(1));
        Assert.Empty(harness.Sent);
        harness.Connect();
        // The hello result, then the queue, in order (spec section 13.6).
        Assert.Equal(2, harness.Sent.Count);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Equal("{\"event\":\"app.early\",\"data\":1}", harness.Sent[1]);
    }

    [Fact]
    public void AnEventAfterDetachIsDroppedSilently()
    {
        var harness = new Harness();
        harness.Core.Detach();
        harness.Emit("app.late", null);
        Assert.Empty(harness.Sent);
        Assert.Empty(harness.Diagnostics);
    }

    [Fact]
    public void AnOversizedEventIsNotSent()
    {
        var harness = new Harness();
        harness.Connect();
        BridgeException error = Assert.Throws<BridgeException>(
            () => harness.Emit("app.big", new JsonString(new string('x', ProtocolRules.MinimumMaxMessageSize))));
        Assert.Equal(ErrorCode.MessageTooLarge, error.Code);
        Assert.Contains(DiagnosticKind.EventTooLarge, harness.Kinds);
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public void ATooDeepEventIsNotSent()
    {
        var harness = new Harness();
        harness.Connect();
        BridgeException error = Assert.Throws<BridgeException>(() => harness.Emit("app.deep", Nest(512)));
        Assert.Equal(ErrorCode.MessageTooLarge, error.Code);
        Assert.Contains(DiagnosticKind.EventTooLarge, harness.Kinds);
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public void AnInvalidEventNameIsRefused()
    {
        var harness = new Harness();
        harness.Connect();
        Assert.Throws<ArgumentException>(() => harness.Emit("Bad", null));
        Assert.Throws<ArgumentException>(() => harness.Emit("slimbridge.ready", null));
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public void AMessageMadeByADiagnosticCallbackDuringTheFlushJoinsTheQueue()
    {
        var harness = new Harness { FailFirstSend = true };
        harness.Emit("app.first", null);
        harness.Emit("app.second", null);
        // The hello result's delivery fails: its diagnostic callback makes an
        // event, which joins the queue instead of jumping ahead of it, so the
        // FIFO order of spec section 13.6 is kept.
        harness.OnReported = _ => harness.Emit("app.late", null);
        harness.Connect();
        Assert.Equal(4, harness.Sent.Count);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Equal("{\"event\":\"app.first\"}", harness.Sent[1]);
        Assert.Equal("{\"event\":\"app.second\"}", harness.Sent[2]);
        Assert.Equal("{\"event\":\"app.late\"}", harness.Sent[3]);
        Assert.Contains(DiagnosticKind.DeliveryError, harness.Kinds);
    }

    [Fact]
    public void AnEventEmittedByAHandlerIsSentBeforeTheHandlersResponse()
    {
        var harness = new Harness();
        harness.Core.Register("conformance.emit", _ =>
        {
            harness.Emit("page.changed", null);
            return Task.FromResult<object?>(null);
        });
        harness.Connect();
        harness.Receive("{\"id\":\"js-1\",\"method\":\"conformance.emit\"}");
        // The event goes out while the handler runs; the response follows: an
        // event is never answered (spec section 6).
        Assert.Equal("{\"event\":\"page.changed\"}", harness.Sent[1]);
        Assert.Equal("{\"id\":\"js-1\",\"result\":null}", harness.Sent[2]);
    }

    // Calls: sending and settling

    [Fact]
    public async Task ACallIsSentWithANativeIdAndCompletesWithTheResult()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.greet", Params(("name", new JsonString("native"))));
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.greet\",\"params\":{\"name\":\"native\"}}", Assert.Single(harness.Sent.Skip(1)));
        harness.Answer("native-1", "{\"greeting\":\"hello, native\"}");
        Assert.Equal("{\"greeting\":\"hello, native\"}", (await call).ToJsonText());
    }

    [Fact]
    public async Task ACallWithoutParametersOmitsTheMember()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.greet");
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.greet\"}", Assert.Single(harness.Sent.Skip(1)));
        harness.Answer("native-1", "null");
        await call;
    }

    [Fact]
    public async Task ACallResultOfNullCompletesWithJsonNull()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.ping");
        harness.Answer("native-1", "null");
        Assert.Same(JsonNull.Instance, await call);
    }

    [Fact]
    public async Task APageErrorObjectFaultsTheCall()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.read");
        harness.AnswerError("native-1", "{\"code\":1001,\"message\":\"Denied\",\"data\":{\"who\":\"camera\"}}");
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(1001, error.Code);
        Assert.Equal("Denied", error.Message);
        JsonObject data = Assert.IsType<JsonObject>(error.ErrorData);
        Assert.Equal("\"camera\"", data.Get("who")!.ToJsonText());
    }

    [Fact]
    public async Task AnInvalidMethodNameIsRefused()
    {
        var harness = new Harness();
        harness.Connect();
        await Assert.ThrowsAsync<ArgumentException>(() => harness.Call("Bad"));
        await Assert.ThrowsAsync<ArgumentException>(() => harness.Call("slimbridge.hello"));
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public async Task ACallPayloadRoundTripsUnchanged()
    {
        var harness = new Harness();
        harness.Connect();
        JsonObject parameters = Params(("text", new JsonString(Awkward)), ("count", JsonNumber.Of(3)));
        Task<JsonValue> call = harness.Call("page.echo", parameters);
        string request = Assert.Single(harness.Sent.Skip(1));
        // The request text escapes as JSON.stringify writes it, and reads back
        // to the same params.
        Assert.DoesNotContain('\n', request);
        Assert.DoesNotContain('\t', request);
        Assert.DoesNotContain('\0', request);
        JsonObject parsed = Assert.IsType<JsonObject>(JsonValue.Parse(request));
        Assert.Equal(parameters, parsed.Get("params"));
        // The page echoes the params back as the result.
        harness.Answer("native-1", parameters.ToJsonText());
        Assert.Equal(parameters, await call);
    }

    // Calls: the queue before the handshake

    [Fact]
    public async Task QueuedCallsAndEventsAreSentInOrderAfterTheHelloResult()
    {
        var harness = new Harness();
        harness.Emit("app.first", null);
        Task<JsonValue> call = harness.Call("page.middle");
        harness.Emit("app.last", JsonNull.Instance);
        Assert.Empty(harness.Sent);
        harness.Connect();
        // The hello result, then the queue, in order (spec section 13.6).
        Assert.Equal(4, harness.Sent.Count);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Equal("{\"event\":\"app.first\"}", harness.Sent[1]);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.middle\"}", harness.Sent[2]);
        Assert.Equal("{\"event\":\"app.last\",\"data\":null}", harness.Sent[3]);
        harness.Answer("native-1", "\"done\"");
        Assert.Equal("\"done\"", (await call).ToJsonText());
    }

    [Fact]
    public async Task AQueuedCallCancelledBeforeTheFlushIsNeverSent()
    {
        var harness = new Harness();
        using var cancellation = new CancellationTokenSource();
        Task<JsonValue> call = harness.Call("page.slow", null, null, cancellation.Token);
        cancellation.Cancel();
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Cancelled, error.Code);
        harness.Connect();
        // Only the hello result: the cancelled call was never sent.
        Assert.Single(harness.Sent);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
    }

    [Fact]
    public async Task AQueuedCallThatExpiredBeforeTheFlushIsNotSent()
    {
        var harness = new Harness();
        Task<JsonValue> call = harness.Call("page.slow", null, TimeSpan.FromMilliseconds(50));
        // The timeout runs from when the call was made, even while the request
        // is still queued (spec section 9.3).
        await Task.Delay(300);
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Timeout, error.Code);
        harness.Connect();
        // Only the hello result: the expired call was never sent.
        Assert.Single(harness.Sent);
    }

    [Fact]
    public async Task AQueuedCallWhoseDeliveryFailsIsSettledAndForgotten()
    {
        var harness = new Harness { FailSendContaining = "\"method\":\"page.greet\"" };
        // Queued, with the timeout disabled: when the flush's delivery fails,
        // no timeout callback would ever clean the call up afterwards.
        Task<JsonValue> call = harness.Call("page.greet", null, TimeSpan.Zero);
        harness.Connect();
        // The flush tried to send the request and its delivery failed: the call
        // is settled with -32004, as an immediate send that is not delivered
        // is (spec section 13.6).
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        Assert.Contains(DiagnosticKind.DeliveryError, harness.Kinds);
        // The failed request is no longer outstanding: a response to it matches
        // nothing and is dropped and reported (spec section 11), instead of
        // settling the entry a failed delivery left behind.
        harness.Answer("native-1", "\"late\"");
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    [Fact]
    public async Task CallIdsStartOverWithANewPage()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> first = harness.Call("page.a");
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.a\"}", Assert.Single(harness.Sent.Skip(1)));
        harness.Core.PageStarted();
        BridgeException gone = await Assert.ThrowsAsync<BridgeException>(async () => await first);
        Assert.Equal(ErrorCode.NotConnected, gone.Code);
        // The new page's ids start over (spec section 7).
        harness.Connect();
        Task<JsonValue> second = harness.Call("page.b");
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.b\"}", harness.Sent.Last());
        harness.Answer("native-1", "1");
        Assert.Equal("1", (await second).ToJsonText());
    }

    // Queue bound (spec section 13.6)

    /// <summary>The data string that makes an event's JSON text exactly
    /// <c>bytes</c> long: <c>{"event":"name","data":"n a's"}</c> is 22 +
    /// name.Length + n bytes.</summary>
    private static JsonString Padded(string name, int bytes) => new(new string('a', bytes - 22 - name.Length));

    [Fact]
    public void QueueBoundDropsAnEventThatDoesNotFit()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 100;
        harness.Emit("app.first", Padded("app.first", 100)); // exactly 100 bytes: fits an empty queue
        Assert.Equal(100, harness.Core.QueuedBytes);
        harness.Emit("app.over", new JsonString("a")); // 22 + 8 + 1 = 31: 100 + 31 > 100, dropped
        // The dropped event does not change the total.
        Assert.Equal(100, harness.Core.QueuedBytes);
        Assert.Contains(DiagnosticKind.EventDropped, harness.Kinds);
        harness.Connect();
        // The event that fit is sent at the flush; the dropped one never is.
        Assert.Equal(2, harness.Sent.Count);
        Assert.StartsWith("{\"event\":\"app.first\"", harness.Sent[1]);
    }

    [Fact]
    public async Task QueueBoundRejectsACallThatDoesNotFit()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 100;
        harness.Emit("app.filler", Padded("app.filler", 100)); // the queue now holds exactly the bound
        Assert.Equal(100, harness.Core.QueuedBytes);
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await harness.Call("page.echo"));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // The rejected call was never queued.
        Assert.Equal(100, harness.Core.QueuedBytes);
    }

    [Fact]
    public async Task QueueBoundGivesAnAlreadyCancelledCallCancelledNotQueueFull()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 100;
        harness.Emit("app.filler", Padded("app.filler", 100)); // the queue now holds exactly the bound
        Assert.Equal(100, harness.Core.QueuedBytes);
        using var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        // A call the caller already cancelled fails with -32002 (Cancelled)
        // even when the queue is full: the bound must not turn the caller's
        // own cancellation into a connection failure (spec section 9.3).
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("page.echo", null, null, cancellation.Token));
        Assert.Equal(ErrorCode.Cancelled, error.Code);
        // The call was never queued: the queue is untouched.
        Assert.Equal(100, harness.Core.QueuedBytes);
    }

    [Fact]
    public void QueueBoundTotalGoesDownOnFlush()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        harness.Emit("app.a", Padded("app.a", 100));
        harness.Emit("app.b", Padded("app.b", 100));
        Assert.Equal(200, harness.Core.QueuedBytes);
        harness.Connect();
        // The flush emptied the queue and the total.
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    [Fact]
    public async Task QueueBoundTotalGoesDownOnTimeout()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        Task<JsonValue> call = harness.Call("page.echo", null, TimeSpan.FromMilliseconds(50));
        Assert.True(harness.Core.QueuedBytes > 0, "the call is queued while it waits");
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Timeout, error.Code);
        // The timed-out call left the queue and the total.
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    [Fact]
    public async Task QueueBoundTotalGoesDownOnCancellation()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        using var cancellation = new CancellationTokenSource();
        Task<JsonValue> call = harness.Call("page.echo", null, null, cancellation.Token);
        Assert.True(harness.Core.QueuedBytes > 0, "the call is queued while it waits");
        cancellation.Cancel();
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Cancelled, error.Code);
        // The cancelled call left the queue and the total.
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    [Fact]
    public void QueueBoundTotalGoesDownWhenThePageGoesAway()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        harness.Emit("app.a", Padded("app.a", 100));
        Assert.Equal(100, harness.Core.QueuedBytes);
        harness.Core.PageStarted(); // a new page: the old queue is discarded
        // The new page starts with an empty total.
        Assert.Equal(0, harness.Core.QueuedBytes);
        Assert.Contains(DiagnosticKind.EventDropped, harness.Kinds);
    }

    [Fact]
    public void QueueBoundIsTheLargerOf16MiBAndMaxMessageSize()
    {
        // With the default 1 MiB limit, the bound is 16 MiB.
        var harness = new Harness();
        Assert.Equal(16L * 1024 * 1024, harness.Core.QueueSizeLimit);
        // With a larger limit, the bound is the limit, so a message over 16 MiB
        // but within maxMessageSize is queued, not dropped: a fixed 16 MiB bound
        // would refuse it.
        int maxMessageSize = 17 * 1024 * 1024;
        var diagnostics = new List<Diagnostic>();
        var core = new BridgeCore(maxMessageSize, diagnostics.Add, action => action());
        Assert.Equal(maxMessageSize, core.QueueSizeLimit);
        int bytes = 16 * 1024 * 1024 + 1024;
        core.Emit("app.big", new JsonString(new string('a', bytes - 22 - "app.big".Length)), _ => { });
        Assert.Equal(bytes, core.QueuedBytes);
        Assert.Empty(diagnostics);
    }

    [Fact]
    public void AQueueOverflowReportDoesNotReenter()
    {
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 100;
        harness.Emit("app.first", Padded("app.first", 100)); // the queue now holds exactly the bound
        Assert.Equal(100, harness.Core.QueuedBytes);
        // A diagnostics hook that forwards every diagnostic to the page as an
        // event, as a diagnostics panel does: the forwarded event meets the same
        // full queue. Without the guard its drop is reported too and the hook
        // reenters without end — a StackOverflowException no handler catches. The
        // counter bounds the reentry so a regression fails the test, not the process.
        int reports = 0;
        harness.OnReported = _ =>
        {
            reports++;
            if (reports <= 10) harness.Emit("diagnostics.reported", new JsonString("a"));
        };
        harness.Emit("app.over", new JsonString("a")); // does not fit: dropped and reported once
        Assert.Equal(1, reports);
        Assert.Equal(new[] { DiagnosticKind.EventDropped }, harness.Kinds);
        Assert.Equal(100, harness.Core.QueuedBytes);
        // The guard ends with the report: a later overflow is reported again.
        harness.OnReported = null;
        harness.Emit("app.over2", new JsonString("a"));
        Assert.Equal(2, harness.Kinds.Count);
        Assert.Equal(100, harness.Core.QueuedBytes);
    }

    [Fact]
    public void AFailedDeliveryFreesItsCapacityForTheCallbackEventThatExactlyFits()
    {
        // The bound of spec section 13.6 counts the queue as it is when the
        // diagnostic callback of a failed delivery runs: the entry whose
        // delivery failed has left the queue, so its capacity is free for the
        // message the callback makes. An event that exactly fits the remaining
        // queue joins it and is delivered — it is not dropped as full against
        // the entry that is already gone.
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        // The queue holds exactly the bound: two 100-byte events.
        harness.Emit("page.first", Padded("page.first", 100));
        harness.Emit("page.second", Padded("page.second", 100));
        Assert.Equal(200, harness.Core.QueuedBytes);
        // The first delivery of the drain fails, and the app — reacting to the
        // failed delivery from the diagnostic callback — makes an event of its
        // own: 100 bytes, which fit the queue exactly once the failed entry's
        // bytes are out of the total.
        harness.FailSendContaining = "page.first";
        harness.OnReported = diagnostic =>
        {
            if (diagnostic.Kind != DiagnosticKind.DeliveryError) return;
            harness.Emit("page.duringCallback", Padded("page.duringCallback", 100));
        };
        harness.Connect();
        // The failed event is reported as a delivery error, and nothing else:
        // the callback's event joined the queue instead of being dropped.
        Assert.Equal(new[] { DiagnosticKind.DeliveryError }, harness.Kinds);
        // The drain delivers the queue as it kept it — the failed event's text
        // is recorded before its delivery fails — the second event, then the
        // event the callback made.
        Assert.StartsWith("{\"event\":\"page.first\"", harness.Sent[1]);
        Assert.StartsWith("{\"event\":\"page.second\"", harness.Sent[2]);
        Assert.StartsWith("{\"event\":\"page.duringCallback\"", harness.Sent[3]);
        Assert.Equal(4, harness.Sent.Count);
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    // Calls: timeouts and cancellation

    [Fact]
    public async Task ACallThatTimesOutFailsWithMinus32001AndALateResponseIsDropped()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.slow", null, TimeSpan.FromMilliseconds(100));
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Timeout, error.Code);
        // Nothing else was sent to the page about the timeout (spec section 9.3).
        Assert.Equal(2, harness.Sent.Count); // the hello result and the request
        // The page's late response matches nothing (spec section 11).
        harness.Answer("native-1", "\"late\"");
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    [Fact]
    public async Task AZeroTimeoutDisablesTheTimeout()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.slow", null, TimeSpan.Zero);
        await Task.Delay(150);
        harness.Answer("native-1", "\"done\"");
        Assert.Equal("\"done\"", (await call).ToJsonText());
    }

    [Fact]
    public async Task ATimeoutOverTheMaximumIsRejectedBeforeTheCallIsSent()
    {
        var harness = new Harness();
        harness.Connect();
        // The timeout runs on CancellationTokenSource.CancelAfter, whose delay
        // on .NET 10 is limited to 4,294,967,294 milliseconds: a longer
        // timeout is rejected up front, not by the timer, and never reaches
        // the queue.
        Task<JsonValue> call = harness.Call("page.a", null, TimeSpan.FromDays(60));
        ArgumentOutOfRangeException error = await Assert.ThrowsAsync<ArgumentOutOfRangeException>(async () => await call);
        Assert.Equal("timeout", error.ParamName);
        // Only the hello result was sent: the rejected call consumed no id.
        Assert.Single(harness.Sent);
    }

    [Fact]
    public async Task TheMaximumSupportedTimeoutIsAccepted()
    {
        var harness = new Harness();
        harness.Connect();
        // The boundary itself is within the timer's limit, so the call runs.
        Task<JsonValue> call = harness.Call("page.a", null, TimeSpan.FromMilliseconds(4_294_967_294));
        harness.Answer("native-1", "\"done\"");
        Assert.Equal("\"done\"", (await call).ToJsonText());
    }

    [Fact]
    public async Task ATimeoutAboveInt32MaxValueIsAcceptedAndTheCallCompletes()
    {
        var harness = new Harness();
        harness.Connect();
        // The timer's limit is above Int32.MaxValue milliseconds, so a 30 day
        // timeout is within it: the call is queued and completes with the
        // page's response.
        Task<JsonValue> call = harness.Call("page.a", null, TimeSpan.FromDays(30));
        harness.Answer("native-1", "\"done\"");
        Assert.Equal("\"done\"", (await call).ToJsonText());
    }

    [Fact]
    public async Task ACanceledCallFailsWithMinus32002AndALateResponseIsDropped()
    {
        var harness = new Harness();
        harness.Connect();
        using var cancellation = new CancellationTokenSource();
        Task<JsonValue> call = harness.Call("page.slow", null, null, cancellation.Token);
        cancellation.Cancel();
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.Cancelled, error.Code);
        harness.Answer("native-1", "\"late\"");
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    [Fact]
    public async Task IdsAreNotReusedWithinAPageAfterATimeout()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> first = harness.Call("page.slow", null, TimeSpan.FromMilliseconds(50));
        await Assert.ThrowsAsync<BridgeException>(async () => await first);
        Task<JsonValue> second = harness.Call("page.faster");
        Assert.Contains("\"id\":\"native-2\"", harness.Sent.Last());
        harness.Answer("native-2", "\"done\"");
        Assert.Equal("\"done\"", (await second).ToJsonText());
        // The first call's late response matches nothing: its id is gone for good.
        harness.Answer("native-1", "\"late\"");
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    // Calls: the page going away and detaching

    [Fact]
    public async Task PageStartedRejectsAnOutstandingCallWithMinus32004()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.a");
        harness.Core.PageStarted();
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
    }

    [Fact]
    public async Task PageStartedDropsQueuedCallsAndEvents()
    {
        var harness = new Harness();
        Task<JsonValue> queued = harness.Call("page.a");
        harness.Emit("app.gone", null);
        harness.Core.PageStarted();
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await queued);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        Assert.Contains(DiagnosticKind.EventDropped, harness.Kinds);
    }

    [Fact]
    public async Task DetachRejectsOutstandingAndQueuedCallsAndDropsQueuedEvents()
    {
        var connected = new Harness();
        connected.Connect();
        Task<JsonValue> outstanding = connected.Call("page.a");
        connected.Core.Detach();
        BridgeException rejected = await Assert.ThrowsAsync<BridgeException>(async () => await outstanding);
        Assert.Equal(ErrorCode.NotConnected, rejected.Code);

        var withQueue = new Harness();
        Task<JsonValue> queued = withQueue.Call("page.b");
        withQueue.Emit("app.gone", null);
        withQueue.Core.Detach();
        BridgeException dropped = await Assert.ThrowsAsync<BridgeException>(async () => await queued);
        Assert.Equal(ErrorCode.NotConnected, dropped.Code);
        Assert.Contains(DiagnosticKind.EventDropped, withQueue.Kinds);

        // After a detach: calls fail, and events are dropped silently.
        BridgeException later = await Assert.ThrowsAsync<BridgeException>(async () => await withQueue.Call("page.c"));
        Assert.Equal(ErrorCode.NotConnected, later.Code);
        int before = withQueue.Diagnostics.Count;
        withQueue.Emit("app.after", null);
        Assert.Equal(before, withQueue.Diagnostics.Count);
        Assert.Empty(withQueue.Sent); // nothing was sent: no handshake, and no message after the detach
    }

    // Calls: limits and response matching

    [Fact]
    public async Task AnOversizedRequestIsNotSent()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.echo", Params(("pad", new JsonString(new string('x', ProtocolRules.MinimumMaxMessageSize)))));
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.MessageTooLarge, error.Code);
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public async Task ATooDeepRequestIsNotSent()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.echo", Params(("deep", Nest(512))));
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.MessageTooLarge, error.Code);
        Assert.Single(harness.Sent); // only the hello result
    }

    [Fact]
    public async Task ARequestAtTheDepthLimitIsSent()
    {
        var harness = new Harness();
        harness.Connect();
        // The request object and the params object add two levels; the value
        // may nest 510 more: the message reaches the protocol's 512-level
        // limit and is still sent (spec section 10).
        Task<JsonValue> call = harness.Call("page.echo", Params(("deep", Nest(510))));
        Assert.Contains("\"deep\"", harness.Sent.Last());
        harness.Answer("native-1", "null");
        await call;
    }

    [Fact]
    public async Task ADeepResultPassesThroughUnchanged()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.deep");
        // A result nested 511 levels: the response object adds one, and the
        // protocol requires accepting at least 512 (spec section 10). A
        // System.Text.Json value would have failed here at its 64-level limit.
        string deep = new string('[', 511) + "1" + new string(']', 511);
        harness.Answer("native-1", deep);
        Assert.Equal(511, DepthOf(await call));
    }

    [Fact]
    public async Task OutOfOrderResponsesSettleTheirOwnCalls()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> first = harness.Call("page.a");
        Task<JsonValue> second = harness.Call("page.b");
        harness.Answer("native-2", "\"b\"");
        harness.Answer("native-1", "\"a\"");
        Assert.Equal("\"a\"", (await first).ToJsonText());
        Assert.Equal("\"b\"", (await second).ToJsonText());
        Assert.DoesNotContain(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    [Fact]
    public async Task ASecondResponseToASettledCallIsDropped()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Call("page.a");
        harness.Answer("native-1", "1");
        await call;
        harness.Answer("native-1", "2");
        Assert.Contains(DiagnosticKind.UnknownResponse, harness.Kinds);
    }

    // The delivery origin gate (spec section 12.1)

    [Fact]
    public async Task DeliveryIsRefusedWhenNoAllowlistIsSet()
    {
        var harness = new Harness(delivery: false);
        // The page's origin is known and still refused: the default is closed.
        harness.Connect();
        // The hello result is not an application-level message: delivered.
        Assert.Single(harness.Sent);
        // The event is dropped, never delivered, and reported.
        harness.Emit("page.changed");
        Assert.Single(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("https://app.example", harness.Diagnostics[0].Message);
        // The call fails with -32004, and the request is never delivered.
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await harness.Call("page.add"));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        Assert.Contains("not allowed for delivery", error.Message);
        Assert.Single(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed, DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
    }

    [Fact]
    public async Task ACallCancelledBeforeARefusedImmediateSendFailsWithMinus32002()
    {
        var harness = new Harness(delivery: false);
        harness.Connect();
        using var cancellation = new CancellationTokenSource();
        cancellation.Cancel();
        // Cancellation comes first: the call fails with -32002, not -32004, and
        // the refusal is neither reported nor sent.
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("page.add", cancellationToken: cancellation.Token));
        Assert.Equal(ErrorCode.Cancelled, error.Code);
        Assert.Single(harness.Sent);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public async Task AnAllowedOriginReceivesDelivery()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("page.changed");
        Task<JsonValue> call = harness.Call("page.add");
        Assert.Equal("{\"event\":\"page.changed\"}", harness.Sent[1]);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"page.add\"}", harness.Sent[2]);
        harness.Answer("native-1", "3");
        Assert.Equal("3", (await call).ToJsonText());
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public void AnyOriginIncludesOpaqueOrigins()
    {
        // A page without a tuple origin: a hello without a source, and one
        // from a NavigateToString document (about:blank).
        foreach (string? source in new[] { null, "about:blank" })
        {
            var harness = new Harness(delivery: false);
            harness.SetDelivery(AllowedOrigins.AnyOrigin);
            harness.ConnectFrom(source);
            harness.Emit("page.changed");
            Assert.Equal("{\"event\":\"page.changed\"}", harness.Sent[1]);
            Assert.Empty(harness.Kinds);
            // An opaque origin matches no entry of Origins(...).
            var strict = new Harness();
            strict.ConnectFrom(source);
            strict.Emit("page.changed");
            Assert.Single(strict.Sent);
            Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, strict.Kinds);
        }
    }

    [Fact]
    public async Task QueuedMessagesAreCheckedWhenTheQueueFlushes()
    {
        var harness = new Harness();
        // Messages made before the handshake wait in the queue; the page that
        // then connects has an origin that is not allowed.
        harness.Emit("page.changed");
        Task<JsonValue> call = harness.Call("page.add", timeout: TimeSpan.Zero);
        Assert.Empty(harness.Sent);
        harness.ConnectFrom("https://evil.example/index.html");
        // The hello result went out; the queued event and call did not.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // In the queue's order: the event first, then the call.
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed, DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.changed", harness.Diagnostics[0].Message);
        Assert.Contains("the request native-1", harness.Diagnostics[1].Message);
        Assert.Contains("https://evil.example", harness.Diagnostics[1].Message);
    }

    [Fact]
    public void TheHandshakeAndResponsesAreNotGated()
    {
        var harness = new Harness(delivery: false);
        // The hello result and the ready signal go out with no allowlist set
        // (spec section 12.1).
        harness.Connect();
        harness.Core.SendReady(text => harness.Sent.Add(text));
        Assert.Equal(2, harness.Sent.Count);
        Assert.Equal("{\"event\":\"slimbridge.ready\"}", harness.Sent[1]);
        // A response to the page's request goes back to it too: here the
        // -32601 of a method without a handler.
        harness.Receive("{\"id\":\"js-1\",\"method\":\"conformance.missing\"}");
        Assert.Equal(3, harness.Sent.Count);
        Assert.Contains("-32601", harness.Sent[2]);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public void TheDeliveryAllowlistAppliesToTheNextMessageSent()
    {
        var harness = new Harness(delivery: false);
        harness.Connect();
        // Closed: refused.
        harness.Emit("page.changed");
        Assert.Single(harness.Sent);
        // An invalid entry throws and changes nothing.
        BridgeRegistrationException invalid = Assert.Throws<BridgeRegistrationException>(
            () => harness.SetDelivery(AllowedOrigins.Origins("not an origin")));
        Assert.Equal(BridgeRegistrationException.Reason.InvalidOrigin, invalid.Kind);
        harness.Emit("page.changed");
        Assert.Single(harness.Sent);
        // Setting an allowlist that holds the page's origin delivers.
        harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
        harness.Emit("page.changed");
        Assert.Equal(2, harness.Sent.Count);
        // Replacing it with one that does not hold the page's origin refuses.
        harness.SetDelivery(AllowedOrigins.Origins("https://other.example"));
        harness.Emit("page.changed");
        Assert.Equal(2, harness.Sent.Count);
        // Removing it closes delivery; only the first removal reports that
        // there was an allowlist.
        harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
        Assert.True(harness.RemoveDelivery());
        Assert.False(harness.RemoveDelivery());
        harness.Emit("page.changed");
        Assert.Equal(2, harness.Sent.Count);
        Assert.Equal(4, harness.Kinds.Count(kind => kind == DiagnosticKind.DeliveryOriginNotAllowed));
    }

    [Fact]
    public void AnAllowlistSetWhileMessagesAreQueuedAppliesToTheFlush()
    {
        var harness = new Harness(delivery: false);
        harness.Emit("page.changed");
        harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
        harness.Connect();
        Assert.Equal("{\"event\":\"page.changed\"}", harness.Sent[1]);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public void APageIsCheckedAgainstTheOriginRecordedForIt()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Emit("page.first");
        Assert.Equal("{\"event\":\"page.first\"}", harness.Sent[1]);
        // A new page of another origin: its own hello records its origin.
        harness.Core.PageStarted();
        harness.ConnectFrom("https://evil.example/landing.html");
        harness.Emit("page.second");
        Assert.Equal(3, harness.Sent.Count);
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        // A later hello of the same page does not change the recorded origin.
        harness.Receive("{\"id\":\"js-hello-2\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}");
        harness.Emit("page.third");
        Assert.Equal(4, harness.Sent.Count);
        Assert.Equal(2, harness.Kinds.Count);
        // And the page after that, back on the allowed origin, is delivered to.
        harness.Core.PageStarted();
        harness.Connect();
        harness.Emit("page.fourth");
        Assert.Equal("{\"event\":\"page.fourth\"}", harness.Sent[^1]);
        Assert.Equal(2, harness.Kinds.Count);
    }

    // The withheld origin while the document is unclassified (issue #196)

    [Fact]
    public async Task DeliveryIsWithheldUntilTheDocumentsClassificationArrives()
    {
        // The document commits before its response is seen (no ordering
        // guarantee): its hello runs while the classification is unknown, and
        // the origin of its messages is withheld. An event made before the
        // hello waits in the queue; the hello completes, but the queue is not
        // flushed until the response classifies the document.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.changed", Params(("step", JsonNumber.Of(1))));
        // The hello of the unclassified document: the adapter reports it
        // without a source, like an opaque origin's.
        harness.ConnectFrom(null);
        // The hello result is out; the event waits — no delivery, and no
        // refusal: it is withheld, not dropped.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        Assert.Empty(harness.Kinds);
        // An event and a call made after the hello, while the classification
        // is still unknown, join the same queue: one delivery policy waits
        // for it, so they are neither sent ahead of the queued event nor
        // refused against the withheld origin.
        harness.Emit("page.after");
        Task<JsonValue> call = harness.Call("conformance.echo");
        Assert.Single(harness.Sent);
        Assert.Empty(harness.Kinds);
        Assert.False(call.IsCompleted);
        // The delayed response classifies the document as plain: its origin
        // is its URL's, the delivery allowlist holds it, and the queue flushes.
        harness.Classify(false, "https://app.example/index.html");
        // The flush keeps the one order: the event queued before the hello,
        // then the event and the call made after it.
        Assert.Equal("{\"event\":\"page.changed\",\"data\":{\"step\":1}}", harness.Sent[1]);
        Assert.Equal("{\"event\":\"page.after\"}", harness.Sent[2]);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[3]);
        Assert.Empty(harness.Kinds);
        // The call runs like any queued call: its timeout ran from when it was
        // made, and the page's answer settles it.
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await call).ToJsonText());
    }

    [Fact]
    public async Task AQueuedDeliveryIsRefusedWhenTheClassificationIsSandboxed()
    {
        // The same scenario, and the delayed response classifies the document
        // as sandboxed into an opaque origin: the origin withheld from its
        // hello stays withheld, and the queue flushes with the delivery gate
        // closed, like any opaque origin's. A message made after the hello
        // waits in the same queue and is refused with it.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.changed", Params(("step", JsonNumber.Of(1))));
        harness.ConnectFrom(null);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        harness.Emit("page.after");
        Task<JsonValue> call = harness.Call("conformance.echo");
        harness.Classify(true, "https://app.example/index.html");
        // Both events are dropped and reported, in queue order: the document's
        // origin is opaque.
        Assert.Single(harness.Sent);
        Assert.Equal(3, harness.Kinds.Count(kind => kind == DiagnosticKind.DeliveryOriginNotAllowed));
        Assert.Contains("the event page.changed", harness.Diagnostics[0].Message);
        Assert.Contains("the event page.after", harness.Diagnostics[1].Message);
        Assert.Contains("the request native-1", harness.Diagnostics[2].Message);
        Assert.Contains("(null)", harness.Diagnostics[0].Message);
        // The call is refused with -32004, like a queued call of an opaque page.
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await call);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
    }

    [Fact]
    public async Task AnyDeliveryReachesThePageWithoutAClassificationThatNeverArrives()
    {
        // The document commits before its response is seen, and the response
        // never arrives — a document served from a cache or synthesized by a
        // service worker has no response event. AllowedOrigins.AnyOrigin allows the
        // withheld origin either way, so delivery does not wait for the
        // classification: the document is opaque for delivery for good, like
        // a classified sandboxed one's, and the absent callback strands
        // nothing.
        var harness = new Harness();
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.before");
        // The hello of the unclassified document completes, and the queue
        // flushes right after its result: no classification callback ran.
        harness.ConnectFrom(null);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Equal("{\"event\":\"page.before\"}", harness.Sent[1]);
        // An event and a call made after the hello pass the delivery gate like
        // any message's, and reach the page without the classification.
        harness.Emit("page.after");
        Task<JsonValue> call = harness.Call("conformance.echo");
        Assert.Equal("{\"event\":\"page.after\"}", harness.Sent[2]);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[3]);
        Assert.Empty(harness.Kinds);
        // The call runs like any call of an allowed page: the page's answer
        // settles it.
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await call).ToJsonText());
        // A classification that arrives late changes nothing about what the
        // page received: it records the origin, and the queue — empty, the
        // page got every message as it was made — is not flushed a second time.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Equal(4, harness.Sent.Count);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public void AnAllowlistChangedToAnyDoesNotOvertakeMessagesAlreadyWaitingForTheClassification()
    {
        // The delivery allowlist is exact while the document is unclassified,
        // so its messages wait in the queue. Switching the allowlist to
        // AllowedOrigins.AnyOrigin mid-wait drains the held queue on the spot: the
        // messages already waiting go first, in the order the queue kept, and
        // a message made after the switch follows them instead of overtaking
        // them. A classification that arrives later finds the queue drained
        // and changes nothing about what the page received.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.waiting");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        // The switch releases the hold and drains the queue: the waiting
        // event goes out, and the message made after it follows.
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        Assert.Equal("{\"event\":\"page.waiting\"}", harness.Sent[1]);
        harness.Emit("page.after");
        Assert.Equal("{\"event\":\"page.after\"}", harness.Sent[2]);
        Assert.Equal(3, harness.Sent.Count);
        // The classification arrives: it records the origin, and the drained
        // queue is not flushed a second time.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Equal(3, harness.Sent.Count);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public async Task AnAllowlistChangedToAnyDrainsTheHeldQueueWithoutAClassification()
    {
        // The same switch as the overtake test, with no classification
        // callback: AllowedOrigins.AnyOrigin decides delivery without the withheld
        // origin, so the switch itself drains the held queue instead of
        // stranding it until a classification that may never arrive. The
        // queued event and the queued call reach the page in the order the
        // queue kept — the call is answered like any call's, its deadline and
        // cancellation rechecked by the drain — and the messages made after
        // the switch follow.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.waiting");
        Task<JsonValue> heldCall = harness.Call("conformance.echo");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        // The switch drains the held queue, in the order it kept: the waiting
        // event first, the waiting call after it. No classification callback
        // ran, and none is needed.
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        Assert.Equal("{\"event\":\"page.waiting\"}", harness.Sent[1]);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[2]);
        // The drained call reached the page while it waited in the queue, and
        // the page's answer settles it like any call's.
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await heldCall).ToJsonText());
        // The messages made after the switch follow the drained ones, in
        // order: the event goes out at once, and the call with it.
        harness.Emit("page.after");
        Task<JsonValue> laterCall = harness.Call("conformance.echo");
        Assert.Equal("{\"event\":\"page.after\"}", harness.Sent[3]);
        Assert.Equal("{\"id\":\"native-2\",\"method\":\"conformance.echo\"}", harness.Sent[4]);
        harness.Answer("native-2", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await laterCall).ToJsonText());
        Assert.Equal(5, harness.Sent.Count);
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public async Task AnAllowlistTightenedDuringTheDrainHoldsTheQueueAgainForTheClassification()
    {
        // The hold is active: the document's classification is unknown, and the
        // delivery allowlist is exact origins, which does not allow the withheld
        // origin. Switching to AllowedOrigins.AnyOrigin releases the hold and drains
        // the queue — and a failed delivery's diagnostic callback restores the
        // exact-origin rule mid-drain. The drain does not refuse the unsent
        // messages against the origin withheld from the document: the hold is
        // back, and they wait for the classification. A delayed response
        // classifying the document as plain delivers them in order — the unsent
        // entries ahead of the event the callback made.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.first");
        Task<JsonValue> heldCall = harness.Call("conformance.echo");
        harness.Emit("page.second");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        // The first delivery of the drain fails, and the app — reacting to the
        // failed delivery from the diagnostic callback — restores the
        // exact-origin rule and makes an event of its own.
        harness.FailSendContaining = "page.first";
        harness.OnReported = _ =>
        {
            harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
            harness.Emit("page.duringCallback");
        };
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        // The failed event is reported as a delivery error and dropped. The rest
        // of the queue is not refused: the hold is back, and the messages wait
        // for the classification — the call is not settled.
        Assert.Equal(2, harness.Sent.Count);
        Assert.Equal(new[] { DiagnosticKind.DeliveryError }, harness.Kinds);
        Assert.False(heldCall.IsCompleted);
        // The delayed response classifies the document as plain: its origin is
        // its URL's, the exact-origin rule allows it, and the held messages are
        // delivered in the order the queue kept — the held call, then the second
        // event, then the event the callback made.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[2]);
        Assert.Equal("{\"event\":\"page.second\"}", harness.Sent[3]);
        Assert.Equal("{\"event\":\"page.duringCallback\"}", harness.Sent[4]);
        Assert.Equal(5, harness.Sent.Count);
        Assert.Equal(new[] { DiagnosticKind.DeliveryError }, harness.Kinds);
        // The held call runs like any queued call: its timeout ran from when it
        // was made, and the page's answer settles it.
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await heldCall).ToJsonText());
    }

    [Fact]
    public void AReholdKeepsTheQueueBoundExactWhenTheCallbackMakesMessages()
    {
        // The bound of spec section 13.6 survives the re-hold a tightened
        // allowlist causes: the unsent entries keep their bytes counted
        // through the drain, so the event the diagnostic callback makes
        // cannot consume their capacity — it is dropped like any event that
        // does not fit, and the re-inserted entry waits for the
        // classification with the total still exact.
        var harness = new Harness();
        harness.Core.QueueSizeLimit = 200;
        harness.Core.PageStarted();
        harness.Classify(null);
        // The queue holds exactly the bound: two 100-byte events.
        harness.Emit("page.first", Padded("page.first", 100));
        harness.Emit("page.second", Padded("page.second", 100));
        Assert.Equal(200, harness.Core.QueuedBytes);
        harness.ConnectFrom(null);
        // The first delivery of the drain fails, and the app — reacting to the
        // failed delivery from the diagnostic callback — restores the
        // exact-origin rule and makes an event of its own: 150 bytes, which
        // fit an empty queue but not the queue as it is.
        harness.FailSendContaining = "page.first";
        harness.OnReported = diagnostic =>
        {
            if (diagnostic.Kind != DiagnosticKind.DeliveryError) return;
            harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
            harness.Emit("page.duringCallback", Padded("page.duringCallback", 150));
        };
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        // The failed event is reported as a delivery error. The callback's
        // event does not fit — the unsent entry still holds its 100 bytes —
        // so it is dropped and reported instead of joining the queue: the
        // total never passed the bound, and the hold is back.
        Assert.Equal(new[] { DiagnosticKind.DeliveryError, DiagnosticKind.EventDropped }, harness.Kinds);
        Assert.Equal(100, harness.Core.QueuedBytes);
        // The delayed response classifies the document as plain: the
        // exact-origin rule allows its origin, and the held event is
        // delivered. The dropped event never goes out.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Contains(harness.Sent, text => text.StartsWith("{\"event\":\"page.second\"", StringComparison.Ordinal));
        Assert.DoesNotContain(harness.Sent, text => text.Contains("page.duringCallback"));
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    [Fact]
    public async Task ACallCancelledOrExpiredDuringTheDrainIsSettledWhenTheHoldReturns()
    {
        // While the drain runs, the unsent messages are in neither the queue
        // nor the outstanding calls, so a cancellation or a timeout that fires
        // then finds nothing to settle. When the diagnostic callback also
        // restores the exact-origin rule, those calls must be settled as the
        // hold returns: their callbacks have already run, and would leave a
        // call without a deadline pending for good.
        var harness = new Harness();
        using var cancellation = new CancellationTokenSource();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.first");
        Task<JsonValue> liveCall = harness.Call("conformance.echo", timeout: TimeSpan.Zero);
        Task<JsonValue> cancelledCall = harness.Call("conformance.echo", timeout: TimeSpan.Zero, cancellationToken: cancellation.Token);
        Task<JsonValue> expiredCall = harness.Call("conformance.echo", timeout: TimeSpan.FromMilliseconds(200));
        harness.Emit("page.second");
        harness.ConnectFrom(null);
        harness.FailSendContaining = "page.first";
        harness.OnReported = _ =>
        {
            harness.SetDelivery(AllowedOrigins.Origins("https://app.example"));
            cancellation.Cancel();
            Thread.Sleep(400);
        };
        harness.SetDelivery(AllowedOrigins.AnyOrigin);
        // Both are settled before any classification or later drain.
        Assert.True(cancelledCall.IsCompleted);
        Assert.True(expiredCall.IsCompleted);
        Assert.Equal(ErrorCode.Cancelled, (await Assert.ThrowsAsync<BridgeException>(() => cancelledCall)).Code);
        Assert.Equal(ErrorCode.Timeout, (await Assert.ThrowsAsync<BridgeException>(() => expiredCall)).Code);
        Assert.False(liveCall.IsCompleted);
        Assert.Equal(2, harness.Sent.Count);
        // The live messages kept their order.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Equal(4, harness.Sent.Count);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[2]);
        Assert.Equal("{\"event\":\"page.second\"}", harness.Sent[3]);
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await liveCall).ToJsonText());
    }

    [Fact]
    public async Task AClosedDeliveryRefusesAnUnclassifiedDocumentAtOnce()
    {
        // No delivery allowlist: delivery is closed. The document commits
        // before its response is seen, and the response never arrives, so the
        // classification stays unknown. A closed delivery does not wait for
        // the classification: the classification cannot make delivery
        // eligible, so the gate refuses the messages at once, like any closed
        // delivery's, instead of retaining them until the navigation or the
        // detach.
        var harness = new Harness(delivery: false);
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.before");
        // The hello of the unclassified document: the event queued before it
        // is refused by the hello's flush, not held — a closed allowlist
        // never holds the queue.
        harness.ConnectFrom(null);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Single(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.before", harness.Diagnostics[0].Message);
        // An event made after the hello is dropped and reported at once, not
        // retained with its serialized payload.
        harness.Emit("page.after");
        Assert.Single(harness.Sent);
        Assert.Equal(2, harness.Kinds.Count);
        Assert.Contains("the event page.after", harness.Diagnostics[1].Message);
        // A call is refused with -32004 at once: it is not left pending for
        // its timeout, nor for a classification that may never arrive.
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("conformance.echo"));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        Assert.Equal(3, harness.Kinds.Count);
        Assert.Contains("the request native-1", harness.Diagnostics[2].Message);
        // The refusals name the withheld origin as null, like an opaque
        // document's.
        Assert.Contains("(null)", harness.Diagnostics[0].Message);
    }

    [Fact]
    public async Task RemovingTheAllowlistSettlesTheMessagesHeldForTheClassification()
    {
        // The hold is active: the exact-origin allowlist does not allow the
        // withheld origin, and the document's classification is unknown, so
        // these messages wait in the queue. Removing the allowlist closes
        // delivery: the classification can no longer make delivery eligible,
        // so the held messages are settled or dropped at once, like the gate
        // refuses them, instead of stranding them until the page goes away.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.waiting");
        Task<JsonValue> heldCall = harness.Call("conformance.echo");
        harness.Emit("page.alsoWaiting");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        Assert.False(heldCall.IsCompleted);
        // The close settles the held queue in the order it kept: both events
        // are dropped and reported, and the call is refused with -32004.
        Assert.True(harness.RemoveDelivery());
        Assert.Single(harness.Sent);
        Assert.Equal(
            new[]
            {
                DiagnosticKind.DeliveryOriginNotAllowed,
                DiagnosticKind.DeliveryOriginNotAllowed,
                DiagnosticKind.DeliveryOriginNotAllowed,
            },
            harness.Kinds);
        Assert.Contains("the event page.waiting", harness.Diagnostics[0].Message);
        Assert.Contains("the request native-1", harness.Diagnostics[1].Message);
        Assert.Contains("the event page.alsoWaiting", harness.Diagnostics[2].Message);
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await heldCall);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // A message made after the close is refused like any closed
        // delivery's — the event is dropped, the call fails with -32004 at
        // once — and a classification that arrives late finds nothing to
        // flush.
        harness.Emit("page.after");
        Assert.Equal(4, harness.Kinds.Count);
        BridgeException later = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("conformance.echo"));
        Assert.Equal(ErrorCode.NotConnected, later.Code);
        Assert.Equal(5, harness.Kinds.Count);
        harness.Classify(false, "https://app.example/index.html");
        Assert.Single(harness.Sent);
        Assert.Equal(5, harness.Kinds.Count);
    }

    [Fact]
    public async Task AnAllowlistRestoredDuringTheRemovalDeliversTheRemainingHeldMessages()
    {
        // Removing the allowlist refuses the held messages one by one, and each
        // refusal runs the diagnostic callback. When that callback restores a
        // rule that allows the page, the remaining messages follow the rule
        // that stands now: they are delivered, in order, ahead of the event the
        // callback made, instead of being refused under the removed rule.
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.first");
        Task<JsonValue> heldCall = harness.Call("conformance.echo");
        harness.Emit("page.second");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        harness.OnReported = _ =>
        {
            harness.SetDelivery(AllowedOrigins.AnyOrigin);
            harness.Emit("page.duringCallback");
        };
        Assert.True(harness.RemoveDelivery());
        // Only the first message met the closed delivery.
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.first", harness.Diagnostics[0].Message);
        Assert.Equal(4, harness.Sent.Count);
        Assert.Equal("{\"id\":\"native-1\",\"method\":\"conformance.echo\"}", harness.Sent[1]);
        Assert.Equal("{\"event\":\"page.second\"}", harness.Sent[2]);
        Assert.Equal("{\"event\":\"page.duringCallback\"}", harness.Sent[3]);
        // The delivered call is settled by the page's answer.
        harness.Answer("native-1", "{\"ok\":true}");
        Assert.Equal("{\"ok\":true}", (await heldCall).ToJsonText());
    }

    [Fact]
    public async Task AnEmptyAllowlistRefusesAnUnclassifiedDocumentAtOnce()
    {
        // An explicitly empty allowlist is valid and allows no origin, so the
        // classification can never make delivery eligible under it: delivery
        // does not wait for the classification, like a closed one. The gate
        // refuses the messages at once instead of retaining them until a
        // response that may never arrive (issue #196, Orca Bot review
        // 5057349879).
        var harness = new Harness(delivery: false);
        harness.SetDelivery(AllowedOrigins.Origins());
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.before");
        // The hello of the unclassified document: the event queued before it
        // is refused by the hello's flush, not held — an empty allowlist
        // never holds the queue. No response callback runs.
        harness.ConnectFrom(null);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", harness.Sent[0]);
        Assert.Single(harness.Sent);
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.before", harness.Diagnostics[0].Message);
        // An event made after the hello is dropped and reported at once, not
        // retained with its serialized payload.
        harness.Emit("page.after");
        Assert.Single(harness.Sent);
        Assert.Equal(2, harness.Kinds.Count);
        Assert.Contains("the event page.after", harness.Diagnostics[1].Message);
        // A call is refused with -32004 at once: it is not left pending for
        // its timeout, nor for a classification that cannot make delivery
        // eligible under an allowlist that allows no origin.
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("conformance.echo"));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        Assert.Equal(3, harness.Kinds.Count);
        Assert.Contains("the request native-1", harness.Diagnostics[2].Message);
        // The refusals name the withheld origin as null, like an opaque
        // document's.
        Assert.Contains("(null)", harness.Diagnostics[0].Message);
        // A classification that arrives late finds nothing to flush: delivery
        // was never eligible under the empty allowlist.
        harness.Classify(false, "https://app.example/index.html");
        Assert.Single(harness.Sent);
        Assert.Equal(3, harness.Kinds.Count);
    }

    [Fact]
    public async Task ReplacingTheAllowlistWithAnEmptyOneSettlesTheMessagesHeldForTheClassification()
    {
        // The hold is active: the exact-origin allowlist does not allow the
        // withheld origin, and the document's classification is unknown, so
        // these messages wait in the queue. Replacing the allowlist with an
        // explicitly empty one — valid, and allowing no origin, so the
        // classification could never make delivery eligible under it — ends
        // the hold as well: the held messages are settled or dropped at once,
        // like the gate refuses them, instead of stranding them until a
        // response that may never arrive (issue #196, Orca Bot review
        // 5057349879).
        var harness = new Harness();
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.Emit("page.waiting");
        Task<JsonValue> heldCall = harness.Call("conformance.echo");
        harness.Emit("page.alsoWaiting");
        harness.ConnectFrom(null);
        // The wait holds: exact origins are not allowed the withheld origin.
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        Assert.False(heldCall.IsCompleted);
        // The replacement settles the held queue in the order it kept: both
        // events are dropped and reported, and the call is refused with
        // -32004. No response callback runs.
        harness.SetDelivery(AllowedOrigins.Origins());
        Assert.Single(harness.Sent);
        Assert.Equal(
            new[]
            {
                DiagnosticKind.DeliveryOriginNotAllowed,
                DiagnosticKind.DeliveryOriginNotAllowed,
                DiagnosticKind.DeliveryOriginNotAllowed,
            },
            harness.Kinds);
        Assert.Contains("the event page.waiting", harness.Diagnostics[0].Message);
        Assert.Contains("the request native-1", harness.Diagnostics[1].Message);
        Assert.Contains("the event page.alsoWaiting", harness.Diagnostics[2].Message);
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await heldCall);
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // A message made after the replacement is refused like any closed
        // delivery's — the event is dropped, the call fails with -32004 at
        // once — and a classification that arrives late finds nothing to
        // flush.
        harness.Emit("page.after");
        Assert.Equal(4, harness.Kinds.Count);
        BridgeException later = await Assert.ThrowsAsync<BridgeException>(
            async () => await harness.Call("conformance.echo"));
        Assert.Equal(ErrorCode.NotConnected, later.Code);
        Assert.Equal(5, harness.Kinds.Count);
        harness.Classify(false, "https://app.example/index.html");
        Assert.Single(harness.Sent);
        Assert.Equal(5, harness.Kinds.Count);
    }

    [Fact]
    public void ARequestIsNotAuthorizedByItsOriginWhileTheClassificationIsUnknown()
    {
        // While the document's classification is unknown (issue #196), its
        // requests are not authorized by their URL's origin: the previous
        // document's classification cannot authorize them, and their own
        // origin is not known yet. The delayed response then classifies the
        // document, and its origin authorizes the module like any other.
        var harness = new Harness();
        harness.Core.Register("conformance.echo", _ => Task.FromResult<object?>(new { ok = true }));
        harness.Core.PageStarted();
        harness.Classify(null);
        harness.ConnectFrom(null);
        const string request = "{\"id\":\"js-1\",\"method\":\"conformance.echo\"}";
        // The request carries its URL as the source, but the origin is
        // withheld: -32000, reported as an opaque origin's.
        harness.ReceiveFrom(request, "https://app.example/index.html");
        Assert.Contains("\"code\":-32000", harness.Sent[1]);
        Assert.Contains("Origin not allowed: null", harness.Sent[1]);
        Assert.Equal(new[] { DiagnosticKind.OriginNotAllowed }, harness.Kinds);
        // The delayed response classifies the document as plain: the same
        // request is served now.
        harness.Classify(false, "https://app.example/index.html");
        harness.ReceiveFrom(request, "https://app.example/index.html");
        Assert.Contains("\"result\":{\"ok\":true}", harness.Sent[2]);
        Assert.Single(harness.Kinds);
    }

    /// <summary>A diagnostics hook that forwards every diagnostic to the page,
    /// with an event and a call, as an app with a diagnostics panel in its web
    /// UI may. It stops forwarding after <paramref name="limit"/> reports, so a
    /// hook that reentered without end still lets the test finish.</summary>
    private static List<Task<JsonValue>> ForwardDiagnostics(Harness harness, int limit = 10)
    {
        var calls = new List<Task<JsonValue>>();
        harness.OnReported = _ =>
        {
            if (harness.Diagnostics.Count > limit) return;
            harness.Emit("diagnostics.reported");
            calls.Add(harness.Call("diagnostics.log", timeout: TimeSpan.Zero));
        };
        return calls;
    }

    [Fact]
    public async Task ARefusalReportDoesNotReenterOnTheImmediatePath()
    {
        var harness = new Harness();
        harness.ConnectFrom("https://evil.example/index.html");
        List<Task<JsonValue>> calls = ForwardDiagnostics(harness);
        harness.Emit("page.changed");
        // The original refusal is reported once; the hook's own event and call
        // are refused too, without another report, and the send returns.
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.changed", harness.Diagnostics[0].Message);
        Assert.Single(harness.Sent);
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await Assert.Single(calls));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // The guard ends with the report: a later refusal is reported again.
        harness.OnReported = null;
        harness.Emit("page.later");
        Assert.Equal(2, harness.Kinds.Count);
    }

    [Fact]
    public async Task ARefusalReportDoesNotKeepTheDrainRunning()
    {
        var harness = new Harness();
        harness.Emit("page.changed");
        List<Task<JsonValue>> calls = ForwardDiagnostics(harness);
        harness.ConnectFrom("https://evil.example/index.html");
        // The queued event's refusal is reported once. The hook's event and
        // call join the next batch of the drain and are refused there without
        // another report, so the drain returns.
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
        Assert.Contains("the event page.changed", harness.Diagnostics[0].Message);
        Assert.StartsWith("{\"id\":\"js-hello\",\"result\":", Assert.Single(harness.Sent));
        BridgeException error = await Assert.ThrowsAsync<BridgeException>(async () => await Assert.Single(calls));
        Assert.Equal(ErrorCode.NotConnected, error.Code);
        // Messages made after the drain are reported as usual.
        harness.OnReported = null;
        harness.Emit("page.later");
        Assert.Equal(2, harness.Kinds.Count);
    }
}
