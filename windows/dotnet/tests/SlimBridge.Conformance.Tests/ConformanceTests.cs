using Xunit;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Runs the conformance suite (conformance/README.md) in a real WebView2
/// against the Windows adapter, and fails once per failed case.
///
/// CI runs it in the `ci-conformance` workflow on windows-latest, with the
/// report written to the file <see cref="ConformanceHarness.ReportPathVariable"/> names,
/// validated, and uploaded as `conformance-report-windows.json`.
/// </summary>
public class ConformanceTests
{
    [Fact]
    public async Task Suite()
    {
        await using var host = new WinFormsHost();
        await host.InitializeAsync();
        var harness = new ConformanceHarness(host);
        string report = await harness.RunSuiteAsync();
        // Write the report before the assertions and the teardown, so CI can
        // validate and upload it even when cases fail or the teardown throws
        // (it is the record of what failed).
        string? path = Environment.GetEnvironmentVariable(ConformanceHarness.ReportPathVariable);
        if (!string.IsNullOrEmpty(path)) File.WriteAllText(path, report);

        List<string> problems = harness.Problems(report);
        Assert.True(
            problems.Count == 0,
            $"Conformance problems ({problems.Count}):" + Environment.NewLine + string.Join(Environment.NewLine, problems));
    }
}
