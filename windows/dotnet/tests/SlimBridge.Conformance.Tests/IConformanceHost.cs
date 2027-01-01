using Microsoft.Web.WebView2.Core;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Where the conformance suite runs: the UI framework that owns the web views,
/// and their thread.
/// </summary>
internal interface IConformanceHost
{
    /// <summary>The `platform` of the report.</summary>
    string Platform { get; }

    /// <summary>The `implementation` name of the report.</summary>
    string ImplementationName { get; }

    /// <summary>
    /// Runs <paramref name="action"/> on the thread that owns the web views,
    /// and awaits its result.
    /// </summary>
    Task<T> RunOnUiAsync<T>(Func<Task<T>> action);

    /// <summary>
    /// Creates a web view, and returns it with the action that closes it. Both
    /// this method and the action run on the thread that owns the web views.
    /// </summary>
    Task<(CoreWebView2 WebView, Action Close)> CreateWebViewAsync();
}
