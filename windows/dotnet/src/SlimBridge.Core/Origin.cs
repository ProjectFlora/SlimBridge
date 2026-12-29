//
// Origins of web content and the per-module origin allowlist (issue #15),
// mirroring the Apple and Android adapters
// (android/slimbridge/src/main/kotlin/net/projectflora/slimbridge/Origin.kt).
//

using System.Text;

namespace ProjectFlora.SlimBridge;

/// <summary>
/// The origins that may call the methods of one module, set with the
/// adapter's <c>SetAllowedOrigins</c>, or the origins of the pages that
/// application-level messages may be delivered to, set with its
/// <c>SetDeliveryAllowedOrigins</c> (spec section 12.1).
///
/// A module without an allowlist is not callable from any origin, and
/// delivery is closed until a delivery allowlist is set.
/// </summary>
public abstract class AllowedOrigins
{
    private AllowedOrigins() { }

    /// <summary>
    /// Any origin, opaque origins (<c>about:blank</c>, <c>data:</c>,
    /// <c>file:</c>, a page loaded with <c>NavigateToString</c>) included. Use
    /// it only for modules that are safe to expose to any web content, and for
    /// delivery only when any page may receive the application's messages.
    /// </summary>
    public static AllowedOrigins AnyOrigin { get; } = new AnyOriginRule();

    /// <summary>
    /// Only these exact origins, each written <c>scheme://host</c> or
    /// <c>scheme://host:port</c>, such as <c>https://app.example</c>. There
    /// are no wildcards: <c>https://app.example</c> does not allow
    /// <c>https://www.app.example</c> or <c>http://app.example</c>. An empty
    /// list allows no origin.
    /// </summary>
    public static AllowedOrigins Origins(IEnumerable<string> origins)
    {
        ArgumentNullException.ThrowIfNull(origins);
        return new OriginList(origins);
    }

    /// <summary>Only these exact origins; see <see cref="Origins(IEnumerable{string})"/>.</summary>
    public static AllowedOrigins Origins(params string[] origins) => Origins((IEnumerable<string>)origins);

    internal sealed class AnyOriginRule : AllowedOrigins
    {
        public override string ToString() => "AllowedOrigins.AnyOrigin";
    }

    internal sealed class OriginList : AllowedOrigins
    {
        public OriginList(IEnumerable<string> origins)
        {
            var copy = new SortedSet<string>(StringComparer.Ordinal);
            foreach (string origin in origins)
            {
                ArgumentNullException.ThrowIfNull(origin, nameof(origins));
                copy.Add(origin);
            }
            Entries = copy;
        }

        /// <summary>The entries as given, in ordinal order.</summary>
        public IReadOnlyCollection<string> Entries { get; }

        public override string ToString() => $"AllowedOrigins.Origins({string.Join(", ", Entries)})";
    }
}

/// <summary>
/// The origin of web content (RFC 6454): a scheme, a host, and a port,
/// compared exactly after normalization.
/// </summary>
/// <param name="Scheme">The scheme, in lowercase.</param>
/// <param name="Host">The host, in lowercase, as Chromium reports it for every
/// scheme; an IPv6 address without brackets, serialized as the URL Standard
/// does; an IPv4 address in dotted decimal.</param>
/// <param name="Port">The port, or <c>null</c> for the scheme's default port.</param>
internal sealed record WebOrigin(string Scheme, string Host, int? Port)
{
    private static readonly Dictionary<string, int> DefaultPorts = new(StringComparer.Ordinal)
    {
        ["http"] = 80,
        ["https"] = 443,
        ["ws"] = 80,
        ["wss"] = 443,
    };

    /// <summary>The URL Standard's special schemes, whose hosts are domains or IP addresses rather than opaque text.</summary>
    private static readonly HashSet<string> SpecialSchemes = new(StringComparer.Ordinal) { "ftp", "file", "http", "https", "ws", "wss" };

    /// <summary>
    /// Parses an allowlist entry: <c>scheme://host</c> or
    /// <c>scheme://host:port</c>, optionally followed by <c>/</c>. Returns
    /// <c>null</c> for anything else, such as a missing scheme or host, a user,
    /// a path, a query, a fragment, a wildcard, or a port outside 1...65535.
    /// </summary>
    public static WebOrigin? Parse(string text)
    {
        int separator = text.IndexOf("://", StringComparison.Ordinal);
        if (separator < 0) return null;
        string scheme = text.Substring(0, separator);
        // A scheme starts with a letter and continues with letters, digits,
        // `+`, `-`, or `.` (RFC 3986).
        if (scheme.Length == 0 || !IsAsciiLetter(scheme[0])) return null;
        foreach (char c in scheme)
            if (!IsAsciiLetterOrDigit(c) && c is not ('-' or '+' or '.')) return null;
        // A path, query, fragment, or user must not be there: the entry is
        // only `scheme://host` or `scheme://host:port`, a trailing `/` aside.
        if (text.Contains('@') || text.Contains('?') || text.Contains('#')) return null;
        string authority = text.Substring(separator + 3);
        if (authority.EndsWith('/')) authority = authority.Substring(0, authority.Length - 1);
        if (authority.Length == 0) return null;

        string host;
        string? portText;
        if (authority.StartsWith('['))
        {
            int close = authority.IndexOf(']');
            if (close < 0) return null;
            string address = authority.Substring(1, close - 1);
            // A bracketed host is an IPv6 address: it must contain a colon (so
            // it is not a plain host name in brackets), and its characters must
            // be IPv6 characters. FromParts serializes it, which rejects an
            // address that is not valid.
            if (address.Length == 0 || !address.Contains(':')) return null;
            foreach (char c in address)
                if (!IsIPv6Character(c)) return null;
            host = "[" + address + "]";
            string rest = authority.Substring(close + 1);
            if (rest.Length == 0) portText = null;
            else if (rest.StartsWith(':')) portText = rest.Substring(1);
            else return null;
        }
        else
        {
            int colon = authority.IndexOf(':');
            host = colon < 0 ? authority : authority.Substring(0, colon);
            portText = colon < 0 ? null : authority.Substring(colon + 1);
            if (host.Length == 0) return null;
            foreach (char c in host)
                if (!IsHostCharacter(c)) return null;
        }

        int? port = null;
        if (portText != null)
        {
            if (portText.Length == 0) return null;
            foreach (char c in portText)
                if (c is < '0' or > '9') return null;
            // Leading zeros do not change the port (`:000443` is 443), as the
            // URL Standard and the Android and Apple parsers read it. Strip
            // them before the length check, which only keeps int.Parse from
            // overflowing.
            string digits = portText.TrimStart('0');
            if (digits.Length > 5) return null;
            int value = digits.Length == 0 ? 0 : int.Parse(digits, System.Globalization.CultureInfo.InvariantCulture);
            if (value is < 1 or > 65535) return null;
            port = value;
        }
        return FromParts(scheme, host, port);
    }

    /// <summary>
    /// The origin of the document at <paramref name="url"/>, as WebView2
    /// reports it in <c>CoreWebView2WebMessageReceivedEventArgs.Source</c>, or
    /// <c>null</c> for an opaque origin.
    ///
    /// The origin is the URL's scheme and authority, without its user info,
    /// normalized by the same rules as an allowlist entry, so the two compare
    /// exactly. A URL without an authority (<c>about:blank</c>, <c>data:</c>),
    /// a <c>file:</c> URL with or without a host (<c>file:///C:/app/</c>,
    /// <c>file://server/share/</c>), or a URL that the entry rules reject in
    /// any other way (<c>blob:</c> URLs among them) has no tuple origin here:
    /// it fails closed, and only <see cref="AllowedOrigins.AnyOrigin"/> allows it.
    /// </summary>
    public static WebOrigin? FromDocumentUrl(string? url)
    {
        if (string.IsNullOrEmpty(url)) return null;
        int separator = url.IndexOf("://", StringComparison.Ordinal);
        if (separator < 0) return null;
        // Chromium gives every `file:` document an opaque origin, a UNC host
        // (`file://server/share/`) included, so an exact entry never matches it.
        if (string.Equals(url.Substring(0, separator), "file", StringComparison.OrdinalIgnoreCase)) return null;
        int start = separator + 3;
        int end = url.IndexOfAny(new[] { '/', '?', '#', '\\' }, start);
        string authority = end < 0 ? url.Substring(start) : url.Substring(start, end - start);
        int at = authority.LastIndexOf('@');
        if (at >= 0) authority = authority.Substring(at + 1);
        if (authority.Length == 0) return null;
        return Parse(url.Substring(0, separator) + "://" + authority);
    }

    /// <summary>
    /// Creates an origin from its parts. Returns <c>null</c> for an opaque
    /// origin (an empty scheme or host), for a host with <c>:</c> that is not a
    /// valid IPv6 address, for a host of a special scheme that ends in a number
    /// but is not a valid IPv4 address, and for a port outside 1...65535. The
    /// scheme's default port is stored as <c>null</c>.
    /// </summary>
    public static WebOrigin? FromParts(string scheme, string host, int? port)
    {
        if (host.Length >= 2 && host.StartsWith('[') && host.EndsWith(']'))
            host = host.Substring(1, host.Length - 2);
        if (scheme.Length == 0 || host.Length == 0 || port is < 1 or > 65535) return null;
        scheme = scheme.ToLowerInvariant();
        if (host.Contains(':'))
        {
            // The same IPv6 address can be written in many ways; compare the
            // one form the URL Standard serializes.
            string? serialized = SerializeIPv6(host);
            if (serialized == null) return null;
            host = serialized;
        }
        else if (SpecialSchemes.Contains(scheme) && EndsInANumber(host))
        {
            // So can an IPv4 address (`127.1`, `0x7f.0.0.1`, `0177.0.0.1`), in
            // the host of a special scheme. Other schemes have opaque hosts,
            // which are not parsed as IPv4 addresses.
            string? serialized = SerializeIPv4(host);
            if (serialized == null) return null;
            host = serialized;
        }
        // Chromium lowercases the host of every origin, custom schemes
        // included: a page at `app://Local/` has the origin `app://local`.
        host = host.ToLowerInvariant();
        if (port != null && DefaultPorts.TryGetValue(scheme, out int defaultPort) && port == defaultPort) port = null;
        return new WebOrigin(scheme, host, port);
    }

    /// <summary>The origin as text: <c>scheme://host</c> or <c>scheme://host:port</c>.</summary>
    public override string ToString()
    {
        string hostText = Host.Contains(':') ? "[" + Host + "]" : Host;
        return Port == null ? $"{Scheme}://{hostText}" : $"{Scheme}://{hostText}:{Port}";
    }

    /// <summary>
    /// Parses <paramref name="text"/> as an IPv6 address without brackets and
    /// serializes it as the URL Standard does: lowercase hexadecimal pieces
    /// without leading zeros, the first longest run of two or more zero pieces
    /// written <c>::</c>, and an embedded IPv4 address written as two pieces.
    /// Returns <c>null</c> if it is not a valid IPv6 address. This follows the
    /// URL Standard's IPv6 parser.
    /// </summary>
    public static string? SerializeIPv6(string text)
    {
        var address = new int[8];
        int pieceIndex = 0;
        int compress = -1;
        int pointer = 0;
        int length = text.Length;

        if (length > 0 && text[0] == ':')
        {
            if (length < 2 || text[1] != ':') return null;
            pointer = 2;
            pieceIndex = 1;
            compress = pieceIndex;
        }
        while (pointer < length)
        {
            if (pieceIndex >= 8) return null;
            if (text[pointer] == ':')
            {
                if (compress >= 0) return null;
                pointer++;
                pieceIndex++;
                compress = pieceIndex;
                continue;
            }
            int value = 0;
            int digits = 0;
            while (digits < 4 && pointer < length)
            {
                int? digit = HexValue(text[pointer]);
                if (digit == null) break;
                value = value * 0x10 + digit.Value;
                pointer++;
                digits++;
            }
            if (pointer < length && text[pointer] == '.')
            {
                // An embedded IPv4 address fills the last two pieces.
                if (digits == 0 || pieceIndex > 6) return null;
                pointer -= digits;
                int numbersSeen = 0;
                while (pointer < length)
                {
                    if (numbersSeen > 0)
                    {
                        if (text[pointer] != '.' || numbersSeen >= 4) return null;
                        pointer++;
                    }
                    if (pointer >= length || text[pointer] is < '0' or > '9') return null;
                    int number = text[pointer] - '0';
                    pointer++;
                    while (pointer < length && text[pointer] is >= '0' and <= '9')
                    {
                        // No leading zeros, and at most 255.
                        if (number == 0) return null;
                        number = number * 10 + (text[pointer] - '0');
                        if (number > 255) return null;
                        pointer++;
                    }
                    address[pieceIndex] = address[pieceIndex] * 0x100 + number;
                    numbersSeen++;
                    if (numbersSeen is 2 or 4) pieceIndex++;
                }
                if (numbersSeen != 4) return null;
                break;
            }
            if (pointer < length && text[pointer] == ':')
            {
                pointer++;
                if (pointer >= length) return null;
            }
            else if (pointer < length)
            {
                return null;
            }
            address[pieceIndex] = value;
            pieceIndex++;
        }

        if (compress >= 0)
        {
            int swaps = pieceIndex - compress;
            pieceIndex = 7;
            while (pieceIndex != 0 && swaps > 0)
            {
                (address[pieceIndex], address[compress + swaps - 1]) = (address[compress + swaps - 1], address[pieceIndex]);
                pieceIndex--;
                swaps--;
            }
        }
        else if (pieceIndex != 8)
        {
            return null;
        }

        // Find the first longest run of two or more zero pieces.
        int compressed = -1;
        int longest = 1;
        for (int index = 0; index < 8;)
        {
            if (address[index] != 0)
            {
                index++;
                continue;
            }
            int end = index;
            while (end < 8 && address[end] == 0) end++;
            if (end - index > longest)
            {
                compressed = index;
                longest = end - index;
            }
            index = end;
        }

        var output = new StringBuilder();
        for (int piece = 0; piece < 8;)
        {
            if (piece == compressed)
            {
                output.Append(piece == 0 ? "::" : ":");
                piece += longest;
                continue;
            }
            output.Append(address[piece].ToString("x", System.Globalization.CultureInfo.InvariantCulture));
            if (piece != 7) output.Append(':');
            piece++;
        }
        return output.ToString();
    }

    /// <summary>
    /// Parses <paramref name="text"/> as an IPv4 address and serializes it as
    /// the URL Standard does: four decimal numbers in 0...255 joined by
    /// <c>.</c>. Returns <c>null</c> if it is not a valid IPv4 address. One to
    /// four parts (a trailing <c>.</c> aside), each decimal, octal (a leading
    /// <c>0</c>), or hexadecimal (<c>0x</c>); every part but the last at most
    /// 255, and the last filling the remaining bytes, so <c>127.1</c> is
    /// <c>127.0.0.1</c>.
    /// </summary>
    public static string? SerializeIPv4(string text)
    {
        var parts = text.Split('.').ToList();
        if (parts[^1].Length == 0 && parts.Count > 1) parts.RemoveAt(parts.Count - 1);
        if (parts.Count > 4) return null;
        var numbers = new List<long>();
        foreach (string part in parts)
        {
            long? number = Ipv4Number(part);
            if (number == null) return null;
            numbers.Add(number.Value);
        }
        long last = numbers[^1];
        numbers.RemoveAt(numbers.Count - 1);
        if (numbers.Any(n => n > 255) || last >= 1L << (8 * (4 - numbers.Count))) return null;
        long address = last;
        for (int counter = 0; counter < numbers.Count; counter++)
            address += numbers[counter] << (8 * (3 - counter));
        return string.Join(".", new[] { 24, 16, 8, 0 }.Select(shift => ((address >> shift) & 0xff).ToString(System.Globalization.CultureInfo.InvariantCulture)));
    }

    /// <summary>
    /// Parses one part of an IPv4 address: decimal, octal after a leading
    /// <c>0</c>, or hexadecimal after <c>0x</c> or <c>0X</c> (<c>0x</c> alone
    /// is 0). Returns <c>null</c> for an empty part or a digit outside the
    /// radix. Values too large for any IPv4 address are clamped, so they never
    /// overflow.
    /// </summary>
    private static long? Ipv4Number(string part)
    {
        if (part.Length == 0) return null;
        string input = part;
        int radix = 10;
        if (input.Length >= 2 && input[0] == '0' && input[1] is 'x' or 'X')
        {
            input = input.Substring(2);
            radix = 16;
        }
        else if (input.Length >= 2 && input[0] == '0')
        {
            input = input.Substring(1);
            radix = 8;
        }
        long value = 0;
        foreach (char c in input)
        {
            int? digit = HexValue(c);
            if (digit == null || digit >= radix) return null;
            value = Math.Min(value * radix + digit.Value, 1L << 33);
        }
        return value;
    }

    /// <summary>
    /// Whether the host <paramref name="text"/> ends in a number, so that the
    /// URL Standard parses it as an IPv4 address: its last label (a trailing
    /// <c>.</c> aside) is decimal digits, or a number that
    /// <see cref="Ipv4Number"/> accepts, such as <c>0x7f</c>.
    /// </summary>
    private static bool EndsInANumber(string text)
    {
        var parts = text.Split('.').ToList();
        if (parts[^1].Length == 0 && parts.Count > 1) parts.RemoveAt(parts.Count - 1);
        string last = parts[^1];
        if (last.Length > 0 && last.All(c => c is >= '0' and <= '9')) return true;
        return Ipv4Number(last) != null;
    }

    private static int? HexValue(char c) => c switch
    {
        >= '0' and <= '9' => c - '0',
        >= 'a' and <= 'f' => c - 'a' + 10,
        >= 'A' and <= 'F' => c - 'A' + 10,
        _ => null,
    };

    private static bool IsAsciiLetter(char c) => c is >= 'a' and <= 'z' or >= 'A' and <= 'Z';

    private static bool IsAsciiLetterOrDigit(char c) => IsAsciiLetter(c) || c is >= '0' and <= '9';

    /// <summary>
    /// Whether <paramref name="c"/> may appear in an allowlist entry's host
    /// name or IPv4 address: an ASCII letter or digit, <c>-</c>, <c>.</c>, or
    /// <c>_</c>. This rejects wildcards, Unicode, and percent-encoding, which
    /// no origin Chromium reports contains.
    /// </summary>
    private static bool IsHostCharacter(char c) => IsAsciiLetterOrDigit(c) || c is '-' or '.' or '_';

    /// <summary>Whether <paramref name="c"/> may appear between the brackets of an IPv6 address.</summary>
    private static bool IsIPv6Character(char c) => HexValue(c) != null || c is ':' or '.';
}

/// <summary>The allowlist of one module, with its origins parsed.</summary>
internal sealed class OriginRule
{
    /// <summary>The allowed origins, or <c>null</c> for any origin.</summary>
    private readonly HashSet<WebOrigin>? _origins;

    private OriginRule(HashSet<WebOrigin>? origins) => _origins = origins;

    /// <summary>
    /// Parses <paramref name="allowed"/>, or throws
    /// <see cref="BridgeOriginException"/> for the first entry (in ordinal
    /// order) that is not a valid origin.
    /// </summary>
    public static OriginRule Parse(AllowedOrigins allowed)
    {
        switch (allowed)
        {
            case AllowedOrigins.OriginList list:
                var origins = new HashSet<WebOrigin>();
                foreach (string text in list.Entries)
                    origins.Add(WebOrigin.Parse(text) ?? throw new BridgeOriginException(text));
                return new OriginRule(origins);
            default:
                return new OriginRule(null);
        }
    }

    /// <summary>Whether web content from <paramref name="origin"/> (<c>null</c> for an opaque origin) may call the module.</summary>
    public bool Allows(WebOrigin? origin) =>
        _origins == null || (origin != null && _origins.Contains(origin));

    /// <summary>
    /// Whether the rule allows any exact origin: it has a non-empty set of
    /// them. <see cref="AllowedOrigins.AnyOrigin"/> (no set) and an empty list (an
    /// empty set) do not — an opaque origin matches no entry, and no origin
    /// matches an empty one — so under either, knowing a document's origin
    /// cannot make delivery eligible (BridgeCore, issue #196).
    /// </summary>
    public bool HasExactOrigins => _origins is { Count: > 0 };
}

/// <summary>
/// An entry of an origin allowlist is not an origin of the form
/// <c>scheme://host</c> or <c>scheme://host:port</c>. The core wraps it in a
/// <see cref="BridgeRegistrationException"/> with
/// <see cref="BridgeRegistrationException.Reason.InvalidOrigin"/> before it
/// reaches the app.
/// </summary>
internal sealed class BridgeOriginException : ArgumentException
{
    public BridgeOriginException(string entry) : base($"Not a valid origin: {entry}") => Entry = entry;

    /// <summary>The entry that is not an origin.</summary>
    public string Entry { get; }
}
