using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>
/// Parsing, normalization, and matching of origins for the per-module
/// allowlist (#44), mirroring the Android OriginTest.kt and the Apple
/// OriginTests.swift.
/// </summary>
public class OriginTests
{
    private static string? Describe(string text) => WebOrigin.Parse(text)?.ToString();

    private static WebOrigin Origin(string scheme, string host, int? port = null) =>
        WebOrigin.FromParts(scheme, host, port) ?? throw new InvalidOperationException($"{scheme}://{host} is not an origin");

    [Theory]
    [InlineData("https://app.example", "https://app.example")]
    [InlineData("https://app.example/", "https://app.example")]
    [InlineData("HTTPS://App.EXAMPLE:443", "https://app.example")]
    [InlineData("http://app.example:80", "http://app.example")]
    [InlineData("http://app.example:8080", "http://app.example:8080")]
    [InlineData("https://app.example:80", "https://app.example:80")]
    [InlineData("slimbridge-test://app", "slimbridge-test://app")]
    [InlineData("http://127.0.0.1:3000", "http://127.0.0.1:3000")]
    [InlineData("http://[::1]:8080", "http://[::1]:8080")]
    [InlineData("https://[::1]:443/", "https://[::1]")]
    [InlineData("http://app.example:65535", "http://app.example:65535")]
    // Leading zeros do not change the port.
    [InlineData("https://app.example:000443", "https://app.example")]
    [InlineData("http://app.example:08080", "http://app.example:8080")]
    [InlineData("http://app.example:0000000000065535", "http://app.example:65535")]
    [InlineData("http://[::1]:0080", "http://[::1]")]
    public void ParsesAndNormalizesAllowlistEntries(string entry, string expected) =>
        Assert.Equal(expected, Describe(entry));

    [Fact]
    public void LowercasesTheHostsOfEveryScheme()
    {
        // Chromium lowercases the host of every origin it reports, custom
        // schemes included, so entries are compared in lowercase too.
        Assert.Equal("slimbridge-test://app", Describe("SlimBridge-Test://APP"));
        Assert.Equal("https://app.example", Describe("HTTPS://APP.example"));

        var rule = OriginRule.Parse(AllowedOrigins.Origins("slimbridge-test://App"));
        Assert.True(rule.Allows(Origin("slimbridge-test", "app")));
        Assert.False(rule.Allows(Origin("slimbridge-test", "other")));

        var special = OriginRule.Parse(AllowedOrigins.Origins("https://app.example"));
        Assert.True(special.Allows(Origin("https", "APP.example", 443)));
    }

    [Fact]
    public void KeepsInternationalizedHostsInTheirAsciiForm()
    {
        // Chromium reports the ASCII (Punycode) form.
        Assert.Equal("https://xn--bcher-kva.example", Describe("https://xn--bcher-kva.example"));
        Assert.Equal(Origin("https", "xn--bcher-kva.example", 8443), WebOrigin.Parse("https://XN--Bcher-KVA.example:8443/"));
        Assert.Null(WebOrigin.Parse("https://b\u00fccher.example"));
    }

    [Fact]
    public void CanonicalizesIPv6Hosts()
    {
        Assert.Equal("http://[::1]:8080", Describe("http://[0:0:0:0:0:0:0:1]:8080"));
        Assert.Equal("https://[2001:db8::1:0:0:1]", Describe("https://[2001:DB8:0000:0:1:0:0:1]"));
        Assert.Equal("https://[::ffff:c0a8:1]", Describe("https://[::ffff:192.168.0.1]"));

        var rule = OriginRule.Parse(AllowedOrigins.Origins("http://[0:0:0:0:0:0:0:1]:8080"));
        Assert.True(rule.Allows(Origin("http", "[::1]", 8080)));
        Assert.True(rule.Allows(Origin("http", "::1", 8080)));
        Assert.False(rule.Allows(Origin("http", "::2", 8080)));
    }

    [Theory]
    [InlineData("::", "::")]
    [InlineData("::1", "::1")]
    [InlineData("1::", "1::")]
    [InlineData("1:0:0:0:0:0:0:0", "1::")]
    [InlineData("1:0:0:2:0:0:0:3", "1:0:0:2::3")]
    [InlineData("1:0:0:2:0:0:3:4", "1::2:0:0:3:4")]
    [InlineData("1:0:2:3:4:5:6:7", "1:0:2:3:4:5:6:7")]
    [InlineData("0001:02:003:4:5:6:7:8", "1:2:3:4:5:6:7:8")]
    [InlineData("::0.0.0.1", "::1")]
    [InlineData("1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304")]
    public void SerializesIPv6Addresses(string text, string expected) =>
        Assert.Equal(expected, WebOrigin.SerializeIPv6(text));

    [Theory]
    [InlineData(":")]
    [InlineData(":1")]
    [InlineData("1:")]
    [InlineData("1::2::3")]
    [InlineData("1:2:3:4:5:6:7")]
    [InlineData("1:2:3:4:5:6:7:8:9")]
    [InlineData("1:2:3:4:5:6:7::8")]
    [InlineData("12345::")]
    [InlineData("::1.2.3")]
    [InlineData("::1.2.3.4.5")]
    [InlineData("::1.2.3.256")]
    [InlineData("::01.2.3.4")]
    [InlineData("1:2:3:4:5:6:7:1.2.3.4")]
    [InlineData("::1.2.3.4:5")]
    public void RejectsInvalidIPv6Addresses(string text) => Assert.Null(WebOrigin.SerializeIPv6(text));

    [Fact]
    public void CanonicalizesIPv4Hosts()
    {
        Assert.Equal("http://127.0.0.1:3000", Describe("http://127.1:3000"));
        Assert.Equal("http://127.0.0.1", Describe("http://0x7F.0.0.1"));
        Assert.Equal("https://127.0.0.1", Describe("https://0177.0.0.1/"));
        Assert.Equal("ws://127.0.0.1", Describe("ws://2130706433"));
        // Other schemes have opaque hosts, which are not parsed as IPv4 addresses.
        Assert.Equal("slimbridge-test://127.1", Describe("slimbridge-test://127.1"));

        var rule = OriginRule.Parse(AllowedOrigins.Origins("http://127.1:3000"));
        Assert.True(rule.Allows(Origin("http", "127.0.0.1", 3000)));
        Assert.False(rule.Allows(Origin("http", "127.0.0.2", 3000)));
    }

    [Theory]
    [InlineData("1.2.3.4", "1.2.3.4")]
    [InlineData("127.1", "127.0.0.1")]
    [InlineData("127.0.1", "127.0.0.1")]
    [InlineData("192.168.257", "192.168.1.1")]
    [InlineData("2130706433", "127.0.0.1")]
    [InlineData("0x7F000001", "127.0.0.1")]
    [InlineData("0x7f.1", "127.0.0.1")]
    [InlineData("0177.0.0.1", "127.0.0.1")]
    [InlineData("010.0x10.0", "8.16.0.0")]
    [InlineData("127.0.0.1.", "127.0.0.1")]
    [InlineData("0x", "0.0.0.0")]
    [InlineData("0", "0.0.0.0")]
    [InlineData("255.255.255.255", "255.255.255.255")]
    public void SerializesIPv4Addresses(string text, string expected) =>
        Assert.Equal(expected, WebOrigin.SerializeIPv4(text));

    [Theory]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("1..2")]
    [InlineData("1.2.3.4.5")]
    [InlineData("256.0.0.1")]
    [InlineData("1.2.3.256")]
    [InlineData("1.2.65536")]
    [InlineData("4294967296")]
    [InlineData("99999999999999999999999")]
    [InlineData("09.1.1.1")]
    [InlineData("0x1g")]
    [InlineData("app.123")]
    [InlineData("1.2.3.4..")]
    public void RejectsInvalidIPv4Addresses(string text) => Assert.Null(WebOrigin.SerializeIPv4(text));

    [Theory]
    [InlineData("")]
    [InlineData("app.example")]
    [InlineData("https://")]
    [InlineData("https://app.example/path")]
    [InlineData("https://app.example?q=1")]
    [InlineData("https://app.example#top")]
    [InlineData("https://user@app.example")]
    [InlineData("https://user:pw@app.example")]
    [InlineData("https://app.example:0")]
    [InlineData("https://*.app.example")]
    [InlineData("*")]
    [InlineData("about:blank")]
    [InlineData("mailto:a@app.example")]
    // Explicit ports must be digits in 1...65535.
    [InlineData("https://app.example:")]
    [InlineData("https://app.example:65536")]
    [InlineData("https://app.example:00")]
    [InlineData("https://app.example:0065536")]
    [InlineData("https://app.example:99999999999999999999")]
    [InlineData("https://app.example:-1")]
    [InlineData("https://app.example:+443")]
    [InlineData("https://app.example:44a")]
    [InlineData("https://app.example:%34%34%33")]
    [InlineData("http://[::1]:")]
    [InlineData("http://[::1]:99999999999999999999")]
    // Invalid IPv6 addresses, and bracketed hosts that are not IPv6 addresses.
    [InlineData("http://[1::2::3]")]
    [InlineData("http://[1:2:3]")]
    [InlineData("https://[abcd]")]
    [InlineData("https://[123]")]
    [InlineData("https://[:::]")]
    // Hosts of special schemes that end in a number but are not valid IPv4 addresses.
    [InlineData("http://256.0.0.1")]
    [InlineData("http://1.2.3.4.5")]
    [InlineData("https://app.123")]
    [InlineData("https://09.0.0.1")]
    // Percent-encoded hosts.
    [InlineData("https://app%2Eexample")]
    [InlineData("https://%61pp.example")]
    public void RejectsEntriesThatAreNotOrigins(string entry) => Assert.Null(WebOrigin.Parse(entry));

    [Theory]
    [InlineData("https://app.example/", "https://app.example")]
    [InlineData("https://app.example/index.html?q=1#top", "https://app.example")]
    [InlineData("https://app.example:443/path", "https://app.example")]
    [InlineData("http://localhost:3000/", "http://localhost:3000")]
    [InlineData("https://user:pw@app.example/", "https://app.example")]
    [InlineData("https://app.example?q=1", "https://app.example")]
    [InlineData("https://app.example#top", "https://app.example")]
    [InlineData("http://[::1]:8080/page", "http://[::1]:8080")]
    [InlineData("app://Local/index.html", "app://local")]
    [InlineData("https://app.example:000443/", "https://app.example")]
    public void TakesTheOriginOfADocumentUrl(string url, string expected) =>
        Assert.Equal(expected, WebOrigin.FromDocumentUrl(url)?.ToString());

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("about:blank")]
    [InlineData("data:text/html,<p>hi</p>")]
    [InlineData("file:///C:/app/index.html")]
    // A file URL is opaque with a (UNC) host too, so an exact entry never matches it.
    [InlineData("file://server/share/index.html")]
    [InlineData("FILE://server/share/index.html")]
    [InlineData("file://localhost/C:/app/index.html")]
    [InlineData("blob:https://app.example/0b4c6ef0-0000-4000-8000-000000000000")]
    [InlineData("https:///path")]
    [InlineData("https://app.example:0/")]
    public void TreatsOtherDocumentUrlsAsOpaque(string? url) => Assert.Null(WebOrigin.FromDocumentUrl(url));

    [Fact]
    public void CreatesOriginsFromParts()
    {
        Assert.Equal(WebOrigin.Parse("https://app.example"), WebOrigin.FromParts("https", "app.example", null));
        Assert.Equal(WebOrigin.Parse("https://app.example"), WebOrigin.FromParts("https", "app.example", 443));
        Assert.Equal("http://app.example:8080", WebOrigin.FromParts("http", "app.example", 8080)?.ToString());
        Assert.Equal(WebOrigin.FromParts("http", "[::1]", 8080), WebOrigin.FromParts("http", "::1", 8080));
        // Opaque origins.
        Assert.Null(WebOrigin.FromParts("", "", null));
        Assert.Null(WebOrigin.FromParts("file", "", null));
    }

    [Fact]
    public void RulesMatchExactOrigins()
    {
        var rule = OriginRule.Parse(AllowedOrigins.Origins("https://app.example", "http://localhost:3000"));
        Assert.True(rule.Allows(Origin("https", "app.example")));
        Assert.True(rule.Allows(Origin("http", "localhost", 3000)));
        Assert.False(rule.Allows(Origin("http", "app.example")));
        Assert.False(rule.Allows(Origin("https", "www.app.example")));
        Assert.False(rule.Allows(Origin("https", "app.example", 8443)));
        Assert.False(rule.Allows(Origin("http", "localhost")));
        Assert.False(rule.Allows(null));

        var empty = OriginRule.Parse(AllowedOrigins.Origins(Array.Empty<string>()));
        Assert.False(empty.Allows(Origin("https", "app.example")));

        var any = OriginRule.Parse(AllowedOrigins.AnyOrigin);
        Assert.True(any.Allows(Origin("https", "evil.example")));
        Assert.True(any.Allows(null));
    }

    [Fact]
    public void ExactFileEntriesNeverMatchFileDocuments()
    {
        // `file://server` parses as an entry (as on Android and Apple), but a
        // file document has an opaque origin, so only AllowedOrigins.AnyOrigin allows it.
        var rule = OriginRule.Parse(AllowedOrigins.Origins("file://server"));
        Assert.False(rule.Allows(WebOrigin.FromDocumentUrl("file://server/share/index.html")));
        Assert.True(OriginRule.Parse(AllowedOrigins.AnyOrigin).Allows(WebOrigin.FromDocumentUrl("file://server/share/index.html")));
    }

    [Fact]
    public void RulesRejectInvalidEntries()
    {
        Assert.Equal("app.example",
            Assert.Throws<BridgeOriginException>(() => OriginRule.Parse(AllowedOrigins.Origins("https://app.example", "app.example"))).Entry);
        Assert.Throws<BridgeOriginException>(() => OriginRule.Parse(AllowedOrigins.Origins("https://app.example:99999999999999999999")));
    }

    [Fact]
    public void AllowedOriginsCopiesItsEntries()
    {
        var entries = new List<string> { "https://app.example" };
        AllowedOrigins allowed = AllowedOrigins.Origins(entries);
        entries.Add("https://evil.example");
        var rule = OriginRule.Parse(allowed);
        Assert.False(rule.Allows(Origin("https", "evil.example")));
        Assert.Throws<ArgumentNullException>(() => AllowedOrigins.Origins((IEnumerable<string>)null!));
        Assert.Throws<ArgumentNullException>(() => AllowedOrigins.Origins(new string[] { null! }));
    }

    [Theory]
    [InlineData("math", true)]
    [InlineData("myModule2", true)]
    [InlineData("", false)]
    [InlineData("Math", false)]
    [InlineData("math.add", false)]
    [InlineData("my-module", false)]
    [InlineData("2math", false)]
    public void ValidatesModuleNames(string module, bool valid) =>
        Assert.Equal(valid, ProtocolRules.IsValidModuleName(module));

    [Fact]
    public void TakesTheModuleOfAName()
    {
        Assert.Equal("math", ProtocolRules.ModuleOf("math.add"));
        Assert.Equal("a", ProtocolRules.ModuleOf("a.b.c"));
    }
}
