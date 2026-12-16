//
// A JSON value, as the bridge reads it from a message and writes it to one.
//

using System.Collections;
using System.Text;

namespace ProjectFlora.SlimBridge;

/// <summary>
/// A JSON value (RFC 8259): the <c>params</c> a handler receives, the result
/// it returns, and the <c>data</c> of an error.
///
/// <list type="bullet">
/// <item>Numbers keep the exact text they were written with
/// (<see cref="JsonNumber.Text"/>), so that no precision is lost between the
/// wire and the application.</item>
/// <item>Strings and member names are compared by their UTF-16 code units
/// (lone surrogates included), as JSON text and JavaScript compare them.</item>
/// <item><see cref="JsonObject"/> keeps its members in insertion order (the
/// order of the message, for a parsed object).</item>
/// </list>
/// </summary>
internal abstract class JsonValue
{
    /// <summary>
    /// The JSON text of this value, without insignificant whitespace.
    ///
    /// A lone surrogate in a string or member name is written as a
    /// <c>\uXXXX</c> escape, as <c>JSON.stringify</c> writes it, so that the
    /// text stays valid UTF-16 and the value reads back unchanged.
    /// </summary>
    public virtual string ToJsonText()
    {
        var output = new StringBuilder();
        JsonWriter.Write(this, output, int.MaxValue, long.MaxValue);
        return output.ToString();
    }

    public override string ToString() => ToJsonText();

    /// <summary>
    /// Parses JSON text strictly, the way the bridge reads messages: an object
    /// with two members of the same name, at any depth, is an error, and so is
    /// nesting deeper than 512 levels.
    /// </summary>
    /// <exception cref="JsonParseException">When the text is not accepted.</exception>
    public static JsonValue Parse(string text) => JsonParser.Parse(text);
}

/// <summary>The JSON <c>null</c>.</summary>
internal sealed class JsonNull : JsonValue
{
    public static readonly JsonNull Instance = new();

    private JsonNull() { }

    public override string ToJsonText() => "null";
    public override bool Equals(object? obj) => obj is JsonNull;
    public override int GetHashCode() => 0;
}

/// <summary><c>true</c> or <c>false</c>.</summary>
internal sealed class JsonBool : JsonValue
{
    public static readonly JsonBool True = new(true);
    public static readonly JsonBool False = new(false);

    public bool Value { get; }

    private JsonBool(bool value) => Value = value;

    public static JsonBool Of(bool value) => value ? True : False;

    public override string ToJsonText() => Value ? "true" : "false";
    public override bool Equals(object? obj) => obj is JsonBool other && other.Value == Value;
    public override int GetHashCode() => Value.GetHashCode();
}

/// <summary>
/// A number, as its JSON text (for example <c>"42"</c>, <c>"-0.5"</c>, or
/// <c>"1e3"</c>). Two numbers are equal when their texts are equal: <c>1</c>
/// and <c>1.0</c> are different values here, though they are the same number.
/// </summary>
internal sealed class JsonNumber : JsonValue
{
    /// <summary>The number's JSON text.</summary>
    public string Text { get; }

    public JsonNumber(string text)
    {
        if (!IsValidNumberText(text)) throw new ArgumentException($"Not a JSON number: {text}", nameof(text));
        Text = text;
    }

    /// <summary>
    /// The number as an <see cref="int"/>, or <c>null</c> when it is not an
    /// integer in the <see cref="int"/> range. <c>1.0</c> and <c>1e0</c> are
    /// 1. It reads the text in linear time, with no arbitrary-precision
    /// arithmetic, so a number with many digits from the page costs no more
    /// than reading it.
    /// </summary>
    public int? ToInt32OrNull()
    {
        long? value = ToInt64OrNull();
        return value is >= int.MinValue and <= int.MaxValue ? (int)value : null;
    }

    /// <summary>
    /// The number as a <see cref="long"/>, or <c>null</c> when it is not an
    /// integer in the <see cref="long"/> range. Linear time.
    /// </summary>
    public long? ToInt64OrNull() => ExactInt64(Text);

    /// <summary>The number as a <see cref="double"/>, rounded to the nearest one (infinite when out of range).</summary>
    public double ToDouble() =>
        double.TryParse(Text, System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out double value)
            ? value
            : Text.StartsWith('-') ? double.NegativeInfinity : double.PositiveInfinity;

    /// <summary>
    /// The exact integer value of <paramref name="text"/>, or <c>null</c> when
    /// it has a nonzero fraction or does not fit in a <see cref="long"/>.
    /// <paramref name="text"/> is valid number text.
    /// </summary>
    private static long? ExactInt64(string text)
    {
        int index = 0;
        bool negative = text[0] == '-';
        if (negative) index++;
        int intStart = index;
        while (index < text.Length && text[index] is >= '0' and <= '9') index++;
        int intEnd = index;
        int fracStart = index;
        int fracEnd = index;
        if (index < text.Length && text[index] == '.')
        {
            fracStart = ++index;
            while (index < text.Length && text[index] is >= '0' and <= '9') index++;
            fracEnd = index;
        }

        // The exponent, saturated: any value beyond ±10^9 decides the result alone.
        long exponent = 0;
        if (index < text.Length)
        {
            index++; // e or E
            bool expNegative = text[index] == '-';
            if (text[index] == '+' || text[index] == '-') index++;
            while (index < text.Length)
            {
                if (exponent < 1_000_000_000L) exponent = exponent * 10 + (text[index] - '0');
                index++;
            }
            if (expNegative) exponent = -exponent;
        }

        // The significant digits are the integer and fraction digits without
        // leading or trailing zeros; the value is digits * 10^scale.
        var digits = new StringBuilder();
        for (int i = intStart; i < intEnd; i++)
            if (digits.Length > 0 || text[i] != '0') digits.Append(text[i]);
        int leadingZerosInFraction = 0;
        if (digits.Length == 0)
        {
            while (fracStart + leadingZerosInFraction < fracEnd && text[fracStart + leadingZerosInFraction] == '0')
                leadingZerosInFraction++;
        }
        for (int i = fracStart + leadingZerosInFraction; i < fracEnd; i++) digits.Append(text[i]);

        long scale = exponent - (fracEnd - fracStart);
        int end = digits.Length;
        while (end > 0 && digits[end - 1] == '0')
        {
            end--;
            scale++;
        }
        if (end == 0) return 0L; // zero, with any exponent
        if (scale < 0) return null; // a nonzero fraction
        if (end + scale > 19) return null; // at least 10^19, beyond the long range

        long value = 0;
        for (int i = 0; i < end; i++) value = value * 10 + (digits[i] - '0');
        for (int i = 0; i < scale; i++) value *= 10;

        // Accumulated as a positive number of at most 19 digits: it may have
        // wrapped only when it is beyond long.MaxValue, except -2^63 itself.
        return value >= 0
            ? (negative ? -value : value)
            : (negative && value == long.MinValue ? long.MinValue : (long?)null);
    }

    public override string ToJsonText() => Text;
    public override bool Equals(object? obj) => obj is JsonNumber other && other.Text == Text;
    public override int GetHashCode() => Text.GetHashCode();

    /// <summary>The number <paramref name="value"/>.</summary>
    public static JsonNumber Of(int value) => new(value.ToString(System.Globalization.CultureInfo.InvariantCulture));

    /// <summary>The number <paramref name="value"/>.</summary>
    public static JsonNumber Of(long value) => new(value.ToString(System.Globalization.CultureInfo.InvariantCulture));

    /// <summary>
    /// The number <paramref name="value"/>, written as .NET writes a
    /// <see cref="double"/> (<c>0.5</c>, <c>1E+10</c>). An integral value
    /// within ±2^53 is written without a fraction (<c>3</c>, not <c>3.0</c>).
    /// </summary>
    /// <exception cref="ArgumentException">For NaN and the infinities, which JSON cannot write.</exception>
    public static JsonNumber Of(double value)
    {
        if (!double.IsFinite(value)) throw new ArgumentException($"JSON has no number for {value}", nameof(value));
        if (value == Math.Round(value, MidpointRounding.ToEven) && Math.Abs(value) <= MaxSafeInteger)
        {
            // -0.0 is written as 0, as JSON.stringify writes it.
            return Of((long)value);
        }
        return new JsonNumber(value.ToString("R", System.Globalization.CultureInfo.InvariantCulture));
    }

    private const double MaxSafeInteger = 9007199254740991.0;

    /// <summary>Whether <paramref name="text"/> is a JSON number: <c>-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?</c>.</summary>
    public static bool IsValidNumberText(string text)
    {
        int index = 0;
        int length = text.Length;
        bool Digits()
        {
            int start = index;
            while (index < length && text[index] is >= '0' and <= '9') index++;
            return index > start;
        }
        if (index < length && text[index] == '-') index++;
        if (index >= length) return false;
        if (text[index] == '0')
        {
            index++;
        }
        else if (text[index] is >= '1' and <= '9')
        {
            if (!Digits()) return false;
        }
        else
        {
            return false;
        }
        if (index < length && text[index] == '.')
        {
            index++;
            if (!Digits()) return false;
        }
        if (index < length && (text[index] == 'e' || text[index] == 'E'))
        {
            index++;
            if (index < length && (text[index] == '+' || text[index] == '-')) index++;
            if (!Digits()) return false;
        }
        return index == length;
    }
}

/// <summary>A string.</summary>
internal sealed class JsonString : JsonValue
{
    public string Value { get; }

    public JsonString(string value) => Value = value;

    public override string ToJsonText() => JsonWriter.Quoted(Value);
    public override bool Equals(object? obj) => obj is JsonString other && other.Value == Value;
    public override int GetHashCode() => Value.GetHashCode();
}

/// <summary>An array: a read-only list of its elements.</summary>
internal sealed class JsonArray : JsonValue, IReadOnlyList<JsonValue>
{
    private readonly List<JsonValue> _elements;

    public JsonArray(IEnumerable<JsonValue> elements) => _elements = new List<JsonValue>(elements);

    public JsonArray(params JsonValue[] elements) => _elements = new List<JsonValue>(elements);

    public JsonValue this[int index] => _elements[index];

    public int Count => _elements.Count;

    public IEnumerator<JsonValue> GetEnumerator() => _elements.GetEnumerator();

    System.Collections.IEnumerator System.Collections.IEnumerable.GetEnumerator() => _elements.GetEnumerator();

    public override bool Equals(object? obj)
    {
        if (obj is not JsonArray other || other.Count != Count) return false;
        for (int i = 0; i < _elements.Count; i++)
            if (!_elements[i].Equals(other._elements[i])) return false;
        return true;
    }

    public override int GetHashCode()
    {
        int hash = 1;
        foreach (JsonValue element in _elements) hash = 31 * hash + element.GetHashCode();
        return hash;
    }
}

/// <summary>
/// An object: a read-only map of its members, in insertion order. Two objects
/// are equal when they have the same members, in any order.
/// </summary>
internal sealed class JsonObject : JsonValue, IReadOnlyDictionary<string, JsonValue>
{
    private readonly List<string> _order = new();
    private readonly Dictionary<string, JsonValue> _members = new(StringComparer.Ordinal);

    public JsonObject() { }

    public JsonObject(IEnumerable<KeyValuePair<string, JsonValue>> members)
    {
        foreach (KeyValuePair<string, JsonValue> member in members) Set(member.Key, member.Value);
    }

    /// <summary>
    /// Adds or replaces a member, keeping the insertion order of the first
    /// spelling of the name. The parser calls it only for a name that is not
    /// there yet, so a duplicate is never added silently.
    /// </summary>
    public void Set(string name, JsonValue value)
    {
        if (!_members.ContainsKey(name)) _order.Add(name);
        _members[name] = value;
    }

    /// <summary>Whether the object has a member with this name.</summary>
    public bool Contains(string name) => _members.ContainsKey(name);

    public JsonValue this[string name] => _members[name];

    public JsonValue? Get(string name) => _members.GetValueOrDefault(name);

    public int Count => _members.Count;

    public IEnumerable<string> Keys => _order;
    public IEnumerable<JsonValue> Values => _order.Select(name => _members[name]);

    public bool ContainsKey(string key) => _members.ContainsKey(key);

    public bool TryGetValue(string key, out JsonValue value)
    {
        if (_members.TryGetValue(key, out JsonValue? found))
        {
            value = found;
            return true;
        }
        value = null!;
        return false;
    }

    /// <summary>The name of the member at <paramref name="index"/>, in insertion order.</summary>
    public string NameAt(int index) => _order[index];

    /// <summary>The value of the member at <paramref name="index"/>, in insertion order.</summary>
    public JsonValue ValueAt(int index) => _members[_order[index]];

    public IEnumerator<KeyValuePair<string, JsonValue>> GetEnumerator()
    {
        foreach (string name in _order) yield return new KeyValuePair<string, JsonValue>(name, _members[name]);
    }

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();

    public override bool Equals(object? obj)
    {
        if (obj is not JsonObject other || other.Count != Count) return false;
        foreach (KeyValuePair<string, JsonValue> member in _members)
            if (!other._members.TryGetValue(member.Key, out JsonValue? value) || !member.Value.Equals(value))
                return false;
        return true;
    }

    public override int GetHashCode()
    {
        int hash = 0;
        foreach (KeyValuePair<string, JsonValue> member in _members)
            hash += member.Key.GetHashCode() ^ member.Value.GetHashCode();
        return hash;
    }

    /// <summary>The empty object, <c>{}</c>.</summary>
    public static readonly JsonObject Empty = new();
}