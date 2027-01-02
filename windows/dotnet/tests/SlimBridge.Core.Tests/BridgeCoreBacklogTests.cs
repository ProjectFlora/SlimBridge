using System.Collections.Concurrent;
using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>
/// The messages that wait to be parsed and applied (spec section 10.2, #330):
/// their bound, their order, and what happens to them when the page goes away.
/// </summary>
public class BridgeCoreBacklogTests
{
    private const string PageUrl = "https://app.example/index.html";
    private const string Hello = "{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}";
    private const string HelloResult = "{\"id\":\"js-0\",\"result\":{\"version\":1}}";
    private const string Ready = "{\"event\":\"slimbridge.ready\"}";

    /// <summary>A core whose parse worker and owning thread run only when the test says so.</summary>
    private sealed class Harness
    {
        public BridgeCore Core { get; }

        /// <summary>Everything except the pings of the connection check.</summary>
        public List<string> Sent { get; } = new();
        public List<string> Pings { get; } = new();
        public List<DiagnosticKind> Kinds { get; } = new();
        public Queue<Action> Worker { get; } = new();
        public Queue<Action> Owner { get; } = new();

        public Harness()
        {
            Core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, d => Kinds.Add(d.Kind), Owner.Enqueue, Worker.Enqueue);
            Core.SetAllowedOrigins("device", AllowedOrigins.Origins("https://app.example"));
            Core.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"), Sent.Add);
            Core.Register("device.echo", parameters => Task.FromResult<object?>(parameters));
        }

        public void Receive(string text) => Core.Receive(text, PageUrl, Send);

        private void Send(string text) => (IsPing(text) ? Pings : Sent).Add(text);

        public void Parse()
        {
            while (Worker.TryDequeue(out Action? action)) action();
        }

        public void Apply()
        {
            while (Owner.TryDequeue(out Action? action)) action();
        }

        public void Run()
        {
            Parse();
            Apply();
        }

        public void Connect()
        {
            Receive(Hello);
            Run();
            Assert.Equal(new[] { HelloResult }, Sent);
            Assert.Equal(new[] { "{\"id\":\"native-ping-1\",\"method\":\"slimbridge.ping\"}" }, Pings);
            Receive("{\"id\":\"native-ping-1\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
            Run();
            Assert.True(Core.IsPageConfirmed);
            Sent.Clear();
        }
    }

    private static bool IsPing(string text) => text.Contains("slimbridge.ping", StringComparison.Ordinal);

    private static string Request(int id) => $"{{\"id\":\"js-{id}\",\"method\":\"device.none\"}}";

    private static string NotFound(int id) =>
        $"{{\"id\":\"js-{id}\",\"error\":{{\"code\":-32601,\"message\":\"Method not found: device.none\"}}}}";

    [Fact]
    public void DropsTheIncomingMessageWhenTheBacklogIsFull()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Core.BacklogSizeLimit = 2 * Request(1).Length;
        for (int id = 1; id <= 3; id++) harness.Receive(Request(id));
        Assert.Equal(new[] { DiagnosticKind.ParseQueueFull }, harness.Kinds);
        harness.Run();
        Assert.Equal(new[] { NotFound(1), NotFound(2) }, harness.Sent);
        Assert.Equal(0, harness.Core.BacklogBytes);
        // There is room again.
        harness.Receive(Request(4));
        harness.Run();
        Assert.Equal(NotFound(4), harness.Sent[^1]);
    }

    [Fact]
    public void BoundsTheNumberOfMessagesToo()
    {
        var harness = new Harness();
        harness.Core.BacklogCountLimit = 2;
        // An empty message has no size, but takes memory while it waits.
        for (int i = 0; i < 3; i++) harness.Receive("");
        Assert.Equal(new[] { DiagnosticKind.ParseQueueFull }, harness.Kinds);
        harness.Run();
        Assert.Equal(new[] { DiagnosticKind.ParseQueueFull, DiagnosticKind.ParseError, DiagnosticKind.ParseError }, harness.Kinds);
    }

    [Fact]
    public void CountsParsedMessagesWhileTheOwningThreadIsBlocked()
    {
        var harness = new Harness();
        harness.Connect();
        harness.Core.BacklogSizeLimit = 2 * Request(1).Length;
        harness.Receive(Request(1));
        harness.Receive(Request(2));
        // Parsed, but the owning thread is busy and applies nothing.
        harness.Parse();
        Assert.Equal(2 * Request(1).Length, harness.Core.BacklogBytes);
        harness.Receive(Request(3));
        Assert.Equal(new[] { DiagnosticKind.ParseQueueFull }, harness.Kinds);
        harness.Run();
        Assert.Equal(new[] { NotFound(1), NotFound(2) }, harness.Sent);
    }

    [Fact]
    public void AMessageCountsUntilItIsApplied()
    {
        var owner = new Queue<Action>();
        var kinds = new List<DiagnosticKind>();
        BridgeCore? core = null;
        core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, d =>
        {
            kinds.Add(d.Kind);
            // The callback runs a nested loop, in which a message arrives.
            if (kinds.Count == 1) core!.Receive("[]", PageUrl, _ => { });
        }, owner.Enqueue)
        { BacklogCountLimit = 1 };
        core.Receive("{", PageUrl, _ => { });
        while (owner.TryDequeue(out Action? action)) action();
        Assert.Equal(new[] { DiagnosticKind.ParseError, DiagnosticKind.ParseQueueFull }, kinds);
        Assert.Equal(0, core.BacklogBytes);
    }

    [Fact]
    public void AMessageAtTheSizeLimitFitsInAnEmptyBacklog()
    {
        const int Limit = 20 * 1024 * 1024;
        var kinds = new List<DiagnosticKind>();
        var core = new BridgeCore(Limit, d => kinds.Add(d.Kind), action => action());
        core.Receive("\"" + new string('a', Limit - 2) + "\"", PageUrl, _ => { });
        Assert.Equal(new[] { DiagnosticKind.NotAnObject }, kinds);
    }

    [Fact]
    public async Task HandlesRequestsEventsAndResponsesInOrder()
    {
        var harness = new Harness();
        harness.Connect();
        Task<JsonValue> call = harness.Core.CallAsync("page.get", null, TimeSpan.Zero, default, harness.Sent.Add);
        harness.Sent.Clear();
        harness.Receive(Request(1));
        harness.Receive("{\"event\":\"bad\"}");
        harness.Receive("{\"id\":\"native-1\",\"result\":7}");
        harness.Receive("{");
        harness.Receive(Request(2));
        harness.Parse();
        Assert.Empty(harness.Sent);
        Assert.Empty(harness.Kinds);
        Assert.False(call.IsCompleted);
        harness.Owner.Dequeue()();
        Assert.Equal(new[] { NotFound(1) }, harness.Sent);
        harness.Owner.Dequeue()();
        Assert.Equal(new[] { DiagnosticKind.InvalidMessage }, harness.Kinds);
        harness.Owner.Dequeue()();
        Assert.Equal("7", (await call).ToJsonText());
        harness.Apply();
        Assert.Equal(new[] { DiagnosticKind.InvalidMessage, DiagnosticKind.ParseError }, harness.Kinds);
        Assert.Equal(new[] { NotFound(1), NotFound(2) }, harness.Sent);
    }

    [Fact]
    public void ReadyWaitsForTheMessagesReceivedBeforeIt()
    {
        var harness = new Harness();
        harness.Receive(Hello);
        harness.Core.SendReady(harness.Sent.Add);
        harness.Core.SendReady(harness.Sent.Add);
        Assert.Empty(harness.Sent);
        harness.Run();
        Assert.Equal(new[] { HelloResult, Ready }, harness.Sent);
        // Nothing waits: it goes out at once.
        harness.Core.SendReady(harness.Sent.Add);
        Assert.Equal(new[] { HelloResult, Ready, Ready }, harness.Sent);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void APageChangeDiscardsTheMessagesOfThePageThatIsGone(bool parsed)
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive(Request(1));
        harness.Core.SendReady(harness.Sent.Add);
        if (parsed) harness.Parse();
        harness.Core.PageStarted();
        Assert.Equal(0, harness.Core.BacklogBytes);
        harness.Receive(Hello);
        harness.Run();
        Assert.Equal(new[] { HelloResult }, harness.Sent);
        Assert.Equal(0, harness.Core.BacklogBytes);
        Assert.Empty(harness.Kinds);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void ADetachDiscardsTheWaitingMessages(bool parsed)
    {
        var harness = new Harness();
        harness.Connect();
        harness.Receive(Request(1));
        harness.Receive("{");
        if (parsed) harness.Parse();
        harness.Core.Detach();
        harness.Run();
        Assert.Empty(harness.Sent);
        Assert.Empty(harness.Kinds);
    }

    /// <summary>
    /// The DevTools Protocol can report an opaque origin while messages of the
    /// document wait: they are not judged by the URL they arrived with.
    /// </summary>
    [Fact]
    public void AMessageThatWaitsWhenItsDocumentIsReportedSandboxedHasNoOrigin()
    {
        var harness = new Harness();
        harness.Receive(Hello);
        harness.Receive("{\"id\":\"js-1\",\"method\":\"device.echo\"}");
        harness.Core.DocumentClassification(true, null, harness.Sent.Add);
        harness.Run();
        Assert.Equal(
            new[] { HelloResult, "{\"id\":\"js-1\",\"error\":{\"code\":-32000,\"message\":\"Origin not allowed: null\"}}" },
            harness.Sent);
        harness.Core.Emit("network.changed", null, harness.Sent.Add);
        Assert.Equal(2, harness.Sent.Count);
        Assert.Equal(new[] { DiagnosticKind.OriginNotAllowed, DiagnosticKind.DeliveryOriginNotAllowed }, harness.Kinds);
    }

    [Fact]
    public async Task TheWorkerParsesTheDeepestMessageOffTheOwningThreadAndInOrder()
    {
        using var owner = new OwnerThread();
        var worker = new SerialWorker();
        var sent = new List<string>();
        var parseThreads = new ConcurrentBag<int>();
        var done = new TaskCompletionSource();
        await owner.Run(() =>
        {
            var core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, null, owner.Post, action => worker.Run(() =>
            {
                parseThreads.Add(Environment.CurrentManagedThreadId);
                action();
            }));
            void Send(string text)
            {
                Assert.Equal(owner.Id, Environment.CurrentManagedThreadId);
                if (IsPing(text)) return;
                sent.Add(text);
                if (sent.Count == 202) done.SetResult();
            }
            core.Receive(Hello, PageUrl, Send);
            for (int id = 1; id <= 200; id++) core.Receive(Request(id), PageUrl, Send);
            // The message object is the first of the 512 levels.
            string nested = new string('[', 510) + new string(']', 510);
            core.Receive($"{{\"id\":\"deep\",\"method\":\"device.none\",\"params\":{{\"a\":{nested}}}}}", PageUrl, Send);
        });
        await done.Task.WaitAsync(TimeSpan.FromSeconds(30));
        Assert.Equal(HelloResult, sent[0]);
        for (int id = 1; id <= 200; id++) Assert.StartsWith($"{{\"id\":\"js-{id}\",", sent[id]);
        Assert.StartsWith("{\"id\":\"deep\",\"error\":{\"code\":-32000,", sent[201]);
        Assert.DoesNotContain(owner.Id, parseThreads);
    }
}

/// <summary>A thread that runs the actions posted to it in order, as a UI thread does, and times them.</summary>
internal sealed class OwnerThread : IDisposable
{
    private readonly BlockingCollection<Action> _actions = new();
    private readonly Thread _thread;

    public OwnerThread()
    {
        _thread = new Thread(() =>
        {
            foreach (Action action in _actions.GetConsumingEnumerable())
            {
                long start = System.Diagnostics.Stopwatch.GetTimestamp();
                action();
                TimeSpan time = System.Diagnostics.Stopwatch.GetElapsedTime(start);
                Busy += time;
                if (time > Longest) Longest = time;
            }
        })
        { IsBackground = true };
        _thread.Start();
    }

    public int Id => _thread.ManagedThreadId;

    /// <summary>The longest single action since <see cref="Reset"/>.</summary>
    public TimeSpan Longest { get; private set; }

    /// <summary>The total time of the actions since <see cref="Reset"/>.</summary>
    public TimeSpan Busy { get; private set; }

    public void Reset() => Longest = Busy = TimeSpan.Zero;

    public void Post(Action action) => _actions.Add(action);

    public Task Run(Action action)
    {
        var done = new TaskCompletionSource();
        Post(() =>
        {
            try
            {
                action();
                done.SetResult();
            }
            catch (Exception error)
            {
                done.SetException(error);
            }
        });
        return done.Task;
    }

    public void Dispose() => _actions.CompleteAdding();
}
