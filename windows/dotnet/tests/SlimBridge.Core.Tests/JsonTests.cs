using System.Text;
using ProjectFlora.SlimBridge;
using Xunit;

namespace SlimBridge.Core.Tests;

/// <summary>The strict JSON parser and the writer (step 2 of the plan for #42).</summary>
public class JsonTests
{
    [Theory]
    [InlineData("null")]
    [InlineData("true")]
    [InlineData("false")]
    [InlineData("0")]
    [InlineData("-0")]
    [InlineData("42")]
    [InlineData("-0.5")]
    [InlineData("1e3")]
    [InlineData("1E+3")]
    [InlineData("\"a\\nb\"")]
    [InlineData("[]")]
    [InlineData("{}")]
    [InlineData("[1, [2, [3]]]")]
    [InlineData("{\"a\":1,\"b\":\"two\",\"c\":null}")]
    public void ParsesValidJson(string text) => JsonValue.Parse(text);

    [Theory]
    [InlineData("")]
    [InlineData("nulll")]
    [InlineData("nul")]
    [InlineData("tru")]
    [InlineData("\"unterminated")]
    [InlineData("\"bad\\escape\"")]
    [InlineData("\"raw\nnewline\"")]
    [InlineData("01")]
    [InlineData("-")]
    [InlineData("1.")]
    [InlineData("1e")]
    [InlineData("+1")]
    [InlineData("[1,]")]
    [InlineData("{a:1}")]
    [InlineData("{\"a\":1,}")]
    [InlineData("{} {}")]
    [InlineData("[1 2]")]
    public void RejectsInvalidJsonAsSyntax(string text)
    {
        var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse(text));
        Assert.Equal(JsonParseException.Reason.Syntax, error.Kind);
    }

    [Fact]
    public void DetectsADuplicateMemberAtTheTopLevel()
    {
        var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse("{\"a\":1,\"a\":2}"));
        Assert.Equal(JsonParseException.Reason.DuplicateMember, error.Kind);
    }

    [Fact]
    public void DetectsADuplicateMemberNestedAtAnyDepth()
    {
        var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse("{\"a\":{\"b\":[1,{\"c\":null,\"c\":1}]}}"));
        Assert.Equal(JsonParseException.Reason.DuplicateMember, error.Kind);
    }

    [Fact]
    public void ADuplicateIsReportedOnlyOnceTheTextIsValidJson()
    {
        // The duplicate row comes after "not valid JSON" in spec section 11.
        var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse("{\"a\":1,\"a\":2,}"));
        Assert.Equal(JsonParseException.Reason.Syntax, error.Kind);
    }

    [Fact]
    public void EscapedAndRawSpellingsOfANameAreTheSameName()
    {
        Assert.Throws<JsonParseException>(() => JsonValue.Parse("{\"a\":1,\"\\u0061\":2}"));
    }

    [Fact]
    public void ALoneSurrogateInANameIsKeptAndCompared()
    {
        // The fuzz tests cannot compare these names with System.Text.Json.
        // Not a theory: attribute arguments are UTF-8, which has no lone surrogates.
        foreach (string name in new[] { "\\ud800", "\ud800" }) // Escaped and raw.
        {
            var value = Assert.IsType<JsonObject>(JsonValue.Parse($"{{\"{name}\":1,\"\\udc00\":2,\"\ufffd\":3}}"));
            Assert.Equal(3, value.Count);
            Assert.True(value.Contains("\ud800"));
            var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse($"{{\"{name}\":1,\"\\ud800\":2}}"));
            Assert.Equal(JsonParseException.Reason.DuplicateMember, error.Kind);
        }
    }

    [Fact]
    public void AcceptsNestingUpTo512Levels()
    {
        string text = new string('[', 512) + new string(']', 512);
        JsonValue.Parse(text);
    }

    [Fact]
    public void RejectsNestingDeeperThan512Levels()
    {
        string text = new string('[', 513) + new string(']', 513);
        var error = Assert.Throws<JsonParseException>(() => JsonValue.Parse(text));
        Assert.Equal(JsonParseException.Reason.TooDeep, error.Kind);
    }

    [Fact]
    public void NumbersKeepTheirText()
    {
        var value = (JsonNumber)JsonValue.Parse("1.500");
        Assert.Equal("1.500", value.Text);
        Assert.Equal(1.5, value.ToDouble());
        // 1 and 1.0 are the same number but different JSON texts.
        Assert.NotEqual(JsonValue.Parse("1"), JsonValue.Parse("1.0"));
    }

    [Fact]
    public void ReadsIntegersExactly()
    {
        Assert.Equal(42, ((JsonNumber)JsonValue.Parse("42")).ToInt32OrNull());
        Assert.Equal(1, ((JsonNumber)JsonValue.Parse("1.0")).ToInt32OrNull());
        Assert.Equal(1, ((JsonNumber)JsonValue.Parse("1e0")).ToInt32OrNull());
        Assert.Null(((JsonNumber)JsonValue.Parse("1.5")).ToInt32OrNull());
        Assert.Null(((JsonNumber)JsonValue.Parse("99999999999999999999")).ToInt32OrNull());
        Assert.Equal(long.MaxValue, ((JsonNumber)JsonValue.Parse("9223372036854775807")).ToInt64OrNull());
        Assert.Null(((JsonNumber)JsonValue.Parse("9223372036854775808")).ToInt64OrNull());
        Assert.Equal(-9223372036854775808, ((JsonNumber)JsonValue.Parse("-9223372036854775808")).ToInt64OrNull());
    }

    [Fact]
    public void WritesStringsTheWayJsonStringifyDoes()
    {
        Assert.Equal("\"a\\\"b\\\\c\\n\\r\\t\\b\\f\"", JsonWriter.Quoted("a\"b\\c\n\r\t\b\f"));
        Assert.Equal("\"\\u0000\\u001f\"", JsonWriter.Quoted("\0\u001f"));
        // A lone surrogate becomes an escape; a pair is kept as the two chars.
        Assert.Equal("\"\\ud800\"", JsonWriter.Quoted("\ud800"));
        Assert.Equal("\"😀\"", JsonWriter.Quoted("\ud83d\ude00"));
        // Non-ASCII text is kept as it is: UTF-8 is the encoding the spec measures.
        Assert.Equal("\"あ€\"", JsonWriter.Quoted("あ€"));
    }

    [Fact]
    public void TheWriterStopsAtTheDepthLimit()
    {
        JsonValue value = JsonValue.Parse("1");
        for (int i = 0; i < 10; i++) value = new JsonArray(value);
        var output = new StringBuilder();
        Assert.Equal(JsonWriter.Outcome.TooDeep, JsonWriter.Write(value, output, 5, long.MaxValue));
        Assert.Equal(JsonWriter.Outcome.Written, JsonWriter.Write(value, output, 10, long.MaxValue));
    }

    [Fact]
    public void TheWriterStopsAtTheByteBudget()
    {
        var value = new JsonString(new string('x', 100));
        var output = new StringBuilder();
        Assert.Equal(JsonWriter.Outcome.TooLarge, JsonWriter.Write(value, output, 10, 50));
        Assert.Equal(JsonWriter.Outcome.Written, JsonWriter.Write(value, output, 10, 102));
    }

    [Fact]
    public void WriteStringStopsAtTheBudgetWithoutWritingPastIt()
    {
        var output = new StringBuilder();
        Assert.Equal(-1, JsonWriter.WriteString(new string('x', 100), output, 10));
        Assert.True(output.Length <= 10);
    }

    [Fact]
    public void ObjectsKeepTheirMemberOrder()
    {
        var value = (JsonObject)JsonValue.Parse("{\"b\":1,\"a\":2,\"c\":3}");
        Assert.Equal(new[] { "b", "a", "c" }, value.Keys);
        Assert.Equal("{\"b\":1,\"a\":2,\"c\":3}", value.ToJsonText());
    }

    [Fact]
    public void PublicCollectionsCannotBeChanged()
    {
        var members = new JsonObject([new("a", new JsonString("x"))]);
        var elements = new JsonArray(new JsonString("x"));
        foreach (object view in new object[]
        {
            members, members.Keys, members.Values, JsonObject.Empty, JsonObject.Empty.Keys, elements,
        })
        {
            Assert.True(view is not ICollection<string> { IsReadOnly: false }, view.GetType().ToString());
            Assert.True(view is not ICollection<JsonValue> { IsReadOnly: false }, view.GetType().ToString());
            Assert.True(view is not System.Collections.IList { IsReadOnly: false }, view.GetType().ToString());
            Assert.True(view is not System.Collections.IDictionary { IsReadOnly: false }, view.GetType().ToString());
            // Even a read-only wrapper hands out the collection behind it, as its SyncRoot.
            Assert.True(view is not System.Collections.ICollection, view.GetType().ToString());
        }
        Assert.Empty(JsonObject.Empty.Keys);
        Assert.Equal("{}", JsonObject.Empty.ToJsonText());
    }

    [Fact]
    public void ValuesCompareByContent()
    {
        Assert.Equal(JsonValue.Parse("{\"a\":[1,null]}"), JsonValue.Parse("{\"a\":[1,null]}"));
        Assert.NotEqual(JsonValue.Parse("{\"a\":[1,null]}"), JsonValue.Parse("{\"a\":[1]}"));
        Assert.NotEqual(JsonValue.Parse("1"), JsonValue.Parse("1.0"));
    }
}
