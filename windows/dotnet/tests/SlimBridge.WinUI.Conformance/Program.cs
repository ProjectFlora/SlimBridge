//
// The WinUI 3 platform runner of the conformance suite: a WinUI 3 app that runs
// the shared harness on its WebView2 control, writes the report to the file
// SLIMBRIDGE_CONFORMANCE_REPORT names, and exits with 0 when every case passed
// or was skipped (windows/README.md, "Conformance").
//

using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using SlimBridge.Conformance.Tests;

namespace SlimBridge.WinUI.Conformance;

internal static class Program
{
    /// <summary>Set by the app before it exits; a run that ends any other way has failed.</summary>
    internal static int ExitCode { get; set; } = 1;

    [STAThread]
    private static int Main()
    {
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(_ =>
        {
            // What the entry point generated for a XAML app does: every await
            // on the UI thread resumes there.
            SynchronizationContext.SetSynchronizationContext(
                new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            new ConformanceApp();
        });
        return ExitCode;
    }
}

/// <summary>Runs the suite once, in one window, and exits.</summary>
internal sealed partial class ConformanceApp : Application
{
    private Window? _window;

    protected override async void OnLaunched(LaunchActivatedEventArgs args)
    {
        string userDataFolder = Path.Combine(Path.GetTempPath(), "slimbridge-conformance-" + Guid.NewGuid().ToString("N"));
        try
        {
            // The WebView2 control creates its CoreWebView2 only in a shown window.
            _window = new Window { Title = "SlimBridge conformance" };
            _window.Activate();
            CoreWebView2Environment environment = await CoreWebView2Environment.CreateWithOptionsAsync(
                null,
                userDataFolder,
                new CoreWebView2EnvironmentOptions { AdditionalBrowserArguments = ConformanceHarness.BrowserArguments });

            var harness = new ConformanceHarness(new WinUIHost(_window, environment));
            // Off the UI thread, like the xUnit runner of the WinForms host.
            string report = await Task.Run(harness.RunSuiteAsync);
            string? path = Environment.GetEnvironmentVariable(ConformanceHarness.ReportPathVariable);
            if (!string.IsNullOrEmpty(path)) File.WriteAllText(path, report);

            List<string> problems = harness.Problems(report);
            foreach (string problem in problems) Console.Error.WriteLine(problem);
            Console.WriteLine(problems.Count == 0
                ? $"All {harness.Cases().Count} cases passed or were skipped."
                : $"Conformance problems: {problems.Count}");
            Program.ExitCode = problems.Count == 0 ? 0 : 1;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine(error);
        }
        try
        {
            Directory.Delete(userDataFolder, recursive: true);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            // Best effort: the Runtime may still hold a file, or never created the folder.
        }
        Exit();
    }
}

/// <summary>Hosts each web view as the content of the app's window.</summary>
internal sealed class WinUIHost(Window window, CoreWebView2Environment environment) : IConformanceHost
{
    public string Platform => "windows-winui";

    public string ImplementationName => "SlimBridge WinUI 3 adapter";

    public Task<T> RunOnUiAsync<T>(Func<Task<T>> action)
    {
        var result = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool queued = window.DispatcherQueue.TryEnqueue(async () =>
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
        if (!queued) result.TrySetException(new InvalidOperationException("The app's window is gone"));
        return result.Task;
    }

    public async Task<(CoreWebView2 WebView, Action Close)> CreateWebViewAsync()
    {
        var control = new WebView2();
        window.Content = control;
        await control.EnsureCoreWebView2Async(environment);
        return (control.CoreWebView2, control.Close);
    }
}
