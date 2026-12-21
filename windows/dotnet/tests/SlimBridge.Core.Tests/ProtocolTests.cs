using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>The name, ID, and size rules of spec sections 7, 8, and 10.</summary>
public class ProtocolTests
{
    [Theory]
    [InlineData("device.getInfo")]
    [InlineData("a.b")]
    [InlineData("camera.takePhoto2")]
    [InlineData("my.module.withMany.segments")]
    public void AcceptsValidNames(string name) => Assert.True(ProtocolRules.IsValidName(name));

    [Theory]
    [InlineData("")]
    [InlineData("getInfo")]           // one segment
    [InlineData("Device.getInfo")]    // segment does not start lowercase
    [InlineData("device.getInfo!")]
    [InlineData("device.")]
    [InlineData(".getInfo")]
    [InlineData("device..get")]
    [InlineData("device.Get-Info")]
    [InlineData("1device.getInfo")]
    public void RejectsInvalidNames(string name) => Assert.False(ProtocolRules.IsValidName(name));

    [Fact]
    public void NamesAreAtMost128Characters()
    {
        string name = "a." + new string('b', 126);
        Assert.Equal(128, name.Length);
        Assert.True(ProtocolRules.IsValidName(name));
        Assert.False(ProtocolRules.IsValidName(name + "c"));
    }

    [Theory]
    [InlineData("js-1")]
    [InlineData("!")]
    [InlineData("native-42")]
    public void AcceptsValidIds(string id) => Assert.True(ProtocolRules.IsValidId(id));

    [Theory]
    [InlineData("")]
    [InlineData("with space")]
    [InlineData("with\ttab")]
    [InlineData("é")]
    public void RejectsInvalidIds(string id) => Assert.False(ProtocolRules.IsValidId(id));

    [Fact]
    public void IdsAreAtMost64Characters()
    {
        Assert.True(ProtocolRules.IsValidId(new string('x', 64)));
        Assert.False(ProtocolRules.IsValidId(new string('x', 65)));
    }

    [Fact]
    public void TheReservedPrefixIsTheSlimbridgeModule()
    {
        Assert.Equal("slimbridge.", ProtocolRules.ReservedPrefix);
        Assert.StartsWith(ProtocolRules.ReservedPrefix, "slimbridge.hello");
        Assert.False("slimbridges.hello".StartsWith(ProtocolRules.ReservedPrefix, StringComparison.Ordinal));
    }

    [Fact]
    public void TheMinimumSizeLimitIsOneMiB() => Assert.Equal(1_048_576, ProtocolRules.MinimumMaxMessageSize);

    [Theory]
    [InlineData("", 0)]
    [InlineData("abc", 3)]
    [InlineData("あ", 3)]
    [InlineData("€", 3)]
    [InlineData("😀", 4)]
    [InlineData("あ€😀", 10)]
    public void MeasuresUtf8Size(string text, long expected) => Assert.Equal(expected, ProtocolRules.Utf8Size(text));

    [Fact]
    public void LoneSurrogateCountsAsThreeBytes() => Assert.Equal(3, ProtocolRules.Utf8Size("\ud800"));

    [Fact]
    public void TheSupportedVersionsAreVersionOne() => Assert.Equal(new[] { 1 }, ProtocolRules.SupportedVersions);
}
