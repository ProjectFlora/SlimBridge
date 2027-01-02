using System.Text;
using ProjectFlora.SlimBridge;
using Xunit;
using Xunit.Abstractions;

namespace SlimBridge.Core.Tests;

/// <summary>
/// Measures how long a flood of maximum-size messages keeps the owning thread
/// busy (#330): 100 messages of each shape of #316, from an origin that is not
/// allowed, parsed on that thread (as before #330) and on the parse worker.
///
/// Set <c>SLIMBRIDGE_FLOOD_BENCH=1</c> to run it. It prints the numbers and
/// asserts nothing about time. The results are in docs/threat-model.md
/// ("Message flooding").
/// </summary>
public class MessageFloodBenchTests
{
    private const int Limit = ProtocolRules.MinimumMaxMessageSize;
    private const int FloodCount = 100;
    private const int WarmUp = 10;

    private readonly ITestOutputHelper _output;

    public MessageFloodBenchTests(ITestOutputHelper output) => _output = output;

    [Fact]
    public async Task OwningThreadTimeOfAFlood()
    {
        if (Environment.GetEnvironmentVariable("SLIMBRIDGE_FLOOD_BENCH") != "1") return;
        foreach ((string name, Func<int, string> message) in Shapes())
        {
            await Measure(name, message, onWorker: false);
            await Measure(name, message, onWorker: true);
        }
    }

    private async Task Measure(string name, Func<int, string> message, bool onWorker)
    {
        using var owner = new OwnerThread();
        var worker = new SerialWorker();
        int answers = 0;
        TaskCompletionSource done = new();
        int expected = 0;
        BridgeCore core = new(Limit, null, owner.Post, onWorker ? worker.Run : null)
        {
            // Nothing is dropped: every message of the flood is parsed.
            BacklogSizeLimit = long.MaxValue,
        };

        async Task Flood(IEnumerable<string> messages, int count)
        {
            answers = 0;
            expected = count;
            done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            foreach (string text in messages) owner.Post(() => core.Receive(text, "https://untrusted.example/", Send));
            await done.Task;
            await owner.Run(() => { });
        }

        void Send(string text)
        {
            if (++answers == expected) done.SetResult();
        }

        // The hello result and the ping.
        await Flood(["{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}"], 2);
        string[] warmUp = Enumerable.Range(0, WarmUp).Select(message).ToArray();
        string[] flood = Enumerable.Range(WarmUp, FloodCount).Select(message).ToArray();
        Assert.All(flood, text => Assert.InRange(Encoding.UTF8.GetByteCount(text), Limit - 200, Limit));
        await Flood(warmUp, WarmUp);
        await owner.Run(owner.Reset);
        long start = System.Diagnostics.Stopwatch.GetTimestamp();
        await Flood(flood, FloodCount);
        TimeSpan total = System.Diagnostics.Stopwatch.GetElapsedTime(start);
        _output.WriteLine(FormattableString.Invariant(
            $"[flood-bench] {name}, parsed {(onWorker ? "on the worker" : "in place")}: owning thread busy {owner.Busy.TotalMilliseconds:F1} ms in total, {owner.Longest.TotalMilliseconds:F2} ms at most at a time; flood handled in {total.TotalMilliseconds:F0} ms"));
    }

    /// <summary>The three shapes of #316, each at or just under the size limit.</summary>
    private static IEnumerable<(string Name, Func<int, string> Message)> Shapes()
    {
        yield return ("one long string", id => Fill(id, "{\"s\":\"", "\"}", "", _ => "a"));
        yield return ("list of small objects", id => Fill(id, "{\"items\":[", "]}", ",",
            i => $"{{\"name\":\"item-{i:D5}\",\"value\":{100_000 + i},\"active\":true}}"));
        yield return ("one object with many members", id => Fill(id, "{", "}", ",",
            i => $"\"m{i:D5}\":\"{new string('v', 90)}\""));
    }

    private static string Fill(int id, string open, string close, string separator, Func<int, string> item)
    {
        var text = new StringBuilder($"{{\"id\":\"flood-{id}\",\"method\":\"math.add\",\"params\":{open}");
        int room = Limit - close.Length - 1;
        for (int i = 0; ; i++)
        {
            string next = (i == 0 ? "" : separator) + item(i);
            if (text.Length + next.Length > room) break;
            text.Append(next);
        }
        return text.Append(close).Append('}').ToString();
    }
}
