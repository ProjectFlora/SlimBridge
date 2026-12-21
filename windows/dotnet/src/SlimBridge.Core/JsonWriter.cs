//
// Writes JSON text.
//

using System.Text;

namespace ProjectFlora.SlimBridge;

/// <summary>Writes JSON text.</summary>
internal static class JsonWriter
{
    /// <summary>How <see cref="Write"/> ended.</summary>
    public enum Outcome
    {
        /// <summary>The whole value was written.</summary>
        Written,

        /// <summary>The nesting exceeded the depth limit; the output is incomplete.</summary>
        TooDeep,

        /// <summary>The text exceeded the byte limit; the output is incomplete.</summary>
        TooLarge,
    }

    /// <summary>
    /// Writes <paramref name="value"/> to <paramref name="output"/> without
    /// recursion, so that a value nested deeper than the thread's stack allows
    /// is still written.
    ///
    /// It stops, leaving <paramref name="output"/> incomplete, as soon as the
    /// nesting exceeds <paramref name="maxDepth"/> (counting each array and
    /// object as one level, as spec section 10 does), or as soon as what it
    /// wrote exceeds <paramref name="maxBytes"/> in UTF-8. The byte limit
    /// bounds the work for a value that is small in memory but large as text,
    /// such as one array shared many times.
    /// </summary>
    public static Outcome Write(JsonValue value, StringBuilder output, int maxDepth, long maxBytes)
    {
        var stack = new List<Frame>();
        JsonValue? next = value;
        long bytes = 0;

        // Appends ASCII text, which is as many UTF-8 bytes as characters,
        // only when it fits in the budget.
        bool Ascii(string text)
        {
            if (bytes + text.Length > maxBytes) return false;
            output.Append(text);
            bytes += text.Length;
            return true;
        }

        while (true)
        {
            if (next != null)
            {
                switch (next)
                {
                    case JsonNull:
                        if (!Ascii("null")) return Outcome.TooLarge;
                        break;
                    case JsonBool b:
                        if (!Ascii(b.Value ? "true" : "false")) return Outcome.TooLarge;
                        break;
                    case JsonNumber n:
                        if (!Ascii(n.Text)) return Outcome.TooLarge;
                        break;
                    case JsonString s:
                        long written = WriteString(s.Value, output, maxBytes - bytes);
                        if (written < 0) return Outcome.TooLarge;
                        bytes += written;
                        break;
                    default:
                        // A container: one level deeper than what is open now.
                        if (stack.Count >= maxDepth) return Outcome.TooDeep;
                        stack.Add(new Frame(next));
                        if (!Ascii(next is JsonArray ? "[" : "{")) return Outcome.TooLarge;
                        break;
                }
                next = null;
            }

            if (stack.Count == 0) return Outcome.Written;
            Frame top = stack[stack.Count - 1];
            if (!top.MoveNext())
            {
                stack.RemoveAt(stack.Count - 1);
                if (!Ascii(top.IsArray ? "]" : "}")) return Outcome.TooLarge;
                continue;
            }
            if (top.Started && !Ascii(",")) return Outcome.TooLarge;
            top.Started = true;
            if (top.IsArray)
            {
                next = ((JsonArray)top.Container)[top.Index];
            }
            else
            {
                JsonObject member = (JsonObject)top.Container;
                long nameWritten = WriteString(member.NameAt(top.Index), output, maxBytes - bytes);
                if (nameWritten < 0) return Outcome.TooLarge;
                bytes += nameWritten;
                if (!Ascii(":")) return Outcome.TooLarge;
                next = member.ValueAt(top.Index);
            }
        }
    }

    /// <summary>A container being written: where it has got to, and whether anything was written yet.</summary>
    private sealed class Frame
    {
        public Frame(JsonValue container) => Container = container;

        public JsonValue Container { get; }

        public bool IsArray => Container is JsonArray;

        private int _position = -1;

        /// <summary>The current member of the container, once <see cref="MoveNext"/> returned true.</summary>
        public int Index => _position;

        public bool Started { get; set; }

        /// <summary>Advances to the next item; false when the container is done.</summary>
        public bool MoveNext()
        {
            _position++;
            return IsArray
                ? _position < ((JsonArray)Container).Count
                : _position < ((JsonObject)Container).Count;
        }
    }

    /// <summary>
    /// Writes <paramref name="value"/> as a JSON string, escaping as
    /// <c>JSON.stringify</c> does, and returns the number of UTF-8 bytes
    /// written. It stops as soon as the next character would pass
    /// <paramref name="maxBytes"/>, and returns -1 then, leaving
    /// <paramref name="output"/> incomplete: the work is bounded by the budget,
    /// not by the string.
    /// </summary>
    public static long WriteString(string value, StringBuilder output, long maxBytes = long.MaxValue)
    {
        if (maxBytes < 2) return -1;
        output.Append('"');
        long bytes = 1;
        // Room for the closing quote is kept at every step.
        long limit = maxBytes - 1;
        int index = 0;
        int length = value.Length;
        while (index < length)
        {
            char c = value[index];
            long added;
            int step = 1;
            if (char.IsHighSurrogate(c) && index + 1 < length && char.IsLowSurrogate(value[index + 1]))
            {
                // A surrogate pair is 4 UTF-8 bytes, written as the two chars.
                if (bytes + 4 > limit) return -1;
                output.Append(c).Append(value[index + 1]);
                added = 4;
                step = 2;
            }
            else if (c is '"' or '\\' or '\b' or '\f' or '\n' or '\r' or '\t')
            {
                string escape = c switch
                {
                    '"' => "\\\"",
                    '\\' => "\\\\",
                    '\b' => "\\b",
                    '\f' => "\\f",
                    '\n' => "\\n",
                    '\r' => "\\r",
                    _ => "\\t",
                };
                if (bytes + escape.Length > limit) return -1;
                output.Append(escape);
                added = escape.Length;
            }
            else if (c < ' ' || char.IsSurrogate(c))
            {
                // A control character or a lone surrogate: a \uXXXX escape.
                if (bytes + 6 > limit) return -1;
                output.Append("\\u").Append(((int)c).ToString("x4"));
                added = 6;
            }
            else
            {
                long size = c < 0x800 ? (c < 0x80 ? 1 : 2) : 3;
                if (bytes + size > limit) return -1;
                output.Append(c);
                added = size;
            }
            bytes += added;
            index += step;
        }
        output.Append('"');
        return bytes + 1;
    }

    /// <summary>The JSON text of <paramref name="value"/> as a quoted string.</summary>
    public static string Quoted(string value)
    {
        var output = new StringBuilder(value.Length + 2);
        WriteString(value, output);
        return output.ToString();
    }
}
