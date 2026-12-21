//
// The injectable JS shim, embedded as a resource of the core (windows/README.md, "JS shim").
//

using System.Reflection;
using System.Text;

namespace ProjectFlora.SlimBridge;

/// <summary>Reads the shim that js/ generates into the core's resources.</summary>
internal static class Shim
{
    /// <summary>
    /// The resource name: the Windows entry of <c>SHIM_COPIES</c> in
    /// js/scripts/shim-build.ts, under the root namespace.
    /// </summary>
    private const string ResourcePath = "ProjectFlora.SlimBridge.Resources.slimbridge.js";

    private static string? _source;

    /// <summary>The shim's text, read once.</summary>
    public static string Load() => _source ??= Read();

    private static string Read()
    {
        using Stream stream =
            Assembly.GetExecutingAssembly().GetManifestResourceStream(ResourcePath)
            ?? throw new InvalidOperationException($"The embedded shim resource {ResourcePath} is missing; run npm run build:shim in js/");
        using var reader = new StreamReader(stream, Encoding.UTF8);
        return reader.ReadToEnd();
    }
}
