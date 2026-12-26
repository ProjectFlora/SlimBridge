//
// The Windows platform harness of the conformance suite: runs the runner page
// (conformance/runner/) in a real WebView2, with the Windows adapter and the
// native test API as the native side, and collects the report
// (conformance/README.md, "How the harness reads results").
//
// It is the WebView2 port of the Android harness
// (android/slimbridge/src/androidTest/.../ConformanceHarness.kt), with the
// WebView2 integration tests' host (WebView2Fixture): a dedicated STA thread
// with a message pump, because every WebView2 and Bridge call must run on the
// thread that owns the web view.
//

using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using ProjectFlora.SlimBridge;
using ProjectFlora.SlimBridge.WebView2;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Runs the shared conformance suite against the Windows adapter, one WebView2
/// page per case group (the shared page first, then one page per `fresh`
/// entry), and builds the report.
/// </summary>
internal sealed class ConformanceHarness
{
    /// <summary>The `platform` of the report.</summary>
    public const string Platform = "windows";

    /// <summary>The `implementation` name of the report.</summary>
    public const string ImplementationName = "SlimBridge Windows adapter";

    /// <summary>
    /// The runner offers neither capability: the adapter has no native event
    /// listener (no <c>conformance.events</c>), and a fixed <c>[1]</c> version
    /// list.
    /// </summary>
    public static readonly string[] Capabilities = [];

    /// <summary>Every case's id and effective timeout, read from the case files.</summary>
    /// <param name="Id">The case's id.</param>
    /// <param name="TimeoutMs">The case's effective timeout.</param>
    internal sealed record CaseInfo(string Id, int TimeoutMs);

    /// <summary>One result of the report: its JSON text, as the page wrote it, and its id and status.</summary>
    private sealed record CaseResult(string Id, string Status, string Text);

    /// <summary>A `fresh` entry of the page's state.</summary>
    private sealed record FreshEntry(string Id, string Attach, int AttachDelayMs, int TimeoutMs);

    /// <summary>What the harness reads from `globalThis.__slimbridgeConformance`.</summary>
    private sealed record PageState(
        bool Done,
        string? Transport,
        string? StartedAt,
        IReadOnlyList<CaseResult>? Results,
        IReadOnlyList<FreshEntry> Fresh,
        string? Error);

    /// <summary>What one page run ended with.</summary>
    private abstract record PageOutcome;

    /// <summary>The page reported its state.</summary>
    private sealed record Reported(PageState State) : PageOutcome;

    /// <summary>The page could not run: the harness fails its cases itself.</summary>
    private sealed record Failed(string Message) : PageOutcome;

    private const string VirtualHost = "app.example";
    private const string Origin = "https://" + VirtualHost;
    private const string RunnerUrl = Origin + "/index.html";
    private const int DefaultCaseTimeoutMs = 15000;
    private const int DrainMs = 2000;
    private const int PollMs = 50;

    /// <summary>How long a page may take to load (conformance/README.md, "Page load").</summary>
    private const int LoadTimeoutMs = 60000;

    /// <summary>How long one read of the page state may take.</summary>
    private const int EvaluateTimeoutMs = 10000;

    /// <summary>
    /// The depth JSON is read with here: past the protocol's 512 levels,
    /// because the case files nest past it (<c>size/nesting-at-limit</c> nests
    /// 514, <c>size/native-response-too-deep</c> 516). The platform parser, not
    /// the protocol's: a case file is test data. System.Text.Json parses without
    /// deep recursion, so the default thread stack is enough.
    /// </summary>
    internal const int JsonMaxDepth = 4096;

    /// <summary>
    /// The repository root, found from this source file's path: the tests read
    /// the repository's own runner and case files, so no copy can go stale.
    /// </summary>
    private static readonly string RepositoryRoot = FindRepositoryRoot();

    private static readonly string RunnerDirectory = Path.Combine(RepositoryRoot, "conformance", "runner");
    private static readonly string CasesDirectory = Path.Combine(RepositoryRoot, "conformance", "cases");

    private Thread _uiThread = null!;
    private Form _form = null!;
    private readonly TaskCompletionSource<bool> _loopRunning = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private string _userDataFolder = null!;
    private CoreWebView2Environment? _environment;

    private static string FindRepositoryRoot([CallerFilePath] string sourcePath = "")
    {
        string? directoryPath = Path.GetDirectoryName(sourcePath);
        DirectoryInfo? directory = directoryPath is null ? null : new DirectoryInfo(directoryPath);
        while (directory != null && !File.Exists(Path.Combine(directory.FullName, "conformance", "runner", "index.html")))
        {
            directory = directory.Parent;
        }
        return directory?.FullName
            ?? throw new InvalidOperationException("The repository root was not found from the source path");
    }

    /// <summary>Starts the host thread and creates the run's WebView2 environment.</summary>
    public async Task InitializeAsync()
    {
        _userDataFolder = Path.Combine(Path.GetTempPath(), "slimbridge-conformance-" + Guid.NewGuid().ToString("N"));
        _uiThread = new Thread(ThreadBody) { IsBackground = true, Name = "webview2-conformance-ui" };
        _uiThread.SetApartmentState(ApartmentState.STA);
        _uiThread.Start();
        await _loopRunning.Task.WaitAsync(TimeSpan.FromSeconds(30));
        // The environment is created on the STA thread: CreateAsync fails with
        // RPC_E_CHANGED_MODE on a thread whose COM apartment is already MTA,
        // like the xunit test thread.
        //
        // The browser arguments keep the page's timers unthrottled. The host
        // window is never shown, so the Runtime treats the page as
        // backgrounded, and Chromium then delays its timers to about one
        // wake-up per second. The shared runner's timing needs those timers
        // to run on time — a 100 ms call timeout queued during the connect
        // (handshake/timeout-while-queued), a 200 ms handshake wait
        // (handshake/unavailable-then-attached), a 300 ms reply delay whose
        // place decides the settling order
        // (request/native-caller-out-of-order) — as they do in the browsers
        // the Android and Apple harnesses run in. The flags change only when
        // timers and background work run; what the messages carry is
        // unaffected.
        var environmentOptions = new CoreWebView2EnvironmentOptions
        {
            AdditionalBrowserArguments =
                "--disable-background-timer-throttling --disable-renderer-backgrounding --disable-backgrounding-occluded-windows",
        };
        _environment = await RunOnUiAsync(() => CoreWebView2Environment.CreateAsync(null, _userDataFolder, environmentOptions));
    }

    private void ThreadBody()
    {
        // A hidden window: the controller needs a parent, and the suite never
        // shows it. Creating the handle also gives the thread a message queue.
        _form = new Form
        {
            ShowInTaskbar = false,
            FormBorderStyle = FormBorderStyle.None,
            Width = 1280,
            Height = 720,
        };
        _ = _form.Handle;
        // Every await on this thread resumes here, through the form's queue,
        // whatever the thread's default synchronization context is: the
        // WebView2 objects may only be touched on the thread that created them.
        SynchronizationContext.SetSynchronizationContext(new UiSynchronizationContext(_form));
        _loopRunning.TrySetResult(true);
        Application.Run();
    }

    /// <summary>Runs every case and returns the report JSON text.</summary>
    public async Task<string> RunSuiteAsync()
    {
        IReadOnlyList<CaseInfo> cases = Cases();
        string baseQuery = $"?platform={Platform}&capabilities={string.Join(",", Capabilities)}";
        string startedAt = UtcNow();
        var results = new List<string>();

        int sharedDeadline = cases.Sum(c => c.TimeoutMs) + cases.Count * DrainMs + 5000;
        PageOutcome shared = await RunPageAsync(baseQuery, "beforeLoad", 0, sharedDeadline, sharedDeadline);
        if (shared is Failed sharedFailure)
        {
            return BuildReport(startedAt, cases.Select(c => FailedResultText(c.Id, sharedFailure.Message, 0)));
        }
        PageState state = ((Reported)shared).State;
        if (state.Results is null)
        {
            string message = $"The page failed: {state.Error ?? "no report"}";
            return BuildReport(startedAt, cases.Select(c => FailedResultText(c.Id, message, 0)));
        }
        if (state.StartedAt is not null) startedAt = state.StartedAt;
        results.AddRange(state.Results.Select(r => r.Text));
        foreach (FreshEntry entry in state.Fresh)
        {
            DateTime started = DateTime.UtcNow;
            PageOutcome page = await RunPageAsync(
                $"{baseQuery}&case={entry.Id}",
                entry.Attach,
                entry.AttachDelayMs,
                entry.TimeoutMs + 5000,
                entry.TimeoutMs);
            if (page is Failed pageFailure)
            {
                results.Add(FailedResultText(entry.Id, pageFailure.Message, ElapsedMs(started)));
            }
            else
            {
                // A fresh page runs one case: exactly one result, for it.
                IReadOnlyList<CaseResult>? freshResults = ((Reported)page).State.Results;
                if (freshResults is { Count: 1 } && freshResults[0].Id == entry.Id)
                {
                    results.Add(freshResults[0].Text);
                }
                else if (freshResults is not null)
                {
                    string ids = string.Join(", ", freshResults.Select(r => r.Id));
                    results.Add(FailedResultText(entry.Id, $"The page reported [{ids}] instead of one result for {entry.Id}", 0));
                }
                else
                {
                    results.Add(FailedResultText(entry.Id, $"The page failed: {((Reported)page).State.Error ?? "no result"}", 0));
                }
            }
        }
        return BuildReport(startedAt, results);
    }

    /// <summary>
    /// Loads the runner page once, in a new web view with a new bridge, with
    /// the native side attached as <paramref name="attach"/> says, and reads
    /// its report.
    ///
    /// On WebView2 the channel exists from the start, so an <c>afterLoad</c>
    /// page loads with the adapter's own shim (injected by the harness, no
    /// adapter), then the bridge attaches with its ready signal held back
    /// (<see cref="Bridge"/> <c>AttachForConformanceAsync</c>), and the ready
    /// is released once the case transport has found the channel. A
    /// <c>never</c> page loads with the shim and attaches nothing. The page has
    /// <see cref="LoadTimeoutMs"/> to load; <paramref name="deadlineMs"/> and
    /// <paramref name="attachDeadlineMs"/> count from when it has loaded.
    /// </summary>
    private async Task<PageOutcome> RunPageAsync(string query, string attach, int attachDelayMs, int deadlineMs, int attachDeadlineMs)
    {
        if (attach is not ("beforeLoad" or "afterLoad" or "never"))
        {
            return new Failed($"Unknown attach mode: {attach}");
        }

        CoreWebView2Controller controller;
        CoreWebView2 webView;
        try
        {
            // The CoreWebView2 getter runs on the STA thread that created the
            // controller, like WebView2Fixture.RunAsync: reading it back on the
            // xUnit caller fails the COM cast with E_NOINTERFACE. Both objects
            // come back from the callback; the caller only holds them, and every
            // call on them goes back through RunOnUiAsync.
            (controller, webView) = await RunOnUiAsync(async () =>
            {
                CoreWebView2Controller created = await _environment!.CreateCoreWebView2ControllerAsync(_form.Handle);
                CoreWebView2 createdView = created.CoreWebView2;
                // The runner page is served from the repository's own
                // conformance/runner/ directory, at an https origin the harness
                // allows for the conformance module.
                createdView.SetVirtualHostNameToFolderMapping(
                    VirtualHost, RunnerDirectory, CoreWebView2HostResourceAccessKind.Allow);
                return (created, createdView);
            });
        }
        catch (Exception error)
        {
            return new Failed($"The web view could not be created: {error.Message}");
        }
        Bridge? bridge = null;
        try
        {
            var loaded = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            try
            {
                await RunOnUiAsync(async () =>
                {
                    if (attach is "afterLoad" or "never")
                    {
                        // The page gets the adapter's own shim (the same file the
                        // adapter injects), but no adapter (conformance/README.md,
                        // "Late attachment", step 1).
                        await webView.AddScriptToExecuteOnDocumentCreatedAsync(Shim.Load());
                    }
                    if (attach is "beforeLoad" or "afterLoad")
                    {
                        bridge = new Bridge();
                        ConformanceNative.Register(bridge, Origin, attach == "afterLoad");
                    }
                    if (attach == "beforeLoad")
                    {
                        await bridge!.AttachAsync(webView);
                    }
                    void OnNavigationCompleted(object? sender, CoreWebView2NavigationCompletedEventArgs e)
                    {
                        webView.NavigationCompleted -= OnNavigationCompleted;
                        loaded.TrySetResult(e.IsSuccess);
                    }
                    webView.NavigationCompleted += OnNavigationCompleted;
                    webView.Navigate(RunnerUrl + query);
                    return true;
                });

                bool navigationSucceeded;
                try
                {
                    navigationSucceeded = await loaded.Task.WaitAsync(TimeSpan.FromMilliseconds(LoadTimeoutMs));
                }
                catch (TimeoutException)
                {
                    return new Failed($"The runner page did not load within {LoadTimeoutMs} ms");
                }
                if (!navigationSucceeded)
                {
                    return new Failed("The runner page did not load: the navigation failed");
                }
            }
            catch (Exception error)
            {
                return new Failed($"The page could not be set up: {error.Message}");
            }

            DateTime loadedAt = DateTime.UtcNow;
            if (attach == "afterLoad")
            {
                await Task.Delay(attachDelayMs);
                // Attach with ready held back: the channel exists from the
                // start, so this makes the native side answer, and the hold
                // keeps its ready from arriving before the case transport has
                // subscribed (conformance/README.md, "Late attachment").
                try
                {
                    await RunOnUiAsync(async () =>
                    {
                        await bridge!.AttachForConformanceAsync(webView);
                        return true;
                    });
                }
                catch (Exception error)
                {
                    // An attach the Runtime refuses (it lacks an interface the
                    // bridge needs) fails this page like the beforeLoad setup
                    // above does, instead of ending the suite before it writes
                    // the report.
                    return new Failed($"The page could not be set up: {error.Message}");
                }

                DateTime attachDeadline = loadedAt.AddMilliseconds(attachDeadlineMs);
                while (true)
                {
                    PageState? pageState = await ReadStateOrNullAsync(webView);
                    if (pageState?.Transport == "found") break;
                    if (DateTime.UtcNow >= attachDeadline)
                    {
                        return new Failed("The case transport never found the platform transport");
                    }
                    await Task.Delay(PollMs);
                }
                await RunOnUiAsync(() =>
                {
                    bridge!.SendReadyForConformance();
                    return Task.FromResult(true);
                });
            }

            DateTime deadline = loadedAt.AddMilliseconds(deadlineMs);
            while (true)
            {
                PageState? pageState;
                try
                {
                    pageState = await ReadStateOrNullAsync(webView);
                }
                catch (InvalidOperationException error)
                {
                    return new Failed(error.Message);
                }
                if (pageState is { Done: true })
                {
                    return pageState.Results is not null
                        ? new Reported(pageState)
                        : new Failed($"The page failed: {pageState.Error ?? "no report"}");
                }
                if (DateTime.UtcNow >= deadline)
                {
                    return new Failed($"The page did not report within {deadlineMs} ms");
                }
                await Task.Delay(PollMs);
            }
        }
        catch (InvalidOperationException error)
        {
            return new Failed(error.Message);
        }
        finally
        {
            await RunOnUiAsync(async () =>
            {
                bridge?.Detach();
                try
                {
                    controller.Close();
                }
                catch (Exception)
                {
                    // Best effort: the page is ending anyway.
                }
                return true;
            });
        }
    }

    /// <summary>
    /// Reads `globalThis.__slimbridgeConformance`, or `null` while the page has
    /// not set it. The script returns an object (or `null`); WebView2
    /// serializes it to JSON text, which <see cref="ParseState"/> reads.
    /// </summary>
    private async Task<PageState?> ReadStateOrNullAsync(CoreWebView2 webView)
    {
        string? text;
        try
        {
            text = await RunOnUiAsync(() => webView.ExecuteScriptAsync(ReadStateSource))
                .WaitAsync(TimeSpan.FromMilliseconds(EvaluateTimeoutMs));
        }
        catch (TimeoutException)
        {
            // The page may be busy: the poll reads it again until its deadline.
            return null;
        }
        return text is null or "null" ? null : ParseState(text);
    }

    private static PageState ParseState(string text)
    {
        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = JsonMaxDepth });
        }
        catch (JsonException error)
        {
            throw new InvalidOperationException($"The page state is not valid JSON: {error.Message}");
        }
        using (document)
        {
            JsonElement state = document.RootElement;
            if (state.ValueKind != JsonValueKind.Object)
            {
                throw new InvalidOperationException("The page state is not an object");
            }
            bool done = state.TryGetProperty("done", out JsonElement doneElement) && doneElement.ValueKind == JsonValueKind.True;
            string? transport = StringMember(state, "transport");
            string? error = StringMember(state, "error");
            string? startedAt = StringMember(state, "startedAt");

            List<CaseResult>? results = null;
            if (state.TryGetProperty("results", out JsonElement resultsElement) && resultsElement.ValueKind == JsonValueKind.Array)
            {
                results = [];
                int index = 0;
                foreach (JsonElement item in resultsElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object)
                    {
                        throw new InvalidOperationException($"Result {index} of the page is not an object");
                    }
                    string? id = StringMember(item, "id");
                    string? status = StringMember(item, "status");
                    string? resultText = StringMember(item, "text");
                    if (id is null || status is null || resultText is null)
                    {
                        throw new InvalidOperationException($"Result {index} of the page has no id, status, or text");
                    }
                    results.Add(new CaseResult(id, status, resultText));
                    index++;
                }
            }

            List<FreshEntry> fresh = [];
            if (state.TryGetProperty("fresh", out JsonElement freshElement) && freshElement.ValueKind == JsonValueKind.Array)
            {
                foreach (JsonElement item in freshElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object)
                    {
                        throw new InvalidOperationException("A fresh entry of the page is not an object");
                    }
                    string? id = StringMember(item, "id");
                    if (id is null)
                    {
                        throw new InvalidOperationException("A fresh entry of the page has no id");
                    }
                    string attach = StringMember(item, "attach") ?? "beforeLoad";
                    int attachDelayMs = IntMember(item, "attachDelayMs") ?? 0;
                    int timeoutMs = IntMember(item, "timeoutMs") ?? DefaultCaseTimeoutMs;
                    fresh.Add(new FreshEntry(id, attach, attachDelayMs, timeoutMs));
                }
            }
            return new PageState(done, transport, startedAt, results, fresh, error);
        }
    }

    private static string? StringMember(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement value) && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    private static int? IntMember(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out int result)
            ? result
            : null;

    /// <summary>Every case's id and effective timeout, read from the case files.</summary>
    public IReadOnlyList<CaseInfo> Cases()
    {
        var cases = new List<CaseInfo>();
        foreach (string file in Directory.EnumerateFiles(CasesDirectory, "*.json", SearchOption.AllDirectories).Order(StringComparer.Ordinal))
        {
            string text;
            try
            {
                text = File.ReadAllText(file);
            }
            catch (IOException)
            {
                continue;
            }
            // The platform's JSON parser, not the protocol's (see
            // CaseFileMaxDepth). A case file that cannot be read keeps the
            // default timeout, and a file without an id is not a case: the id
            // check in the test then notices whatever went missing.
            string id = "";
            int timeoutMs = DefaultCaseTimeoutMs;
            try
            {
                using JsonDocument document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = JsonMaxDepth });
                JsonElement root = document.RootElement;
                if (root.ValueKind == JsonValueKind.Object)
                {
                    id = StringMember(root, "id") ?? "";
                    timeoutMs = IntMember(root, "timeoutMs") ?? DefaultCaseTimeoutMs;
                }
            }
            catch (JsonException)
            {
                continue;
            }
            if (id.Length == 0) continue;
            cases.Add(new CaseInfo(id, timeoutMs));
        }
        return cases;
    }

    /// <summary>
    /// What is wrong with the result ids of a report, compared with the case
    /// ids: every case must have exactly one result, and every result must
    /// belong to a case. Empty when the ids match.
    /// </summary>
    public IReadOnlyList<string> IdProblems(IReadOnlyList<string> resultIds, IReadOnlyList<string> expected)
    {
        var counts = new Dictionary<string, int>();
        foreach (string id in resultIds)
        {
            counts[id] = counts.GetValueOrDefault(id) + 1;
        }
        HashSet<string> expectedSet = expected.ToHashSet(StringComparer.Ordinal);
        var problems = new List<string>();
        foreach (string id in expected.Order(StringComparer.Ordinal))
        {
            if (!counts.ContainsKey(id)) problems.Add($"{id}: the report has no result for this case");
        }
        foreach ((string id, int count) in counts.OrderBy(pair => pair.Key, StringComparer.Ordinal))
        {
            if (!expectedSet.Contains(id)) problems.Add($"{id}: the report has a result for no known case");
            else if (count > 1) problems.Add($"{id}: the report has {count} results for this case");
        }
        return problems;
    }

    private static string FailedResultText(string id, string message, long durationMs) =>
        $"{{\"id\":{Quote(id)},\"status\":\"fail\",\"durationMs\":{durationMs},\"failure\":{{\"step\":null,\"message\":{Quote(message)}}}}}";

    private static string BuildReport(string startedAt, IEnumerable<string> results)
    {
        string versions = string.Join(",", Bridge.ProtocolVersions);
        string capabilities = string.Join(",", Capabilities);
        return "{" +
            "\"format\":1," +
            $"\"platform\":{Quote(Platform)}," +
            $"\"implementation\":{{\"name\":{Quote(ImplementationName)}}}," +
            $"\"protocolVersions\":[{versions}]," +
            $"\"capabilities\":[{capabilities}]," +
            $"\"startedAt\":{Quote(startedAt)}," +
            $"\"results\":[{string.Join(",", results)}]" +
            "}";
    }

    /// <summary>A JSON string literal, as System.Text.Json writes it.</summary>
    private static string Quote(string value) => JsonSerializer.Serialize(value);

    private static long ElapsedMs(DateTime started) => (long)(DateTime.UtcNow - started).TotalMilliseconds;

    private static string UtcNow() =>
        DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);

    /// <summary>Shuts the host down.</summary>
    public async Task DisposeAsync()
    {
        if (_uiThread.IsAlive)
        {
            _form.BeginInvoke(Application.Exit);
            _uiThread.Join(TimeSpan.FromSeconds(10));
        }
        try
        {
            Directory.Delete(_userDataFolder, recursive: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // Best effort: the Runtime may still hold a file after the pages
            // close — its BrowserMetrics store stays memory-mapped for a
            // moment, so the recursive delete fails with access denied — and
            // the temp directory cleans it up. Cleanup must never throw: the
            // suite's report is written before this runs.
        }
    }

    /// <summary>Runs <paramref name="action"/> on the UI thread and awaits its result.</summary>
    private Task<T> RunOnUiAsync<T>(Func<Task<T>> action)
    {
        var result = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        _form.BeginInvoke(async () =>
        {
            try
            {
                result.TrySetResult(await action());
            }
            catch (Exception error)
            {
                result.TrySetException(error);
            }
        });
        return result.Task;
    }

    /// <summary>
    /// Queues every post on the UI thread's message queue, so that an await
    /// started there resumes there: the WebView2 objects may only be touched
    /// on the thread that created them.
    /// </summary>
    private sealed class UiSynchronizationContext : SynchronizationContext
    {
        private readonly Control _control;

        public UiSynchronizationContext(Control control) => _control = control;

        public override void Post(SendOrPostCallback d, object? state) => _control.BeginInvoke(() => d(state));

        public override void Send(SendOrPostCallback d, object? state)
        {
            if (_control.InvokeRequired)
            {
                _control.Invoke(d, state);
            }
            else
            {
                // Never block on the thread that would have to run it.
                d(state);
            }
        }
    }

    /// <summary>
    /// Reads the runner page's state as an object (or `null`); WebView2
    /// serializes the result to JSON text. Mirrors the Android harness's
    /// readStateSource: each result keeps its JSON text, written into the
    /// report unchanged.
    /// </summary>
    private const string ReadStateSource = """
        (function () {
          var s = globalThis.__slimbridgeConformance;
          if (!s) return null;
          if (!s.done) return { done: false, transport: s.transport };
          var r = s.report;
          return {
            done: true,
            transport: s.transport,
            error: s.error === undefined ? null : String(s.error),
            startedAt: r ? r.startedAt : null,
            results: r ? r.results.map(function (x) {
              return {
                id: x.id,
                status: x.status,
                message: x.failure ? String(x.failure.message) : null,
                step: x.failure ? String(x.failure.step) : null,
                text: JSON.stringify(x),
              };
            }) : null,
            fresh: (s.fresh || []).map(function (e) {
              var native = (e.setup && e.setup.native) || {};
              return {
                id: e.id,
                attach: native.attach || 'beforeLoad',
                attachDelayMs: native.attachDelayMs || 0,
                timeoutMs: e.timeoutMs,
              };
            }),
          };
        })()
        """;
}
