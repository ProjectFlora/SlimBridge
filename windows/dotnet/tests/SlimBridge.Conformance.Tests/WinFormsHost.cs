using Microsoft.Web.WebView2.Core;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Hosts the suite's web views in a hidden WinForms window, like the
/// integration tests' WebView2Fixture: a dedicated STA thread with a message
/// pump, because every WebView2 and Bridge call must run on the thread that
/// owns the web view.
/// </summary>
internal sealed class WinFormsHost : IConformanceHost, IAsyncDisposable
{
    private Thread _uiThread = null!;
    private Form _form = null!;
    private readonly TaskCompletionSource<bool> _loopRunning = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private string _userDataFolder = null!;
    private CoreWebView2Environment _environment = null!;

    public string Platform => "windows";

    public string ImplementationName => "SlimBridge Windows adapter";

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
        var options = new CoreWebView2EnvironmentOptions
        {
            AdditionalBrowserArguments = ConformanceHarness.BrowserArguments,
        };
        _environment = await RunOnUiAsync(() => CoreWebView2Environment.CreateAsync(null, _userDataFolder, options));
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

    public async Task<(CoreWebView2 WebView, Action Close)> CreateWebViewAsync()
    {
        CoreWebView2Controller controller = await _environment.CreateCoreWebView2ControllerAsync(_form.Handle);
        // Read here, on the STA thread that created the controller: on another
        // thread, the COM cast of the getter fails with E_NOINTERFACE.
        return (controller.CoreWebView2, controller.Close);
    }

    /// <summary>Shuts the host down.</summary>
    public async ValueTask DisposeAsync()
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
    public Task<T> RunOnUiAsync<T>(Func<Task<T>> action)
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
}
