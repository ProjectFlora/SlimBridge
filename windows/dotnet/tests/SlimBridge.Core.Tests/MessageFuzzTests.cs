using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>
/// Fuzzes the inbound path with malformed messages (docs/threat-model.md,
/// "Fuzzing"): the spec's example messages, mutated by a seeded generator, so
/// a run is deterministic and a failure names the input that caused it.
/// <c>SLIMBRIDGE_FUZZ_ITERATIONS</c> sets the number of inputs of each test,
/// and <c>SLIMBRIDGE_FUZZ_SEED</c> the seed.
/// </summary>
public class MessageFuzzTests
{
    private static readonly int Iterations = Setting("SLIMBRIDGE_FUZZ_ITERATIONS", 20_000);
    private static readonly int Seed = Setting("SLIMBRIDGE_FUZZ_SEED", 57);

    private static int Setting(string name, int fallback) =>
        int.TryParse(Environment.GetEnvironmentVariable(name), NumberStyles.None, CultureInfo.InvariantCulture, out int value)
            ? value
            : fallback;

    /// <summary>Texts that parsers and validators commonly get wrong.</summary>
    private static readonly string[] Tokens =
    {
        "{", "}", "[", "]", ":", ",", "\"", "\\", "\\u", "\\ud800", "\\udc00", "\\u0000", "\0", "\n", "\u2028", "\ufeff",
        "\ud800", "\udc00", "😀", "null", "true", "false", "-", "-0", "01", "1.", "1e", "1e999999999", "1e-999999999",
        new string('9', 400), "\"id\":\"js-1\",", "\"id\":1,", "\"method\":\"device.echo\",",
        "\"method\":\"slimbridge.hello\",", "\"method\":\"slimbridge.ready\",", "\"event\":\"slimbridge.ready\",",
        "\"event\":\"a.b\",", "\"params\":[],", "\"params\":{},", "\"result\":null,",
        "\"error\":{\"code\":1,\"message\":\"\"},", "\"versions\":[1]", "\"__proto__\":{},",
        new string('[', 600), string.Concat(Enumerable.Repeat("{\"a\":", 600)),
    };

    /// <summary>Texts for the origin parser.</summary>
    private static readonly string[] OriginCorpus =
    {
        "https://app.example", "https://app.example:8443/", "http://127.0.0.1:80", "http://0x7f.1", "app://Local/",
        "https://[2001:db8::1]:443", "https://[::ffff:192.0.2.1]", "https://user:pass@app.example/a?b#c", "null",
        "data:text/html,a", "blob:https://app.example/1",
    };

    private static readonly string[] OriginTokens =
    {
        ":", "/", "//", "://", "@", "?", "#", "\\", "[", "]", ".", "..", "::", "%", "%00", "\0", " ", "0", "0x", "256",
        "65536", ":0", "*", "é", "\u3002", "\ud800", "https", "file",
    };

    /// <summary>The mutated texts of a corpus, the same for the same seed.</summary>
    private sealed class Inputs(int seed, IReadOnlyList<string> corpus, IReadOnlyList<string> tokens)
    {
        private readonly Random _random = new(seed);

        public string Next()
        {
            string text = Pick(corpus);
            for (int count = _random.Next(4); count >= 0; count--)
            {
                int start = _random.Next(text.Length + 1);
                int end = Math.Min(text.Length, start + _random.Next(12));
                string other = Pick(corpus);
                text = _random.Next(5) switch
                {
                    0 => text[..start] + text[end..],
                    1 => text[..start] + Pick(tokens) + text[start..],
                    2 => text[..start] + Pick(tokens) + text[end..],
                    3 => text[..end] + text[start..],
                    _ => text[..start] + other[_random.Next(other.Length + 1)..],
                };
            }
            return text;
        }

        private string Pick(IReadOnlyList<string> values) => values[_random.Next(values.Count)];
    }

    private static Inputs Messages(int seed, [CallerFilePath] string sourcePath = "")
    {
        DirectoryInfo? root = new FileInfo(sourcePath).Directory;
        while (root is not null && !Directory.Exists(Path.Combine(root.FullName, "spec", "examples"))) root = root.Parent;
        Assert.NotNull(root);
        List<string> corpus = new();
        foreach (string folder in new[] { "valid", "invalid", "handshake/valid", "handshake/invalid" })
        {
            corpus.AddRange(Directory.GetFiles(Path.Combine(root.FullName, "spec", "examples", folder), "*.json")
                .Order(StringComparer.Ordinal)
                .Select(file => File.ReadAllText(file).Trim()));
        }
        Assert.NotEmpty(corpus);
        // Requests that reach a handler.
        corpus.Add("{\"id\":\"js-1\",\"method\":\"device.echo\",\"params\":{\"a\":[1,{\"b\":\"c\"}],\"d\":null}}");
        corpus.Add("{\"id\":\"js-2\",\"method\":\"device.fail\"}");
        return new Inputs(seed, corpus, Tokens);
    }

    /// <summary>The input, for a failure message.</summary>
    private static string Where(int index, string text) => $"input {index}: {JsonWriter.Quoted(text)}";

    /// <summary>The members written in the valid JSON <paramref name="text"/>: its colons outside strings.</summary>
    private static int CountWrittenMembers(string text)
    {
        int count = 0;
        bool inString = false;
        for (int i = 0; i < text.Length; i++)
        {
            if (inString && text[i] == '\\') i++;
            else if (text[i] == '"') inString = !inString;
            else if (!inString && text[i] == ':') count++;
        }
        return count;
    }

    private static int CountMembers(JsonValue value) => value switch
    {
        JsonObject members => members.Count + members.Values.Sum(CountMembers),
        JsonArray elements => elements.Sum(CountMembers),
        _ => 0,
    };

    /// <summary>What <c>System.Text.Json</c> says about a text.</summary>
    private enum Expected
    {
        Accepted,
        Syntax,
        DuplicateMember,

        /// <summary>Valid JSON with a member name it cannot decode: an escaped lone surrogate.</summary>
        UnreadableName,
    }

    private static Expected Classify(string text)
    {
        try
        {
            using JsonDocument document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 100_000 });
            return HasDuplicateMember(document.RootElement) ? Expected.DuplicateMember : Expected.Accepted;
        }
        catch (JsonException)
        {
            return Expected.Syntax;
        }
        catch (InvalidOperationException)
        {
            return Expected.UnreadableName;
        }
    }

    /// <summary>
    /// Whether an object in <paramref name="element"/>, at any depth, has two
    /// members with the same decoded name. Reads every name, so it throws
    /// <see cref="InvalidOperationException"/> if any of them has no text.
    /// </summary>
    private static bool HasDuplicateMember(JsonElement element)
    {
        bool found = false;
        if (element.ValueKind == JsonValueKind.Object)
        {
            HashSet<string> names = new(StringComparer.Ordinal);
            foreach (JsonProperty member in element.EnumerateObject())
            {
                found |= !names.Add(member.Name);
                found |= HasDuplicateMember(member.Value);
            }
        }
        else if (element.ValueKind == JsonValueKind.Array)
        {
            foreach (JsonElement item in element.EnumerateArray()) found |= HasDuplicateMember(item);
        }
        return found;
    }

    [Fact]
    public void TheParserAcceptsWhatSystemTextJsonAcceptsExceptDuplicateMembers()
    {
        Inputs inputs = Messages(Seed);
        int accepted = 0, syntax = 0, duplicate = 0, tooDeep = 0;
        for (int i = 0; i < Iterations; i++)
        {
            string text = inputs.Next();
            string where = Where(i, text);
            JsonParseException.Reason? problem = null;
            JsonValue? value = null;
            try
            {
                value = JsonParser.Parse(text);
            }
            catch (JsonParseException error)
            {
                problem = error.Kind;
            }
            switch (problem)
            {
                case null:
                    accepted++;
                    Assert.True(CountMembers(value!) == CountWrittenMembers(text), where);
                    Assert.True(JsonParser.Parse(value!.ToJsonText()).Equals(value), where);
                    break;
                case JsonParseException.Reason.Syntax: syntax++; break;
                case JsonParseException.Reason.DuplicateMember: duplicate++; break;
                case JsonParseException.Reason.TooDeep: tooDeep++; break;
            }
            // Too deep is found before the rest of the text is read, and a
            // raw lone surrogate has no UTF-8 form for System.Text.Json.
            if (problem == JsonParseException.Reason.TooDeep || HasLoneSurrogate(text)) continue;
            switch (Classify(text))
            {
                case Expected.Accepted: Assert.True(problem is null, where); break;
                case Expected.Syntax: Assert.True(problem == JsonParseException.Reason.Syntax, where); break;
                case Expected.DuplicateMember: Assert.True(problem == JsonParseException.Reason.DuplicateMember, where); break;
                case Expected.UnreadableName: Assert.True(problem != JsonParseException.Reason.Syntax, where); break;
            }
        }
        // The inputs reach every outcome, so the comparison above means something.
        Assert.All(new[] { accepted, syntax, duplicate, tooDeep }, count => Assert.True(count > 0));
    }

    private static bool HasLoneSurrogate(string text)
    {
        for (int i = 0; i < text.Length; i++)
        {
            if (!char.IsSurrogate(text[i])) continue;
            if (i + 1 >= text.Length || !char.IsSurrogatePair(text[i], text[i + 1])) return true;
            i++;
        }
        return false;
    }

    [Fact]
    public void TheCoreSurvivesMalformedMessagesAndAnswersOnlyRequests()
    {
        Inputs inputs = Messages(Seed + 1);
        List<string> sent = new();
        int echoed = 0, failed = 0;
        var core = new BridgeCore(ProtocolRules.MinimumMaxMessageSize, null, action => action());
        core.SetAllowedOrigins("device", AllowedOrigins.Origins("https://app.example"));
        core.Register("device.echo", parameters =>
        {
            echoed++;
            return Task.FromResult<object?>(parameters);
        });
        core.Register("device.fail", _ =>
        {
            failed++;
            throw new InvalidOperationException("secret detail");
        });
        void Receive(string text, string origin) => core.Receive(text, origin + "/index.html", Send);
        void Send(string text)
        {
            // Every hello result is followed by a ping (spec section 13.4).
            if (!text.StartsWith("{\"id\":\"native-ping-", StringComparison.Ordinal)) sent.Add(text);
        }
        Receive("{\"id\":\"js-0\",\"method\":\"slimbridge.hello\",\"params\":{\"versions\":[1]}}", "https://app.example");
        Assert.Single(sent);

        for (int i = 0; i < Iterations; i++)
        {
            string text = inputs.Next();
            string where = Where(i, text);

            // An origin that is not allowed never reaches a handler.
            int before = echoed + failed;
            sent.Clear();
            Receive(text, "https://other.example");
            Assert.True(echoed + failed == before, where);
            CheckAnswers(text, sent, where);

            sent.Clear();
            Receive(text, "https://app.example");
            CheckAnswers(text, sent, where);
        }
        // The inputs reach both handlers, so the check above means something.
        Assert.True(echoed > 0);
        Assert.True(failed > 0);

        sent.Clear();
        Receive("{\"id\":\"probe\",\"method\":\"device.echo\",\"params\":{\"alive\":true}}", "https://app.example");
        Assert.Equal("{\"id\":\"probe\",\"result\":{\"alive\":true}}", Assert.Single(sent));
    }

    /// <summary>At most one answer, to a request, with its ID, and without a handler's exception text.</summary>
    private static void CheckAnswers(string text, List<string> sent, string where)
    {
        Assert.True(sent.Count <= 1, where);
        if (sent.Count == 0) return;
        Assert.False(sent[0].Contains("secret detail"), where);
        JsonObject answer = Assert.IsType<JsonObject>(JsonParser.Parse(sent[0]));
        Assert.True(answer.Contains("result") != answer.Contains("error"), where);
        Assert.False(answer.Contains("method") || answer.Contains("event"), where);
        JsonObject request = Assert.IsType<JsonObject>(JsonParser.Parse(text));
        Assert.True(request.Contains("method") && request.Get("id")!.Equals(answer.Get("id")), where);
    }

    [Fact]
    public void AnOriginIsReadTheSameWayFromItsOwnText()
    {
        Inputs inputs = new(Seed + 2, OriginCorpus, OriginTokens);
        int accepted = 0;
        for (int i = 0; i < Iterations; i++)
        {
            string text = inputs.Next();
            foreach (WebOrigin? origin in new[] { WebOrigin.Parse(text), WebOrigin.FromDocumentUrl(text) })
            {
                if (origin is null) continue;
                accepted++;
                Assert.True(origin.Equals(WebOrigin.Parse(origin.ToString())), Where(i, text));
            }
        }
        Assert.True(accepted > 0);
    }
}
