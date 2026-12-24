using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;
using Xunit;

namespace SlimBridge.WebView2.Tests;

/// <summary>
/// The WebView2-backed integration tests of the adapter (plan for #42, step
/// 7): a real <see cref="CoreWebView2"/>, the injected shim, and calls from
/// the page over <c>window.chrome.webview</c>. They need Windows and the
/// WebView2 Runtime, so they run in the CI windows job. The fixture runs each
/// test on its UI thread: it creates the web view, attaches the bridge, and
/// loads the test page before the body runs.
/// </summary>
public class BridgeIntegrationTests : IClassFixture<WebView2Fixture>
{
    private readonly WebView2Fixture _fixture;

    public BridgeIntegrationTests(WebView2Fixture fixture) => _fixture = fixture;

    /// <summary>A bridge whose diagnostics the test can read.</summary>
    private sealed class TestBridge : IDisposable
    {
        public Bridge Bridge { get; }
        public ConcurrentQueue<Diagnostic> Diagnostics { get; } = new();

        /// <summary>
        /// A bridge for the test. Unless <paramref name="allowAnyOrigin"/> is
        /// <c>false</c>, the <c>device</c> and <c>math</c> modules, and
        /// delivery, allow any origin: the fixture's default page is loaded
        /// with <c>NavigateToString</c>, which has an opaque origin.
        /// </summary>
        public TestBridge(bool allowAnyOrigin = true)
        {
            Bridge = new Bridge(new Bridge.Options
            {
                OnDiagnostic = diagnostic => Diagnostics.Enqueue(diagnostic),
            });
            if (!allowAnyOrigin) return;
            Bridge.SetAllowedOrigins("device", AllowedOrigins.Any);
            Bridge.SetAllowedOrigins("math", AllowedOrigins.Any);
            Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Any);
        }

        public void Dispose() => Bridge.Dispose();
    }

    [Fact]
    public async Task AJsCallReturnsTheHandlersResult()
    {
        using var test = new TestBridge();
        test.Bridge.Register("math.add", parameters => Task.FromResult<object?>(new
        {
            sum = parameters.GetProperty("a").GetInt32() + parameters.GetProperty("b").GetInt32(),
        }));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            // The handshake completes on its own: the shim's hello is answered.
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AJsCallWithoutParamsSeesAnEmptyObject()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(new { pong = true }));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"pong\\\":true}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AThrownBridgeExceptionBecomesTheErrorsObject()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.getInfo", _ =>
            throw new BridgeException(1001, "Camera permission denied", new { permission = "camera" }));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            await CallAsync(webView, "device.getInfo", errorScript:
                " error => { window.__result = JSON.stringify({ code: error.code, message: error.message, data: error.data ?? null }); });");
            string? result = await _fixture.PollAsync(webView, "window.__result");
            Assert.NotNull(result);
            // The page saw the error object: its code, message, and data.
            string inner = JsonSerializer.Deserialize<string>(result)!;
            Assert.Contains("\"code\":1001", inner);
            Assert.Contains("\"message\":\"Camera permission denied\"", inner);
            Assert.Contains("\"data\":{\"permission\":\"camera\"}", inner);
        });
    }

    [Fact]
    public async Task AnUnregisteredMethodGetsMethodNotFound()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            await CallAsync(webView, "device.nothing");
            Assert.Equal("\"ERR -32601\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AnUnregisteredMethodAfterUnregisterGetsMethodNotFoundAgain()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.getInfo", _ => Task.FromResult<object?>(null));
        Assert.True(test.Bridge.Unregister("device.getInfo"));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            await CallAsync(webView, "device.getInfo");
            Assert.Equal("\"ERR -32601\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task ANonStringMessageIsDroppedAndTheBridgeKeepsWorking()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            // An object is not a string message: dropped as invalid, with no answer.
            await _fixture.EvaluateAsync(webView, "window.chrome.webview.postMessage({ not: 'a string' });");
            Assert.True(await WaitForDiagnosticAsync(test, DiagnosticKind.InvalidMessage));

            // The receiver keeps processing later messages (spec section 11).
            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":null}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AnOversizedMessageIsDroppedWithoutAnAnswer()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            // Record every message the native side sends, to watch for an
            // answer to the oversized request.
            await _fixture.EvaluateAsync(webView,
                "window.__raw = []; window.chrome.webview.addEventListener('message', e => {" +
                " if (typeof e.data === 'string') window.__raw.push(e.data); }); 'ok';");

            // Over the 1 MiB limit: dropped before parsing, with no answer
            // (spec section 10.2), reported to the diagnostics hook.
            await _fixture.EvaluateAsync(webView,
                "window.chrome.webview.postMessage('{\"id\":\"js-big\",\"method\":\"device.ping\",\"pad\":\"" +
                new string('x', Bridge.DefaultMaxMessageSize) + "\"}');");
            Assert.True(await WaitForDiagnosticAsync(test, DiagnosticKind.MessageTooLarge));

            // No answer to it arrives, whatever its id.
            await Task.Delay(500);
            string? raw = await _fixture.EvaluateAsync(webView, "JSON.stringify(window.__raw)");
            Assert.DoesNotContain("js-big", raw ?? string.Empty);

            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":null}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task ASecondDocumentRunsItsOwnHandshakeAndKeepsWorking()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(new { pong = true }));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"pong\\\":true}}\"", await _fixture.PollAsync(webView, "window.__result"));

            // A new document: a new page, and a new handshake (spec section
            // 13.4). Its hello is answered, and its calls work.
            await _fixture.NavigateAsync(webView, WebView2Fixture.SecondPage);
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"pong\\\":true}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AHandlerThatCompletesAfterNavigationDoesNotDisturbTheNewDocument()
    {
        using var test = new TestBridge();
        var gate = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        test.Bridge.Register("device.slow", _ => gate.Task);
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(new { pong = true }));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            // A call whose handler does not finish yet.
            await _fixture.EvaluateAsync(webView,
                "SlimBridge.bridge.call('device.slow', undefined, { timeout: 30000 }); 'started';");
            await Task.Delay(300); // let the request reach the handler

            // Navigate while it is pending: the late answer then goes to the
            // new document, which matches it to no outstanding request and
            // drops it (spec section 11).
            await _fixture.NavigateAsync(webView, WebView2Fixture.SecondPage);
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            gate.SetResult(new { late = true });
            await Task.Delay(300);

            // The new document keeps working.
            await CallAsync(webView, "device.ping");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"pong\\\":true}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task ALateReplyDoesNotSettleTheSuccessorDocumentsCallWithTheSameId()
    {
        using var test = new TestBridge();
        var oldGate = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var newGate = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        test.Bridge.Register("device.old", _ => oldGate.Task);
        test.Bridge.Register("device.new", _ => newGate.Task);
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            // Document A's call: after its hello (js-1), its request id is js-2.
            await _fixture.EvaluateAsync(webView,
                "SlimBridge.bridge.call('device.old', undefined, { timeout: 30000 }); 'started';");
            await Task.Delay(300); // let the request reach the handler

            // The new document starts its IDs over (spec section 7): its hello
            // is js-1 and its first call is js-2 again — the same id as the
            // call A left behind.
            await _fixture.NavigateAsync(webView, WebView2Fixture.SecondPage);
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await _fixture.EvaluateAsync(webView,
                "window.__result = null; SlimBridge.bridge.call('device.new', undefined, { timeout: 30000 })" +
                ".then(result => { window.__result = JSON.stringify({ ok: true, result: result ?? null }); }," +
                " error => { window.__result = 'ERR ' + error.code; });");

            // A's handler completes now. Its reply belongs to the document
            // that is gone: dropped, not delivered to the successor's pending
            // call that reused the id.
            oldGate.SetResult(new { from = "old" });
            await Task.Delay(500);
            Assert.Equal("null", await _fixture.EvaluateAsync(webView, "window.__result"));

            // The successor's own call still gets its answer.
            newGate.SetResult(new { from = "new" });
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"from\\\":\\\"new\\\"}}\"",
                await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task ADetachWhileAttachingLeavesTheBridgeDetached()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        // attach: false: the test attaches and detaches itself, while the
        // page has already loaded and the shim is not in it.
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.EvaluateAsync(webView,
                "window.__raw = []; window.chrome.webview.addEventListener('message', e => {" +
                " if (typeof e.data === 'string') window.__raw.push(e.data); }); 'ok';");

            // Detach while the shim registration is still pending: the
            // attachment unwinds itself when it resumes.
            Task attaching = test.Bridge.AttachAsync(webView);
            test.Bridge.Detach();
            await attaching;

            // The bridge is detached: a request gets no answer.
            await _fixture.EvaluateAsync(webView,
                "window.chrome.webview.postMessage('{\"id\":\"js-1\",\"method\":\"device.ping\"}'); 'posted';");
            await Task.Delay(500);
            string? raw = await _fixture.EvaluateAsync(webView, "JSON.stringify(window.__raw)");
            Assert.DoesNotContain("js-1", raw ?? string.Empty);
        }, attach: false);
    }

    [Fact]
    public async Task ADetachedBridgeStopsAnswering()
    {
        using var test = new TestBridge();
        test.Bridge.Register("device.ping", _ => Task.FromResult<object?>(null));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            test.Bridge.Detach();

            // The page's next call gets no response: it ends in its own timeout.
            await _fixture.EvaluateAsync(webView,
                "window.__result = null; SlimBridge.bridge.call('device.ping', undefined, { timeout: 1000 })" +
                ".then(result => { window.__result = 'RESULT'; }, error => { window.__result = String(error.code); });");
            Assert.Equal("\"-32001\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task ADetachDuringAFailingRegistrationKeepsTheBridgeDetached()
    {
        using var test = new TestBridge();
        var registration = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        // The pending registration fails only when the test says so, after
        // the detach: the seam stands in for AddScriptToExecuteOnDocumentCreated.
        test.Bridge.RegisterShimForTests = (_, _) => registration.Task;
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Task attaching = test.Bridge.AttachAsync(webView);
            test.Bridge.Detach();
            registration.SetException(new COMException("The registration failed"));
            await Assert.ThrowsAsync<WebView2NotSupportedException>(() => attaching);

            // The detach already detached the core for good: attaching again
            // must not report success while every message would be dropped.
            await Assert.ThrowsAsync<InvalidOperationException>(() => test.Bridge.AttachAsync(webView));
        }, attach: false);
    }

    // Origin allowlist (#44)

    private const string OriginPage = "<!doctype html><html><head><title>SlimBridge origin test</title></head><body></body></html>";

    /// <summary>
    /// A page that loads <paramref name="frames"/> as iframes and records what
    /// each one reports in <c>window.__frames[name]</c>.
    /// </summary>
    private static string FrameHostPage(params string[] frames) =>
        "<!doctype html><html><head><title>SlimBridge frame host</title><script>" +
        "window.__frames = {};" +
        "window.addEventListener('message', e => { if (e.data && e.data.frame) window.__frames[e.data.frame] = e.data.outcome; });" +
        "</script></head><body>" +
        string.Concat(frames.Select(src => $"<iframe src=\"{src}\"></iframe>")) +
        "</body></html>";

    /// <summary>
    /// A page for an iframe: it calls <c>math.add</c> with the injected shim and
    /// reports the outcome (<c>OK</c>, <c>ERR {code}</c>, or <c>NO SHIM</c>) to
    /// its parent, under the <c>frame</c> query parameter.
    /// </summary>
    private const string FramePage =
        "<!doctype html><html><head><title>SlimBridge frame</title><script>" +
        "const frame = new URLSearchParams(location.search).get('frame');" +
        "const report = outcome => parent.postMessage({ frame, outcome }, '*');" +
        "if (!window.SlimBridge) { report('NO SHIM'); } else {" +
        "SlimBridge.bridge.call('math.add', { a: 1, b: 2 }).then(() => report('OK'), error => report('ERR ' + error.code)); }" +
        "</script></head><body></body></html>";

    [Fact]
    public async Task AnAllowedOriginReachesTheHandler()
    {
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
        _fixture.WriteContent("allowed.html", OriginPage);
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, "https://app.example/allowed.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
            Assert.DoesNotContain(test.Diagnostics, diagnostic => diagnostic.Kind == DiagnosticKind.OriginNotAllowed);
        });
    }

    [Fact]
    public async Task ADisallowedOriginGetsMinus32000AndNeverReachesTheHandler()
    {
        using var test = new TestBridge(allowAnyOrigin: false);
        int calls = 0;
        test.Bridge.Register("math.add", _ =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<object?>(new { sum = 3 });
        });
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
        _fixture.WriteContent("disallowed.html", OriginPage);
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, "https://other.example/disallowed.html");
            // The handshake is not subject to the allowlist (spec section 13.3).
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
            // An unregistered method gets the same answer (spec section 9.2).
            await CallAsync(webView, "math.missing");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
        });
        Assert.Equal(0, calls);
        Assert.Contains(test.Diagnostics, diagnostic =>
            diagnostic.Kind == DiagnosticKind.OriginNotAllowed && diagnostic.Message.Contains("https://other.example"));
    }

    [Fact]
    public async Task AnOpaqueOriginNeedsAny()
    {
        // The fixture's default page is loaded with NavigateToString: an
        // opaque origin, which no exact entry allows.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));

            test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Any);
            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AnIframeCannotUseTheBridgeWhateverItsOrigin()
    {
        // Both origins are allowed, so only the frame rule can refuse the
        // iframes: WebView2 delivers an iframe's messages to
        // CoreWebView2Frame, which the bridge does not listen to, so neither
        // iframe ever connects and its call never reaches the handler.
        using var test = new TestBridge(allowAnyOrigin: false);
        int calls = 0;
        test.Bridge.Register("math.add", _ =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<object?>(new { sum = 3 });
        });
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example", "https://other.example"));
        _fixture.WriteContent("frame.html", FramePage);
        _fixture.WriteContent("frame-host.html", FrameHostPage(
            "https://app.example/frame.html?frame=same",
            "https://other.example/frame.html?frame=cross"));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, "https://app.example/frame-host.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            // An iframe's handshake wait (10 seconds) ends without a hello
            // result, so its queued call rejects locally with Not connected.
            Assert.Equal("\"ERR -32004\"", await _fixture.PollAsync(webView, "window.__frames.same ?? null", timeoutMs: 30_000));
            Assert.Equal("\"ERR -32004\"", await _fixture.PollAsync(webView, "window.__frames.cross ?? null", timeoutMs: 30_000));

            // The top-level document itself is served.
            await CallAsync(webView, "math.add", "{ a: 1, b: 2 }");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
        Assert.Equal(1, calls);
    }

    [Fact]
    public void TheRuntimeIsSupportedAndTheVersionsAreOne()
    {
        Assert.True(Bridge.IsSupported, "The CI windows runner has the WebView2 Runtime");
        Assert.Equal(new[] { 1 }, Bridge.ProtocolVersions);
        Assert.Equal(1_048_576, Bridge.DefaultMaxMessageSize);
    }

    // CSP sandbox (#196): a top-level document served with a
    // Content-Security-Policy sandbox header (without allow-same-origin) has
    // an opaque origin in the browser; the adapter treats it as opaque, like
    // the Apple and Android adapters. The pages come from a local server with
    // real response headers: a virtual-host mapping cannot set headers, and
    // WebResourceRequested does not fire for mapped hosts.

    /// <summary>
    /// A page that calls <c>math.add</c> as it parses and records the outcome
    /// in <c>window.__result</c>, like the iframe page above: the call is
    /// among the first messages the document sends, so the tests cover the
    /// ordering against the shim's hello, the first message.
    /// </summary>
    private const string SandboxCallPage =
        "<!doctype html><html><head><title>SlimBridge sandbox</title><script>" +
        "window.__result = null;" +
        "if (!window.SlimBridge) { window.__result = 'NO SHIM'; } else {" +
        "SlimBridge.bridge.call('math.add', { a: 1, b: 2 }).then(" +
        "result => { window.__result = JSON.stringify({ ok: true, result: result ?? null }); }," +
        "error => { window.__result = 'ERR ' + error.code; }); }" +
        "</script></head><body></body></html>";

    /// <summary>A page for the delivery test: it listens and handles, so the
    /// test can check that neither reaches a sandboxed document.</summary>
    private const string SandboxDeliveryPage =
        "<!doctype html><html><head><title>SlimBridge sandbox delivery</title><script>" +
        "window.__events = [];" +
        "SlimBridge.bridge.on('page.changed', data => window.__events.push(data.step));" +
        "SlimBridge.bridge.handle('page.greet', () => 'hello');" +
        "</script></head><body></body></html>";

    private static IReadOnlyDictionary<string, LocalServer.Page> SandboxPages =>
        new Dictionary<string, LocalServer.Page>
        {
            ["/sandboxed.html"] = new(SandboxCallPage, "sandbox allow-scripts"),
            ["/same-origin.html"] = new(SandboxCallPage, "sandbox allow-scripts allow-same-origin"),
            ["/plain.html"] = new(SandboxCallPage, null),
            ["/delivery.html"] = new(SandboxDeliveryPage, "sandbox allow-scripts"),
        };

    [Fact]
    public async Task ASandboxedTopLevelDocumentIsTreatedAsOpaque()
    {
        // "sandbox allow-scripts" runs scripts, but the document's origin is
        // opaque, so no exact entry allows it. The handshake is not subject
        // to allowlists, so the page still connects.
        using var test = new TestBridge(allowAnyOrigin: false);
        int calls = 0;
        test.Bridge.Register("math.add", _ =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<object?>(new { sum = 3 });
        });
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/sandboxed.html");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
            // Refused as an opaque origin, not as the document's URL.
            Assert.Contains(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.OriginNotAllowed && diagnostic.Message.Contains("from null"));
        });
        Assert.Equal(0, calls);
    }

    [Fact]
    public async Task ASandboxDocumentWithAllowSameOriginKeepsItsOrigin()
    {
        // allow-same-origin keeps the document's own origin, so the exact
        // entry allows it.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/same-origin.html");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task APageWithoutASandboxHeaderIsNotTreatedAsOpaque()
    {
        // The control: the same server and origin without the header keep the
        // document's URL origin, so the exact entry allows it.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/plain.html");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task TheSandboxedStateFollowsConsecutiveNavigations()
    {
        // One bridge, three documents in a row — sandboxed, plain, sandboxed
        // again: each page calls math.add as it parses, and the allowlist
        // covers the server's origin, so only the sandboxed documents are
        // refused and the state follows every navigation.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/sandboxed.html");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));

            // The plain page on the same origin keeps its origin again.
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/plain.html");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));

            // And the sandboxed document is opaque again, not left at the
            // plain page's state.
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/sandboxed.html");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task DeliveryToASandboxedDocumentIsRefused()
    {
        // The delivery allowlist allows the page's origin, but the page's
        // origin is opaque (its hello was reported without a source), so
        // delivery is refused like for any opaque origin.
        using var test = new TestBridge(allowAnyOrigin: false);
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/delivery.html");
            // The handshake completes (it is not gated).
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            // The event is dropped and reported: the page's origin is opaque.
            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"step\":1}"));
            // The call fails with -32004 without being sent.
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(() => test.Bridge.CallAsync("page.greet"));
            Assert.Equal(ErrorCode.NotConnected, error.Code);
            Assert.Contains(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.DeliveryOriginNotAllowed && diagnostic.Message.Contains("(null)"));
            // Nothing reached the page: a delivered event would have arrived
            // by then.
            await Task.Delay(500);
            Assert.Equal("0", await _fixture.EvaluateAsync(webView, "window.__events.length"));
        });
    }

    // Native-to-JS delivery (#43): Emit and CallAsync over a real WebView2.

    [Fact]
    public async Task AnEmittedEventReachesThePageListener()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            // One listener per emitted name, each recording a distinguishable
            // observation: the payload's JSON text for a value, and a marker
            // for omitted data (`undefined`) and for an explicit `null`, which
            // JSON.stringify would otherwise record identically (spec section 6).
            await _fixture.EvaluateAsync(webView,
                "window.__events = [];" +
                "function observe(name) { return function (data) {" +
                "window.__events.push(name + ':' + (data === undefined ? '(omitted)' : data === null ? 'null' : JSON.stringify(data))); }; }" +
                "SlimBridge.bridge.on('page.changed', observe('page.changed'));" +
                "SlimBridge.bridge.on('app.didBecomeActive', observe('app.didBecomeActive'));" +
                "SlimBridge.bridge.on('app.changed', observe('app.changed')); 'ok';");

            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"online\":false}"));
            // An event without data arrives without one, and an explicit null
            // stays null (spec section 6).
            test.Bridge.Emit("app.didBecomeActive");
            test.Bridge.Emit("app.changed", JsonNull.Instance);

            // Poll for the explicit completion condition - all three events
            // observed - then compare the decoded observations. Polling the
            // stringified array instead would return "[]" before any event
            // arrived, so it could not tell a pending event from a missing one.
            string? received = await _fixture.PollAsync(webView, "window.__events.length >= 3 ? window.__events : null");
            Assert.NotNull(received);
            JsonArray events = Assert.IsType<JsonArray>(JsonValue.Parse(received!));
            Assert.Equal(3, events.Count);
            Assert.Equal("page.changed:{\"online\":false}", Assert.IsType<JsonString>(events[0]).Value);
            Assert.Equal("app.didBecomeActive:(omitted)", Assert.IsType<JsonString>(events[1]).Value);
            Assert.Equal("app.changed:null", Assert.IsType<JsonString>(events[2]).Value);
        });
    }

    [Fact]
    public async Task ACallAsyncReachesAJsHandlerAndReturnsItsResult()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await _fixture.EvaluateAsync(webView,
                "SlimBridge.bridge.handle('page.greet', params => ({ greeting: 'hello, ' + params.name })); 'ok';");

            JsonValue result = await test.Bridge.CallAsync("page.greet", JsonValue.Parse("{\"name\":\"native\"}"));
            Assert.Equal("{\"greeting\":\"hello, native\"}", result.ToJsonText());
        });
    }

    [Fact]
    public async Task APayloadRoundTripsUnchangedThroughBothDirections()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            // The characters the issue names: quotes, newlines, and non-ASCII.
            var parameters = new JsonObject();
            parameters.Set("text", new JsonString("a \"quote\" and 'tick' a \\backslash\na newline\tat abreak é ✓ 漢字 😀 emoji"));
            await _fixture.EvaluateAsync(webView,
                "window.__events = []; SlimBridge.bridge.on('page.changed', data => { window.__events.push(data); }); " +
                "SlimBridge.bridge.handle('page.echo', params => params); 'ok';");

            // Native to JS: the emitted object reaches the listener unchanged.
            // The poll waits for the event itself (the empty array stringifies
            // to "[]" already, which is not null, so polling that could finish
            // before the event), and the observation is compared after decoding:
            // ExecuteScriptAsync reports the result as JSON text, so comparing
            // the decoded value is what shows the payload came back unchanged.
            test.Bridge.Emit("page.changed", parameters);
            string? received = await _fixture.PollAsync(webView, "window.__events.length >= 1 ? window.__events[0] : null");
            Assert.NotNull(received);
            Assert.Equal(parameters, JsonValue.Parse(received!));

            // JS to native: the params reach the handler, and the handler's
            // result comes back unchanged.
            JsonValue result = await test.Bridge.CallAsync("page.echo", parameters);
            Assert.Equal(parameters, result);
        });
    }

    [Fact]
    public async Task ACallToAnUnhandledMethodFaultsWithThePageError()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));

            // The page answers Method not found for a method it did not
            // register (spec section 11); the call faults with that error.
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(
                () => test.Bridge.CallAsync("page.unknown"));
            Assert.Equal(-32601, error.Code);
        });
    }

    [Fact]
    public async Task ACallThatThePageNeverAnswersTimesOutWithMinus32001()
    {
        using var test = new TestBridge();
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            // A handler whose promise never settles: no response ever comes.
            await _fixture.EvaluateAsync(webView,
                "SlimBridge.bridge.handle('page.hang', () => new Promise(() => {})); 'ok';");

            BridgeException error = await Assert.ThrowsAsync<BridgeException>(
                () => test.Bridge.CallAsync("page.hang", null, TimeSpan.FromMilliseconds(500)));
            Assert.Equal(-32001, error.Code);
        });
    }

    [Fact]
    public async Task NativeToJsDeliveryIsRefusedAfterNavigationToADisallowedOrigin()
    {
        // The scenario of #198: the app delivers only to its own origin, and
        // the user follows a link to another origin in the same web view.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins("https://app.example"));
        _fixture.WriteContent("delivery.html", OriginPage);
        const string Listen =
            "window.__events = [];" +
            "SlimBridge.bridge.on('page.changed', data => window.__events.push(data.step));" +
            "SlimBridge.bridge.handle('page.greet', () => 'hello'); 'ok';";
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            // The allowed origin receives the event and answers the call.
            await _fixture.NavigateToUrlAsync(webView, "https://app.example/delivery.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await _fixture.EvaluateAsync(webView, Listen);
            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"step\":1}"));
            Assert.Equal("\"1\"", await _fixture.PollAsync(webView, "window.__events.length >= 1 ? window.__events.join(',') : null"));
            Assert.Equal("\"hello\"", (await test.Bridge.CallAsync("page.greet")).ToJsonText());
            Assert.DoesNotContain(test.Diagnostics, diagnostic => diagnostic.Kind == DiagnosticKind.DeliveryOriginNotAllowed);

            // Another origin still connects: the handshake is not gated
            // (spec section 12.1).
            await _fixture.NavigateToUrlAsync(webView, "https://other.example/delivery.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
            await _fixture.EvaluateAsync(webView, Listen);
            // The event is dropped and reported, and the call fails with
            // -32004 without being sent.
            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"step\":2}"));
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(() => test.Bridge.CallAsync("page.greet"));
            Assert.Equal(ErrorCode.NotConnected, error.Code);
            Assert.Equal(2, test.Diagnostics.Count(diagnostic =>
                diagnostic.Kind == DiagnosticKind.DeliveryOriginNotAllowed && diagnostic.Message.Contains("https://other.example")));
            // Nothing reached the page: a script evaluated after a pause sees
            // no event (a delivered event would have arrived by then).
            await Task.Delay(500);
            Assert.Equal("0", await _fixture.EvaluateAsync(webView, "window.__events.length"));
        });
    }

    /// <summary>
    /// Calls <paramref name="method"/> from the page with the shim's bridge and
    /// records the outcome in <c>window.__result</c>: the JSON of
    /// <c>{ ok: true, result }</c> for a result (wrapped, so that a <c>null</c>
    /// result is not the string <c>"null"</c> the polling waits past),
    /// <c>ERR {code}</c> for an error, or what <paramref name="errorScript"/>
    /// writes.
    /// </summary>
    private Task CallAsync(CoreWebView2 webView, string method, string? parameters = null, string? errorScript = null) =>
        // The call runs in the page; the script returns at once.
        _fixture.EvaluateAsync(webView,
            $"window.__result = null; SlimBridge.bridge.call('{method}'{(parameters is null ? "" : ", " + parameters)})" +
            ".then(result => { window.__result = JSON.stringify({ ok: true, result: result ?? null }); }," +
            (errorScript ?? " error => { window.__result = 'ERR ' + error.code; });"));

    private static async Task<bool> WaitForDiagnosticAsync(TestBridge test, DiagnosticKind kind, int timeoutMs = 5_000)
    {
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            if (test.Diagnostics.Any(diagnostic => diagnostic.Kind == kind)) return true;
            await Task.Delay(50);
        }
        return false;
    }
}
