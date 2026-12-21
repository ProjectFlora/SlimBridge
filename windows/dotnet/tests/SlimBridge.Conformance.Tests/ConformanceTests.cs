using System.Text.Json;
using Xunit;

namespace SlimBridge.Conformance.Tests;

/// <summary>
/// Runs the conformance suite (conformance/README.md) in a real WebView2
/// against the Windows adapter, and fails once per failed case.
///
/// CI runs it in the `ci-conformance` workflow on windows-latest, with the
/// report written to the file <see cref="ReportPathVariable"/> names,
/// validated, and uploaded as `conformance-report-windows.json`.
/// </summary>
public class ConformanceTests
{
    /// <summary>The environment variable that names the file to write the report to.</summary>
    public const string ReportPathVariable = "SLIMBRIDGE_CONFORMANCE_REPORT";

    [Fact]
    public async Task Suite()
    {
        var harness = new ConformanceHarness();
        await harness.InitializeAsync();
        string report;
        try
        {
            report = await harness.RunSuiteAsync();
            // Write the report as soon as the suite returns and before the
            // teardown, so CI can validate and upload it even when cases fail
            // or the teardown throws (it is the record of what failed).
            string? path = Environment.GetEnvironmentVariable(ReportPathVariable);
            if (!string.IsNullOrEmpty(path))
            {
                File.WriteAllText(path, report);
            }
        }
        finally
        {
            await harness.DisposeAsync();
        }

        using JsonDocument document = JsonDocument.Parse(
            report, new JsonDocumentOptions { MaxDepth = ConformanceHarness.JsonMaxDepth });
        JsonElement root = document.RootElement;
        Assert.True(root.ValueKind == JsonValueKind.Object, "The report is not a JSON object");

        List<string> resultIds = [];
        List<string> failures = [];
        if (root.TryGetProperty("results", out JsonElement results) && results.ValueKind == JsonValueKind.Array)
        {
            foreach (JsonElement item in results.EnumerateArray())
            {
                string id = item.TryGetProperty("id", out JsonElement idElement) && idElement.ValueKind == JsonValueKind.String
                    ? idElement.GetString()!
                    : "?";
                resultIds.Add(id);
                if (item.TryGetProperty("status", out JsonElement status)
                    && status.ValueKind == JsonValueKind.String && status.GetString() == "fail")
                {
                    string message = "failed";
                    string? step = null;
                    if (item.TryGetProperty("failure", out JsonElement failure) && failure.ValueKind == JsonValueKind.Object)
                    {
                        if (failure.TryGetProperty("message", out JsonElement messageElement)
                            && messageElement.ValueKind == JsonValueKind.String)
                        {
                            message = messageElement.GetString()!;
                        }
                        if (failure.TryGetProperty("step", out JsonElement stepElement)
                            && stepElement.ValueKind == JsonValueKind.Number && stepElement.TryGetInt32(out int stepValue))
                        {
                            step = stepValue.ToString();
                        }
                    }
                    string stepText = step is null ? "" : $" (step {step})";
                    failures.Add($"{id}{stepText}: {message}");
                }
            }
        }

        Assert.NotEmpty(resultIds);

        // Every case must have exactly one result: a case that went missing
        // would otherwise pass unnoticed, as the schema allows any subset.
        List<string> expectedIds = [.. harness.Cases().Select(c => c.Id)];
        IReadOnlyList<string> problems = harness.IdProblems(resultIds, expectedIds);
        Assert.True(
            problems.Count == 0,
            "The report does not match the case set:" + Environment.NewLine + string.Join(Environment.NewLine, problems));

        Assert.True(
            failures.Count == 0,
            $"Conformance failures ({failures.Count}):" + Environment.NewLine + string.Join(Environment.NewLine, failures));
    }
}
