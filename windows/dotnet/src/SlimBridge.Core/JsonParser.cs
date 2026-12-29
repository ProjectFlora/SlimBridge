//
// A strict JSON parser (RFC 8259) for the messages of spec/protocol.md.
//

using System.Text;

namespace ProjectFlora.SlimBridge;

/// <summary>Why <see cref="JsonValue.Parse"/> did not accept a text.</summary>
public sealed class JsonParseException : Exception
{
    /// <summary>The kinds of problems.</summary>
    public enum Reason
    {
        /// <summary>The text is not valid JSON.</summary>
        Syntax,

        /// <summary>
        /// An object has two members with the same name (spec section 2). The
        /// text is valid JSON, but readers would disagree on what it says.
        /// </summary>
        DuplicateMember,

        /// <summary>
        /// Arrays and objects nest deeper than 512 levels (spec section 10).
        /// The text may be valid JSON; parsing stopped at the limit.
        /// </summary>
        TooDeep,
    }

    /// <summary>What kind of problem it is.</summary>
    public Reason Kind { get; }

    /// <summary>An exception with <paramref name="kind"/> and <paramref name="message"/>.</summary>
    internal JsonParseException(Reason kind, string message) : base(message) => Kind = kind;
}

/// <summary>
/// The parser behind <see cref="JsonValue.Parse"/>.
///
/// <list type="bullet">
/// <item>Member names are compared as .NET <see cref="string"/>s, that is by
/// their UTF-16 code units, lone surrogates included, as JavaScript compares
/// them. Escaped and unescaped spellings of one name (<c>"a"</c> and
/// <c>"\u0061"</c>) are the same name.</item>
/// <item>Lone surrogates, raw or escaped, are kept, as <c>JSON.parse</c>
/// keeps them.</item>
/// <item>It recurses once per level, and stops at <see cref="MaxDepth"/>
/// levels, so the stack it needs is bounded.</item>
/// </list>
/// </summary>
internal sealed class JsonParser
{
    /// <summary>The nesting limit: the minimum the protocol requires (spec section 10).</summary>
    public const int MaxDepth = 512;

    private readonly string _text;
    private int _index;
    private int _depth;

    /// <summary>The first duplicate member name found, if any.</summary>
    private string? _duplicate;

    private JsonParser(string text) => _text = text;

    public static JsonValue Parse(string text)
    {
        var parser = new JsonParser(text);
        parser.SkipWhitespace();
        JsonValue value = parser.ParseValue();
        parser.SkipWhitespace();
        if (parser._index != text.Length) throw parser.Syntax("Unexpected text after the value");
        // Reported only once the whole text is known to be valid JSON, so
        // that invalid JSON is always a syntax error (spec section 11
        // checks "not valid JSON" first).
        if (parser._duplicate != null)
            throw new JsonParseException(
                JsonParseException.Reason.DuplicateMember,
                $"Duplicate member name: {JsonWriter.Quoted(parser._duplicate)}");
        return value;
    }

    private JsonValue ParseValue()
    {
        if (_index >= _text.Length) throw Syntax("Unexpected end of text");
        char c = _text[_index];
        return c switch
        {
            '{' => ParseObject(),
            '[' => ParseArray(),
            '"' => new JsonString(ParseString()),
            't' => Literal("true", JsonBool.True),
            'f' => Literal("false", JsonBool.False),
            'n' => Literal("null", JsonNull.Instance),
            _ => c is '-' or >= '0' and <= '9' ? ParseNumber() : throw Syntax("Unexpected character"),
        };
    }

    private void Enter()
    {
        _depth++;
        if (_depth > MaxDepth)
            throw new JsonParseException(
                JsonParseException.Reason.TooDeep,
                $"Arrays and objects nest deeper than {MaxDepth} levels");
    }

    private JsonObject ParseObject()
    {
        Enter();
        _index++; // {
        var members = new JsonObject();
        SkipWhitespace();
        if (Peek() == '}')
        {
            _index++;
            _depth--;
            return members;
        }
        while (true)
        {
            if (Peek() != '"') throw Syntax("Expected a member name");
            string name = ParseString();
            SkipWhitespace();
            if (Peek() != ':') throw Syntax("Expected ':'");
            _index++;
            SkipWhitespace();
            JsonValue value = ParseValue();
            if (members.ContainsKey(name))
            {
                // The first value stays only so the parse can continue; the
                // message is dropped once the duplicate is reported (spec
                // section 2). Note that JSON.parse keeps the last value.
                _duplicate ??= name;
            }
            else
            {
                members.Set(name, value);
            }
            SkipWhitespace();
            switch (Peek())
            {
                case ',':
                    _index++;
                    SkipWhitespace();
                    break;
                case '}':
                    _index++;
                    _depth--;
                    return members;
                default:
                    throw Syntax("Expected ',' or '}'");
            }
        }
    }

    private JsonArray ParseArray()
    {
        Enter();
        _index++; // [
        var elements = new List<JsonValue>();
        SkipWhitespace();
        if (Peek() == ']')
        {
            _index++;
            _depth--;
            return new JsonArray(elements);
        }
        while (true)
        {
            elements.Add(ParseValue());
            SkipWhitespace();
            switch (Peek())
            {
                case ',':
                    _index++;
                    SkipWhitespace();
                    break;
                case ']':
                    _index++;
                    _depth--;
                    return new JsonArray(elements);
                default:
                    throw Syntax("Expected ',' or ']'");
            }
        }
    }

    private string ParseString()
    {
        _index++; // "
        var output = new StringBuilder();
        while (true)
        {
            if (_index >= _text.Length) throw Syntax("Unterminated string");
            char c = _text[_index++];
            if (c == '"') return output.ToString();
            if (c == '\\')
            {
                if (_index >= _text.Length) throw Syntax("Unterminated escape");
                char escape = _text[_index++];
                switch (escape)
                {
                    case '"': output.Append('"'); break;
                    case '\\': output.Append('\\'); break;
                    case '/': output.Append('/'); break;
                    case 'b': output.Append('\b'); break;
                    case 'f': output.Append('\f'); break;
                    case 'n': output.Append('\n'); break;
                    case 'r': output.Append('\r'); break;
                    case 't': output.Append('\t'); break;
                    case 'u': output.Append(ParseHex4()); break;
                    default: throw Syntax("Invalid escape");
                }
            }
            else if (c < ' ')
            {
                throw Syntax("Unescaped control character in a string");
            }
            else
            {
                output.Append(c);
            }
        }
    }

    private char ParseHex4()
    {
        if (_index + 4 > _text.Length) throw Syntax("Invalid \\u escape");
        int code = 0;
        for (int i = 0; i < 4; i++)
        {
            char c = _text[_index++];
            int digit = c switch
            {
                >= '0' and <= '9' => c - '0',
                >= 'a' and <= 'f' => c - 'a' + 10,
                >= 'A' and <= 'F' => c - 'A' + 10,
                _ => -1,
            };
            if (digit < 0) throw Syntax("Invalid \\u escape");
            code = code * 16 + digit;
        }
        return (char)code;
    }

    private JsonNumber ParseNumber()
    {
        int start = _index;
        if (Peek() == '-') _index++;
        while (_index < _text.Length && _text[_index] is >= '0' and <= '9' or '.' or 'e' or 'E' or '+' or '-') _index++;
        string number = _text[start.._index];
        if (!JsonNumber.IsValidNumberText(number)) throw Syntax("Invalid number");
        return new JsonNumber(number);
    }

    private JsonValue Literal(string word, JsonValue value)
    {
        if (!_text.AsSpan(_index).StartsWith(word)) throw Syntax("Invalid literal");
        _index += word.Length;
        return value;
    }

    private char? Peek() => _index < _text.Length ? _text[_index] : null;

    private void SkipWhitespace()
    {
        while (_index < _text.Length)
        {
            switch (_text[_index])
            {
                case ' ':
                case '\t':
                case '\n':
                case '\r':
                    _index++;
                    break;
                default:
                    return;
            }
        }
    }

    private JsonParseException Syntax(string message) =>
        new(JsonParseException.Reason.Syntax, $"{message} at offset {_index}");
}
