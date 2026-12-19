// Verifies that a portable PDB carries a Source Link record whose documents
// mapping contains an expected URL. The Windows publish dry-run runs it on
// every package's PDB (#46), so a symbol package that nuget.org would reject
// or that a debugger could not use fails before any real publish.
//
// Usage: dotnet run scripts/verify-sourcelink.cs -- <pdb-path> <url>
//
// The Source Link record is the CustomDebugInformation with the Source Link
// kind GUID on the module definition (the same record Roslyn and the runtime
// read); its blob is a JSON document of the form
// {"documents": {"<path pattern>": "<url pattern>"}}. A file that is not a
// portable PDB never reaches the record check: reading its metadata fails,
// which is what a text file named .pdb would hit.

using System.Reflection.Metadata;
using System.Text;
using System.Text.Json;

if (args.Length != 2)
{
    Console.Error.WriteLine("usage: verify-sourcelink <pdb-path> <url>");
    return 2;
}

var pdbPath = args[0];
var expectedUrl = args[1];

// The provider memory-maps the file through the stream it opens; closing
// that stream here would break the reader, so it stays open until the
// process ends.
MetadataReaderProvider provider;
try
{
    provider = MetadataReaderProvider.FromPortablePdbStream(File.OpenRead(pdbPath));
}
catch (Exception e) when (e is BadImageFormatException or InvalidDataException or IOException)
{
    Console.Error.WriteLine($"{pdbPath} is not a readable portable PDB: {e.Message}");
    return 1;
}

using (provider)
{
    // FromPortablePdbStream validates lazily: the metadata header check runs
    // when the reader is created, so a text file named .pdb fails here.
    MetadataReader reader;
    try
    {
        reader = provider.GetMetadataReader();
    }
    catch (Exception e) when (e is BadImageFormatException or InvalidDataException)
    {
        Console.Error.WriteLine($"{pdbPath} is not a readable portable PDB: {e.Message}");
        return 1;
    }

    // The Source Link kind GUID ({CC110556-A091-4D38-9FEC-25AB9A351A6A}), the
    // same constant the runtime's PortablePdbSymbolReader matches on.
    var sourceLinkKind = new Guid("CC110556-A091-4D38-9FEC-25AB9A351A6A");
    var record = default(CustomDebugInformation);
    var found = false;
    foreach (var handle in reader.GetCustomDebugInformation(EntityHandle.ModuleDefinition))
    {
        var candidate = reader.GetCustomDebugInformation(handle);
        if (reader.GetGuid(candidate.Kind) == sourceLinkKind)
        {
            record = candidate;
            found = true;
            break;
        }
    }

    if (!found || record.Value.IsNil)
    {
        Console.Error.WriteLine($"{pdbPath} has no Source Link record");
        return 1;
    }

    var json = Encoding.UTF8.GetString(reader.GetBlobBytes(record.Value));
    JsonDocument document;
    try
    {
        document = JsonDocument.Parse(json);
    }
    catch (JsonException e)
    {
        Console.Error.WriteLine($"{pdbPath} has a Source Link record that is not valid JSON: {e.Message}");
        return 1;
    }

    using (document)
    {
        if (document.RootElement.ValueKind != JsonValueKind.Object
            || !document.RootElement.TryGetProperty("documents", out var documents)
            || documents.ValueKind != JsonValueKind.Object)
        {
            Console.Error.WriteLine($"{pdbPath} has a Source Link record without a documents mapping");
            return 1;
        }

        foreach (var mapping in documents.EnumerateObject())
        {
            if (mapping.Value.ValueKind == JsonValueKind.String
                && mapping.Value.GetString()!.Contains(expectedUrl, StringComparison.Ordinal))
            {
                Console.WriteLine($"{pdbPath} maps its sources to {expectedUrl}");
                return 0;
            }
        }
    }

    Console.Error.WriteLine($"{pdbPath} has no Source Link mapping for {expectedUrl}");
    return 1;
}
