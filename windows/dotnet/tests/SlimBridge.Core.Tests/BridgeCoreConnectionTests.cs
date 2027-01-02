using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>
/// The connection check (spec section 13.4, #347): the app's calls and events
/// go out only to a page that showed it is connected.
/// </summary>
public class BridgeCoreConnectionTests
{
    private const string Origin = "https://app.example";
    private const string PageUrl = Origin + "/index.html";
    private const string Ready = "{\"event\":\"slimbridge.ready\"}";

    private static string Hello(string id, int version = 1) =>
        $"{{\"id\":\"{id}\",\"method\":\"slimbridge.hello\",\"params\":{{\"versions\":[{version}]}}}}";

    private static string HelloResult(string id) => $"{{\"id\":\"{id}\",\"result\":{{\"version\":1}}}}";

    private static string Ping(int number) => $"{{\"id\":\"native-ping-{number}\",\"method\":\"slimbridge.ping\"}}";

    private static string Answer(int number, int code) =>
        $"{{\"id\":\"native-ping-{number}\",\"error\":{{\"code\":{code},\"message\":\"m\"}}}}";

    private static string Event(string name) => $"{{\"event\":\"{name}\"}}";

    private static string Request(int number) => $"{{\"id\":\"native-{number}\",\"method\":\"page.read\"}}";

    /// <summary>A core with one page. With <c>onWorker</c>, messages wait until <see cref="Run"/>.</summary>
    private sealed class Harness
    {
        private readonly Queue<Action> _worker = new();
        private readonly Queue<Action> _owner = new();
        private readonly List<string> _wire = new();

        public BridgeCore Core { get; }
        public List<DiagnosticKind> Kinds { get; } = new();
        public Action? OnReport { get; set; }

        /// <summary>Sending a text that contains it throws.</summary>
        public string? Fails { get; set; }

        public Harness(bool onWorker = false, bool delivery = true)
        {
            Core = new BridgeCore(
                ProtocolRules.MinimumMaxMessageSize,
                diagnostic =>
                {
                    Kinds.Add(diagnostic.Kind);
                    OnReport?.Invoke();
                },
                onWorker ? _owner.Enqueue : action => action(),
                onWorker ? _worker.Enqueue : null);
            if (delivery) Core.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(Origin), Send);
        }

        public void Send(string text)
        {
            _wire.Add(text);
            if (Fails != null && text.Contains(Fails, StringComparison.Ordinal))
                throw new InvalidOperationException("not delivered");
        }

        public void Receive(string text) => Core.Receive(text, PageUrl, Send);

        public void Run()
        {
            // A retry step adds a job of its own.
            while (_worker.Count + _owner.Count > 0)
            {
                while (_worker.TryDequeue(out Action? parse)) parse();
                while (_owner.TryDequeue(out Action? apply)) apply();
            }
        }

        public string[] TakeWire()
        {
            string[] texts = _wire.ToArray();
            _wire.Clear();
            return texts;
        }

        public void Emit(string name) => Core.Emit(name, null, Send);

        public Task<JsonValue> Call(TimeSpan timeout = default, CancellationToken token = default) =>
            Core.CallAsync("page.read", null, timeout, token, Send);
    }

    private static async Task<int> CodeOf(Task<JsonValue> call) =>
        (await Assert.ThrowsAsync<BridgeException>(() => call.WaitAsync(TimeSpan.FromSeconds(30)))).Code;

    // Holding and releasing the queue

    [Fact]
    public async Task HoldsMessagesUntilThePageAnswersThePing()
    {
        var harness = new Harness();
        harness.Emit("page.first");
        harness.Receive(Hello("js-1"));
        harness.Emit("page.second");
        Task<JsonValue> call = harness.Call();
        Assert.Equal(new[] { HelloResult("js-1"), Ping(1) }, harness.TakeWire());
        Assert.False(harness.Core.IsPageConfirmed);
        harness.Receive(Answer(1, -32601));
        Assert.Equal(new[] { Event("page.first"), Event("page.second"), Request(1) }, harness.TakeWire());
        Assert.Equal(0, harness.Core.QueuedBytes);
        harness.Receive("{\"id\":\"native-1\",\"result\":7}");
        Assert.Equal("7", (await call).ToJsonText());
        // From now on, messages go out at once.
        harness.Emit("page.third");
        Assert.Equal(new[] { Event("page.third") }, harness.TakeWire());
        Assert.Empty(harness.Kinds);
    }

    [Theory]
    [InlineData("{\"id\":\"native-ping-1\",\"error\":{\"code\":-32601,\"message\":\"m\"}}")]
    [InlineData("{\"id\":\"native-ping-1\",\"error\":{\"code\":-32603,\"message\":\"m\"}}")]
    [InlineData("{\"id\":\"native-ping-1\",\"result\":null}")]
    // No allowlist: this request is refused with -32000.
    [InlineData("{\"id\":\"js-2\",\"method\":\"device.read\"}")]
    [InlineData("{\"event\":\"page.opened\"}")]
    public void WhatConfirmsThePage(string text)
    {
        var harness = new Harness();
        harness.Emit("page.changed");
        harness.Receive(Hello("js-1"));
        harness.TakeWire();
        harness.Receive(text);
        // The queue goes out before the message is handled.
        Assert.Equal(Event("page.changed"), harness.TakeWire()[0]);
        Assert.True(harness.Core.IsPageConfirmed);
    }

    [Theory]
    [InlineData("{\"id\":\"js-2\",\"method\":\"slimbridge.other\"}")]
    [InlineData("{\"event\":\"slimbridge.other\"}")]
    [InlineData("{\"id\":\"native-ping-2\",\"result\":null}")]
    [InlineData("{\"id\":\"native-ping-1\"}")]
    public void WhatDoesNotConfirmThePage(string text)
    {
        var harness = new Harness();
        harness.Receive(Hello("js-1"));
        harness.Receive(text);
        Assert.False(harness.Core.IsPageConfirmed);
    }

    [Fact]
    public async Task ALaterHelloHoldsMessagesAgain()
    {
        var harness = new Harness();
        harness.Receive(Hello("js-1"));
        harness.Receive(Answer(1, -32601));
        Task<JsonValue> call = harness.Call();
        harness.TakeWire();
        // The page has a new copy of the JS side.
        harness.Receive(Hello("b-1"));
        harness.Emit("page.changed");
        Assert.Equal(new[] { HelloResult("b-1"), Ping(2) }, harness.TakeWire());
        // A call that was sent before still settles.
        harness.Receive("{\"id\":\"native-1\",\"result\":7}");
        Assert.Equal("7", (await call).ToJsonText());
        harness.Receive(Answer(2, -32601));
        Assert.Equal(new[] { Event("page.changed") }, harness.TakeWire());
        // A version mismatch changes nothing.
        harness.Receive(Hello("c-1", version: 2));
        Assert.True(harness.Core.IsPageConfirmed);
    }

    [Fact]
    public async Task WithoutAnAnswerCallsTimeOutAndTheRestSettlesWithThePage()
    {
        var harness = new Harness();
        harness.Receive(Hello("js-1"));
        harness.Emit("page.changed");
        Assert.Equal(ErrorCode.Timeout, await CodeOf(harness.Call(TimeSpan.FromMilliseconds(50))));
        Task<JsonValue> untimed = harness.Call();
        Assert.False(untimed.IsCompleted);
        Assert.Empty(harness.Kinds);
        harness.Core.PageStarted();
        Assert.Equal(ErrorCode.NotConnected, await CodeOf(untimed));
        Assert.Equal(new[] { DiagnosticKind.EventDropped }, harness.Kinds);
        // A late answer from the page that is gone confirms nothing.
        harness.Receive(Hello("js-1"));
        harness.Receive(Answer(1, -32601));
        Assert.False(harness.Core.IsPageConfirmed);
    }

    [Fact]
    public void TheQueueBoundAppliesDuringTheCheck()
    {
        var harness = new Harness();
        harness.Receive(Hello("js-1"));
        harness.Core.QueueSizeLimit = Event("page.changed").Length;
        harness.Emit("page.changed");
        Assert.Empty(harness.Kinds);
        harness.Emit("page.changed");
        Assert.Equal(new[] { DiagnosticKind.EventDropped }, harness.Kinds);
    }

    [Fact]
    public void ThePingIsNotSubjectToTheDeliveryAllowlist()
    {
        var harness = new Harness(delivery: false);
        harness.Emit("page.changed");
        harness.Receive(Hello("js-1"));
        Assert.Equal(new[] { HelloResult("js-1"), Ping(1) }, harness.TakeWire());
        harness.Receive(Answer(1, -32601));
        Assert.Empty(harness.TakeWire());
        Assert.Equal(new[] { DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void MessagesWaitForTheClassificationAndForTheConfirmation(bool confirmedFirst)
    {
        var harness = new Harness();
        harness.Core.DocumentClassification(null, null, harness.Send);
        harness.Receive(Hello("js-1"));
        harness.Emit("page.changed");
        // The ping does not wait for the classification.
        Assert.Equal(new[] { HelloResult("js-1"), Ping(1) }, harness.TakeWire());
        Action[] steps =
        {
            () => harness.Receive(Answer(1, -32601)),
            () => harness.Core.DocumentClassification(false, PageUrl, harness.Send),
        };
        steps[confirmedFirst ? 0 : 1]();
        Assert.Empty(harness.TakeWire());
        steps[confirmedFirst ? 1 : 0]();
        Assert.Equal(new[] { Event("page.changed") }, harness.TakeWire());
        Assert.Empty(harness.Kinds);
    }

    // Retries

    [Fact]
    public void ALostHelloResultIsRecovered()
    {
        var harness = new Harness();
        harness.Emit("page.changed");
        harness.Receive(Hello("js-1"));
        harness.TakeWire();
        harness.Receive(Answer(1, -32004));
        Assert.Equal(new[] { Ready, Ping(2) }, harness.TakeWire());
        // The page sends a new hello, and then answers the second ping.
        harness.Receive(Hello("js-2"));
        Assert.Equal(new[] { HelloResult("js-2"), Ping(3) }, harness.TakeWire());
        harness.Receive(Answer(2, -32004));
        Assert.Empty(harness.TakeWire());
        harness.Receive(Answer(3, -32601));
        Assert.Equal(new[] { Event("page.changed") }, harness.TakeWire());
        Assert.Empty(harness.Kinds);
    }

    [Fact]
    public void TheRetryWaitsForTheMessagesReceivedBeforeIt()
    {
        var harness = new Harness(onWorker: true);
        harness.Receive(Hello("js-1"));
        harness.Run();
        harness.TakeWire();
        string[]? sentBefore = null;
        harness.OnReport = () => sentBefore = harness.TakeWire();
        harness.Receive(Answer(1, -32004));
        harness.Receive("{\"event\":\"bad\"}");
        harness.Run();
        Assert.Equal(new[] { DiagnosticKind.InvalidMessage }, harness.Kinds);
        Assert.Empty(sentBefore!);
        Assert.Equal(new[] { Ready, Ping(2) }, harness.TakeWire());
    }

    [Fact]
    public void AHelloThatWaitsCancelsTheRetry()
    {
        var harness = new Harness(onWorker: true);
        harness.Receive(Hello("js-1"));
        harness.Run();
        harness.TakeWire();
        harness.Receive(Answer(1, -32004));
        harness.Receive(Hello("js-2"));
        harness.Run();
        Assert.Equal(new[] { HelloResult("js-2"), Ping(2) }, harness.TakeWire());
        // The retry that was off does not count: the new check has all three.
        for (int number = 2; number <= 4; number++)
        {
            harness.Receive(Answer(number, -32004));
            harness.Run();
            Assert.Equal(new[] { Ready, Ping(number + 1) }, harness.TakeWire());
        }
        harness.Receive(Answer(5, -32004));
        harness.Run();
        Assert.Empty(harness.TakeWire());
        Assert.True(harness.Core.HasCheckFailed);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void TheRetryAndAWaitingReadySignalAreMerged(bool readyFirst)
    {
        var harness = new Harness(onWorker: true);
        harness.Receive(Hello("js-1"));
        harness.Run();
        harness.TakeWire();
        harness.Receive(Answer(1, -32004));
        if (readyFirst)
        {
            harness.Core.SendReady(harness.Send);
        }
        else
        {
            // Asked for while the retry step waits.
            harness.Receive("{\"event\":\"bad\"}");
            harness.OnReport = () => harness.Core.SendReady(harness.Send);
        }
        harness.Run();
        Assert.Equal(new[] { Ready, Ping(2) }, harness.TakeWire());
    }

    [Fact]
    public async Task ThePageFailsAfterThreeRetries()
    {
        var harness = new Harness();
        harness.Emit("page.changed");
        Task<JsonValue> queued = harness.Call();
        harness.Receive(Hello("js-1"));
        for (int number = 1; number <= 3; number++)
        {
            harness.Receive(Answer(number, -32004));
            Assert.False(harness.Core.HasCheckFailed);
        }
        harness.TakeWire();
        harness.Receive(Answer(4, -32004));
        Assert.True(harness.Core.HasCheckFailed);
        Assert.Empty(harness.TakeWire());
        Assert.Equal(new[] { DiagnosticKind.EventDropped }, harness.Kinds);
        Assert.Equal(0, harness.Core.QueuedBytes);
        Assert.Equal(ErrorCode.NotConnected, await CodeOf(queued));
        // Nothing waits for this page any more.
        harness.Emit("page.changed");
        Assert.Equal(new[] { DiagnosticKind.EventDropped, DiagnosticKind.EventDropped }, harness.Kinds);
        Assert.Equal(ErrorCode.NotConnected, await CodeOf(harness.Call()));
        Assert.Equal(ErrorCode.Cancelled, await CodeOf(harness.Call(token: new CancellationToken(canceled: true))));
        // A hello starts a new check, but does not give the retries back.
        harness.Receive(Hello("js-2"));
        Assert.Equal(new[] { HelloResult("js-2"), Ping(5) }, harness.TakeWire());
        harness.Receive(Answer(5, -32004));
        Assert.True(harness.Core.HasCheckFailed);
        // A request from the page shows that it is connected after all.
        harness.Receive("{\"id\":\"js-3\",\"method\":\"device.read\"}");
        Assert.True(harness.Core.IsPageConfirmed);
    }

    [Fact]
    public void APingThatIsNotDeliveredFailsThePage()
    {
        var harness = new Harness { Fails = "slimbridge.ping" };
        harness.Emit("page.changed");
        harness.Receive(Hello("js-1"));
        Assert.True(harness.Core.HasCheckFailed);
        Assert.Equal(new[] { DiagnosticKind.DeliveryError, DiagnosticKind.EventDropped }, harness.Kinds);
        harness.TakeWire();
        harness.Receive(Event("page.opened"));
        harness.Emit("page.changed");
        Assert.Equal(new[] { Event("page.changed") }, harness.TakeWire());
    }

    [Fact]
    public void ADiagnosticsHookThatEmitsDoesNotRecurseOnAFailedPage()
    {
        var harness = new Harness { Fails = "slimbridge.ping" };
        harness.Receive(Hello("js-1"));
        // The bound makes a regression fail the test instead of the process.
        harness.OnReport = () =>
        {
            if (harness.Kinds.Count < 10) harness.Emit("diagnostics.reported");
        };
        harness.Emit("page.changed");
        Assert.Equal(new[] { DiagnosticKind.DeliveryError, DiagnosticKind.EventDropped }, harness.Kinds);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AHelloDuringAFlushLeavesTheRestInTheQueue(bool pingFails)
    {
        var harness = new Harness();
        harness.Emit("page.first");
        harness.Emit("page.second");
        Task<JsonValue> call = harness.Call();
        harness.Receive(Hello("js-1"));
        harness.TakeWire();
        // The delivery of the first event fails, and the callback runs a nested
        // loop, in which a hello arrives.
        harness.Fails = "page.first";
        harness.OnReport = () =>
        {
            harness.OnReport = null;
            if (pingFails) harness.Fails = "slimbridge.ping";
            harness.Receive(Hello("js-2"));
        };
        harness.Receive(Answer(1, -32601));
        Assert.Equal(new[] { Event("page.first"), HelloResult("js-2"), Ping(2) }, harness.TakeWire());
        if (pingFails)
        {
            Assert.Equal(
                new[] { DiagnosticKind.DeliveryError, DiagnosticKind.DeliveryError, DiagnosticKind.EventDropped },
                harness.Kinds);
            Assert.Equal(ErrorCode.NotConnected, await CodeOf(call));
        }
        else
        {
            harness.Receive(Answer(2, -32601));
            Assert.Equal(new[] { Event("page.second"), Request(1) }, harness.TakeWire());
        }
        Assert.Equal(0, harness.Core.QueuedBytes);
    }

    [Fact]
    public async Task APageThatGoesAwayDuringAFlushGetsNothingMore()
    {
        var harness = new Harness();
        harness.Emit("page.first");
        harness.Emit("page.second");
        Task<JsonValue> call = harness.Call();
        harness.Receive(Hello("js-1"));
        harness.TakeWire();
        harness.Fails = "page.first";
        harness.OnReport = () =>
        {
            harness.OnReport = null;
            harness.Core.PageStarted();
        };
        harness.Receive(Answer(1, -32601));
        Assert.Equal(new[] { Event("page.first") }, harness.TakeWire());
        Assert.Equal(new[] { DiagnosticKind.DeliveryError, DiagnosticKind.EventDropped }, harness.Kinds);
        Assert.Equal(ErrorCode.NotConnected, await CodeOf(call));
    }

    // Dropped messages

    [Fact]
    public void AMessageDroppedDuringTheCheckCausesOneNewPing()
    {
        var harness = new Harness(onWorker: true);
        harness.Receive(Hello("js-1"));
        harness.Run();
        harness.TakeWire();
        harness.Core.BacklogCountLimit = 1;
        harness.Receive("{");
        for (int i = 0; i < 2; i++) harness.Receive(Answer(1, -32601));
        Assert.Empty(harness.TakeWire());
        harness.Run();
        Assert.Equal(
            new[] { DiagnosticKind.ParseQueueFull, DiagnosticKind.ParseQueueFull, DiagnosticKind.ParseError },
            harness.Kinds);
        Assert.Equal(new[] { Ping(2) }, harness.TakeWire());
    }

    [Fact]
    public void ADroppedMessageCausesNoPingWhenARetryWaits()
    {
        var harness = new Harness(onWorker: true);
        harness.Receive(Hello("js-1"));
        harness.Run();
        harness.TakeWire();
        harness.Core.BacklogCountLimit = 1;
        harness.Receive(Answer(1, -32004));
        harness.Receive("{");
        harness.Run();
        Assert.Equal(new[] { Ready, Ping(2) }, harness.TakeWire());
    }
}
