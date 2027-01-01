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
            Bridge.SetAllowedOrigins("device", AllowedOrigins.AnyOrigin);
            Bridge.SetAllowedOrigins("math", AllowedOrigins.AnyOrigin);
            Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.AnyOrigin);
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

    /// <summary>
    /// The SDKs report an interface the Runtime lacks with these exceptions:
    /// the attach fails closed, and the bridge can be attached again.
    /// </summary>
    [Theory]
    [InlineData(typeof(COMException))]
    [InlineData(typeof(NotImplementedException))]
    [InlineData(typeof(InvalidCastException))]
    public async Task AnAttachWithoutANeededInterfaceAttachesNothing(Type failure)
    {
        using var test = new TestBridge();
        test.Bridge.RegisterShimForTests = (_, _) => throw (Exception)Activator.CreateInstance(failure)!;
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            WebView2NotSupportedException error =
                await Assert.ThrowsAsync<WebView2NotSupportedException>(() => test.Bridge.AttachAsync(webView));
            Assert.IsType(failure, error.InnerException);

            test.Bridge.RegisterShimForTests = null;
            await test.Bridge.AttachAsync(webView);
            await _fixture.NavigateAsync(webView, WebView2Fixture.SecondPage);
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, "SlimBridge.bridge.state"));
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

            test.Bridge.SetAllowedOrigins("math", AllowedOrigins.AnyOrigin);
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

    [Fact]
    public void WithoutARuntimeTheBridgeIsNotSupported()
    {
        // The WebView2 loader looks for the Runtime only in this folder when
        // the variable is set. The tests of this class run one at a time, and
        // the fixture's environment exists already.
        const string Variable = "WEBVIEW2_BROWSER_EXECUTABLE_FOLDER";
        string? previous = Environment.GetEnvironmentVariable(Variable);
        DirectoryInfo empty = Directory.CreateTempSubdirectory("slimbridge-no-runtime-");
        try
        {
            Environment.SetEnvironmentVariable(Variable, empty.FullName);
            Assert.False(Bridge.IsSupported);
        }
        finally
        {
            Environment.SetEnvironmentVariable(Variable, previous);
            empty.Delete();
        }
    }

    // CSP sandbox (#196): a top-level document served with a
    // Content-Security-Policy sandbox header (without allow-same-origin) has
    // an opaque origin in the browser; the adapter treats it as opaque, like
    // the Apple and Android adapters. The pages come from a local server with
    // real response headers: a virtual-host mapping cannot set headers, and
    // WebResourceRequested does not fire for mapped hosts.

    /// <summary>Yields a value only once the page's bridge is connected:
    /// <c>PollAsync</c> returns the first non-null result, so polling the bare
    /// state could return <c>connecting</c>.</summary>
    private const string ConnectedState =
        "SlimBridge.bridge.state === 'connected' ? SlimBridge.bridge.state : null";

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

    [Theory]
    [InlineData("/plain.html#/route", "\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"")]
    [InlineData("/sandboxed.html#/route", "\"ERR -32000\"")]
    public async Task ADocumentLoadedWithAFragmentIsClassified(string path, string expected)
    {
        // A hash-routed page: the navigation's URL carries the fragment, and
        // the response's does not.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, server.Origin + path);
            Assert.Equal(expected, await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    [Fact]
    public async Task AVirtualHostDocumentIsClassified()
    {
        // A mapped host's requests carry no Sec-Fetch headers: its documents
        // must still keep their origin.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins("https://app.example"));
        _fixture.WriteContent("classified.html", SandboxCallPage);
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            const string Ok = "\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"";
            await _fixture.NavigateToUrlAsync(webView, "https://app.example/classified.html");
            Assert.Equal(Ok, await _fixture.PollAsync(webView, "window.__result"));

            // An iframe that loaded the same URL, whose request looks the
            // same, does not keep the next document from being classified.
            await _fixture.EvaluateAsync(webView,
                "const frame = document.createElement('iframe'); frame.onload = () => { window.__frame = 'loaded'; };" +
                "frame.src = '/classified.html'; document.body.append(frame); 'ok';");
            Assert.Equal("\"loaded\"", await _fixture.PollAsync(webView, "window.__frame"));
            await _fixture.NavigateToUrlAsync(webView, "https://app.example/classified.html");
            Assert.Equal(Ok, await _fixture.PollAsync(webView, "window.__result"));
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
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, ConnectedState));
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

    // The origin the browser reports (issue #290)

    [Fact]
    public async Task ASandboxedDocumentTheHeaderCheckCannotClassifyIsOpaque()
    {
        // The header check reads HTML responses only, so it leaves this
        // document unknown, and delivery to it would wait. The Runtime reports
        // its opaque origin, so delivery is refused at once. Before Chromium
        // 159 the reported origin is derived from the URL, and it still waits.
        using var test = new TestBridge(allowAnyOrigin: false);
        using var server = new LocalServer(new Dictionary<string, LocalServer.Page>
        {
            ["/text"] = new("text", "sandbox allow-scripts", ContentType: "text/plain"),
        });
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/text");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, ConnectedState));
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(
                () => test.Bridge.CallAsync("page.greet", null, TimeSpan.FromMilliseconds(1000)));
            int runtime = int.Parse(_fixture.Environment.BrowserVersionString.Split('.')[0]);
            Assert.Equal(runtime >= 159 ? ErrorCode.NotConnected : ErrorCode.Timeout, error.Code);
        });
    }

    [Fact]
    public async Task TheHeaderCheckWorksAfterTheHostDisablesThePageDomain()
    {
        // The host shares the DevTools Protocol session, so it can stop the
        // events for the bridge. The classification is then the headers' alone.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await webView.CallDevToolsProtocolMethodAsync("Page.disable", "{}");
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/plain.html");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/sandboxed.html");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
        });
    }

    // Redirects (issue #57): the origin is that of the document the redirect
    // ends at, never that of the URL the navigation started with.

    /// <summary>A server whose <c>/redirect</c> answers with a redirect to <paramref name="location"/>.</summary>
    private static LocalServer RedirectServer(string location) => new(new Dictionary<string, LocalServer.Page>
    {
        ["/redirect"] = new("", null, StatusCode: 302, Location: location),
    });

    [Fact]
    public async Task ARedirectFromAnAllowedOriginDoesNotLendItsOrigin()
    {
        using var test = new TestBridge(allowAnyOrigin: false);
        int calls = 0;
        test.Bridge.Register("math.add", _ =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<object?>(new { sum = 3 });
        });
        using var other = new LocalServer(SandboxPages);
        using var allowed = RedirectServer($"{other.Origin}/plain.html");
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(allowed.Origin));
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(allowed.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{allowed.Origin}/redirect");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
            Assert.Contains(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.OriginNotAllowed && diagnostic.Message.Contains(other.Origin));
            // Nor does delivery reach the document. A delivered call would be
            // answered with Method not found.
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(() => test.Bridge.CallAsync("page.greet"));
            Assert.Equal(ErrorCode.NotConnected, error.Code);
            // Other failures share that code: the refusal names the origin the
            // redirect ended at.
            Assert.Contains(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.DeliveryOriginNotAllowed && diagnostic.Message.Contains($"({other.Origin})"));
        });
        Assert.Equal(0, calls);
    }

    [Fact]
    public async Task ARedirectToAnAllowedOriginIsServed()
    {
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var allowed = new LocalServer(SandboxPages);
        using var other = RedirectServer($"{allowed.Origin}/plain.html");
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(allowed.Origin));
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(allowed.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            await _fixture.NavigateToUrlAsync(webView, $"{other.Origin}/redirect");
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
            // Delivery reaches the document too.
            await _fixture.EvaluateAsync(webView, "SlimBridge.bridge.handle('page.greet', () => 'hello'); 'ok';");
            Assert.Equal("\"hello\"", (await test.Bridge.CallAsync("page.greet")).ToJsonText());
        });
    }

    // Late attachment and the response ordering (issue #196, decisions): a
    // document that committed before the attach is unknown — judged by no
    // origin — until the next observed navigation, and a response dispatched
    // after the commit never classifies the document. The conformance
    // harness's afterLoad case runs with AllowedOrigins.AnyOrigin for the same
    // reason; these tests pin the exact-origin behavior the decisions chose.

    /// <summary>A page for the late-attachment test: it calls
    /// <c>math.add</c> as it parses, listens and handles so the test can
    /// check that neither an event nor a call reaches the unknown document,
    /// fetches its own URL (the unrelated same-URL response the P1 asks
    /// about), and can call again on demand.</summary>
    private const string LateAttachPage =
        "<!doctype html><html><head><title>SlimBridge late attach</title><script>" +
        "window.__result = null; window.__call2 = null; window.__fetched = null;" +
        "window.__events = [];" +
        "if (!window.SlimBridge) { window.__result = 'NO SHIM'; } else {" +
        "SlimBridge.bridge.on('page.changed', data => window.__events.push(data.step));" +
        "SlimBridge.bridge.handle('page.greet', () => 'hello');" +
        "SlimBridge.bridge.call('math.add', { a: 1, b: 2 }).then(" +
        "result => { window.__result = JSON.stringify({ ok: true, result: result ?? null }); }," +
        "error => { window.__result = 'ERR ' + error.code; });" +
        "window.__callAgain = () => { window.__call2 = null;" +
        "SlimBridge.bridge.call('math.add', { a: 9, b: 9 }).then(" +
        "result => { window.__call2 = 'ok'; }, error => { window.__call2 = 'ERR ' + error.code; }); };" +
        "window.__fetchSelf = () => { window.__fetched = null;" +
        "fetch(window.location.href, { cache: 'reload' }).then(" +
        "() => { window.__fetched = 'done'; }, error => { window.__fetched = 'ERR ' + error; }); };" +
        "} </script></head><body></body></html>";

    [Fact]
    public async Task ALateAttachmentLeavesTheCommittedDocumentUnknownUntilANavigation()
    {
        // The page commits before the bridge attaches: its classification is
        // unknown until the next observed navigation. With exact-origin
        // allowlists, module access is refused and delivery waits for the
        // classification that cannot arrive; a reload recovers both. The
        // unrelated same-URL response (a fetch of the document's own URL,
        // the P1's scenario) must not open either gate while the
        // classification is pending.
        using var test = new TestBridge(allowAnyOrigin: false);
        int calls = 0;
        test.Bridge.Register("math.add", _ =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<object?>(new { sum = 3 });
        });
        using var server = new LocalServer(new Dictionary<string, LocalServer.Page>
        {
            ["/late.html"] = new(LateAttachPage, null),
        });
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        test.Bridge.SetDeliveryAllowedOrigins(AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            // The page loads with the shim before the bridge attaches: the
            // document commits before the subscriptions exist, and its
            // parse-time call waits for the handshake.
            await webView.AddScriptToExecuteOnDocumentCreatedAsync(Shim.Load());
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/late.html");

            // The attach sees an already loaded page: it reports the unknown
            // classification to the core and sends ready, and the page's
            // bridge handshakes through it.
            await test.Bridge.AttachAsync(webView);
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, ConnectedState));

            // Module access is refused: the document is unknown, its messages
            // are reported without an origin, so the exact entry does not
            // allow it.
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__result"));
            Assert.Contains(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.OriginNotAllowed && diagnostic.Message.Contains("from null"));
            Assert.Equal(0, calls);

            // An unrelated same-URL response while the classification is
            // pending does not open either gate: the fetch's HTML response
            // is not evidence that it belongs to the top-level navigation,
            // and it is ignored.
            await _fixture.EvaluateAsync(webView, "window.__fetchSelf()");
            Assert.Equal("\"done\"", await _fixture.PollAsync(webView, "window.__fetched"));
            await _fixture.EvaluateAsync(webView, "window.__callAgain()");
            Assert.Equal("\"ERR -32000\"", await _fixture.PollAsync(webView, "window.__call2"));
            Assert.Equal(0, calls);

            // Native delivery is held: the event waits in the queue for the
            // classification — reported nowhere until the queue settles — and
            // the call is not sent: it times out instead of being refused.
            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"step\":1}"));
            BridgeException error = await Assert.ThrowsAsync<BridgeException>(
                () => test.Bridge.CallAsync("page.greet", null, TimeSpan.FromMilliseconds(1000)));
            Assert.Equal(ErrorCode.Timeout, error.Code);
            await Task.Delay(500);
            Assert.Equal("0", await _fixture.EvaluateAsync(webView, "window.__events.length"));
            Assert.DoesNotContain(test.Diagnostics, diagnostic =>
                diagnostic.Kind == DiagnosticKind.DeliveryOriginNotAllowed);

            // A reload recovers both: the new document's response is
            // observed, the document keeps its URL origin, and the exact
            // entries allow it.
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/late.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, ConnectedState));
            Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
            test.Bridge.Emit("page.changed", JsonValue.Parse("{\"step\":2}"));
            // Only the event emitted after the reload: the held one went away
            // with the old document.
            Assert.Equal("[2]", await _fixture.PollAsync(webView, "window.__events.length >= 1 ? window.__events : null"));
            JsonValue greeting = await test.Bridge.CallAsync("page.greet");
            Assert.Equal("\"hello\"", greeting.ToJsonText());
        }, attach: false);
        // The handler ran only for the delivered call after the reload: the
        // refused calls never reached it.
        Assert.Equal(1, calls);
    }

    [Fact]
    public async Task ANormalLoadAlwaysHasItsDocumentResponseSeenBeforeTheCommit()
    {
        // The response event has no ordering guarantee against
        // ContentLoading, and a response dispatched after the commit never
        // classifies the document (issue #196, decision): the document stays
        // unknown for its life, and an exact-origin module refuses it. That
        // is safe only while a normal page load always has its response seen
        // before the commit. This test repeats normal loads on the CI windows
        // job to pin that ordering: every load must classify its document, or
        // its parse-time call is refused. If this ever fails, the Runtime's
        // ordering changed — stop and report instead of merging (the
        // maintainer's decision); the rule must not be relaxed to make it
        // pass.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(SandboxPages);
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            const string Ok = "\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"";
            for (int run = 0; run < 10; run++)
            {
                // A distinct URL per run: a cached document raises no
                // response event, and the check is about the event's ordering
                // against the commit, not about the cache.
                await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/plain.html?run={run}");
                // The parse-time call succeeds only if the document was
                // classified plain before the call was sent: the response
                // must have been seen before the commit.
                Assert.Equal(Ok, await _fixture.PollAsync(webView, "window.__result"));
            }
        });
    }

    [Theory]
    [InlineData("/plain.html")]
    [InlineData("/slow.html")]
    public async Task OverlappingNavigationsToTheSameUrlAreClassified(string path)
    {
        // A second navigation starts while the first one is in progress, like
        // a double reload. The response event has no navigation id, so the
        // tracker relies on two things WebView2 does: every document that
        // commits has its response reported first, and a navigation that is
        // aborted has none reported. If this fails, the Runtime's behavior
        // changed: do not relax the tracker to make it pass.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(new Dictionary<string, LocalServer.Page>
        {
            ["/plain.html"] = new(SandboxCallPage, null),
            ["/slow.html"] = new(SandboxCallPage, null, DelayMs: 60),
        });
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            int responses = 0, commits = 0, aborted = 0;
            webView.WebResourceResponseReceived += (_, e) => { if (e.Request.Uri == server.Origin + path) responses++; };
            webView.ContentLoading += (_, _) => commits++;
            webView.NavigationCompleted += (_, e) => { if (!e.IsSuccess) aborted++; };
            foreach (int gapMs in new[] { 0, 0, 0, 1, 2, 5, 10, 20 })
            {
                webView.Navigate(server.Origin + path);
                if (gapMs > 0) await Task.Delay(gapMs);
                await _fixture.NavigateToUrlAsync(webView, server.Origin + path, ignoreAborted: true);
                Assert.Equal("\"{\\\"ok\\\":true,\\\"result\\\":{\\\"sum\\\":3}}\"", await _fixture.PollAsync(webView, "window.__result"));
            }
            await Task.Delay(300);
            Assert.True(aborted > 0, "no navigation was aborted, so the test checked nothing");
            Assert.Equal(commits, responses);
        });
    }

    [Theory]
    [InlineData("location.href = '/none'")]
    [InlineData("location.href = '/download'")]
    [InlineData("location.hash = '#/route'")]
    [InlineData("history.pushState(null, '', '/pushed'); history.back()")]
    [InlineData("location.hash = '#/route'; setTimeout(() => history.back(), 100)")]
    public async Task ADocumentThatStaysKeepsItsClassification(string script)
    {
        // These navigations end without a new document. They must not be
        // taken for a restore from the back/forward cache, which leaves the
        // page unknown.
        using var test = new TestBridge(allowAnyOrigin: false);
        test.Bridge.Register("math.add", _ => Task.FromResult<object?>(new { sum = 3 }));
        using var server = new LocalServer(new Dictionary<string, LocalServer.Page>
        {
            ["/late.html"] = new(LateAttachPage, null),
            ["/none"] = new("", null, StatusCode: 204),
            ["/download"] = new("x", null, Download: true),
        });
        test.Bridge.SetAllowedOrigins("math", AllowedOrigins.Origins(server.Origin));
        await _fixture.RunAsync(test.Bridge, async webView =>
        {
            webView.DownloadStarting += (_, e) => { e.Cancel = true; e.Handled = true; };
            await _fixture.NavigateToUrlAsync(webView, $"{server.Origin}/late.html");
            Assert.Equal("\"connected\"", await _fixture.PollAsync(webView, ConnectedState));
            await _fixture.EvaluateAsync(webView, script + "; 'ok';");
            await Task.Delay(700);
            await _fixture.EvaluateAsync(webView, "window.__callAgain(); 'ok';");
            Assert.Equal("\"ok\"", await _fixture.PollAsync(webView, "window.__call2"));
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

            JsonValue result = await test.Bridge.CallAsync("page.greet", new JsonObject([new("name", new JsonString("native"))]));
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
