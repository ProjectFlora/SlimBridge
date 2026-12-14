//
// Origins of web content and the per-module origin allowlist (issue #15).
//

import Foundation

/// The origins that may use the bridge, for one module's methods or for
/// delivery. Set a module's allowlist with
/// ``Bridge/setAllowedOrigins(_:forModule:)``, and the delivery allowlist
/// with ``Bridge/setDeliveryAllowedOrigins(_:)``.
///
/// A module without an allowlist is not callable from any origin. Delivery
/// is closed until a delivery allowlist is set.
public enum AllowedOrigins: Sendable, Equatable {
    /// Only these exact origins, each written `scheme://host` or
    /// `scheme://host:port`, such as `https://app.example`. There are no
    /// wildcards: `https://app.example` does not allow
    /// `https://www.app.example` or `http://app.example`. An empty set allows
    /// no origin.
    case origins(Set<String>)
    /// Any origin, opaque origins (`about:blank`, `data:`, `file:`, a page
    /// loaded without a base URL) included. Use it only for modules that are
    /// safe to expose to any web content, and for delivery whose events and
    /// calls carry nothing to a page that must not see them.
    case anyOrigin
}

/// The origin of web content (RFC 6454): a scheme, a host, and a port, compared
/// exactly after normalization.
struct WebOrigin: Hashable, Sendable, CustomStringConvertible {
    /// The scheme, in lowercase.
    let scheme: String
    /// The host, in lowercase, as WebKit reports it for every scheme (a page
    /// at `app://Local/` has the origin `app://local`); an IP address in the
    /// form the URL Standard serializes it (`127.0.0.1`, not `127.1`; `::1`
    /// without brackets, not `0:0:0:0:0:0:0:1`).
    let host: String
    /// The port, or `nil` for the scheme's default port. An explicit `:0`,
    /// which only a frame's URL can show, is kept as 0; no allowlist entry
    /// has that port.
    let port: Int?

    /// Creates an origin from its parts, as `WKSecurityOrigin` reports them.
    ///
    /// Returns `nil` for an opaque origin (an empty scheme or host), for a
    /// host with `:` that is not a valid IPv6 address, for a host of a
    /// special scheme (`http`, `https`, `ws`, `wss`, `ftp`, `file`) that ends
    /// in a number but is not a valid IPv4 address, and for a port outside
    /// 0...65535. A port of 0, or the scheme's default port, is stored as
    /// `nil`, unless `explicitZeroPort` says the frame's URL has `:0`.
    ///
    /// - Parameter explicitZeroPort: Whether the port is an explicit `:0`
    ///   rather than an omitted one. `WKSecurityOrigin` reports both as 0,
    ///   but WebKit treats them as different origins
    ///   (`slimbridge-test://app:0` is not `slimbridge-test://app`).
    init?(scheme: String, host: String, port: Int, explicitZeroPort: Bool = false) {
        var host = host
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        guard !scheme.isEmpty, !host.isEmpty, (0...65535).contains(port) else { return nil }
        let scheme = scheme.lowercased()
        if host.contains(":") {
            // The same IPv6 address can be written in many ways; compare the
            // one form WebKit reports.
            guard let address = Self.serializedIPv6(host) else { return nil }
            host = address
        } else if Self.specialSchemes.contains(scheme), Self.endsInANumber(host) {
            // So can an IPv4 address (`127.1`, `0x7f.0.0.1`, `0177.0.0.1`),
            // in the host of a special scheme. Other schemes have opaque
            // hosts, which WebKit does not parse as IPv4 addresses.
            guard let address = Self.serializedIPv4(host) else { return nil }
            host = address
        }
        self.scheme = scheme
        // WebKit lowercases the host of every origin, custom schemes
        // included: a page at `slimbridge-test://App/` has the origin
        // `slimbridge-test://app`.
        self.host = host.lowercased()
        if port == 0 {
            self.port = explicitZeroPort ? 0 : nil
        } else {
            self.port = port == Self.defaultPorts[scheme] ? nil : port
        }
    }

    /// Parses an allowlist entry: `scheme://host` or `scheme://host:port`,
    /// optionally followed by `/`. Returns `nil` for anything else, such as
    /// a missing scheme or host, a user, a path, a query, a fragment, or a
    /// port outside 1...65535.
    init?(parsing text: String) {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme,
              components.percentEncodedHost != nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/",
              let authority = Self.hostAndPort(of: text) else {
            return nil
        }
        self.init(scheme: scheme, host: authority.host, port: authority.port ?? 0)
    }

    /// Takes the host and the port (`nil` when none is written) from the text
    /// of an entry that `URLComponents` has already checked.
    ///
    /// They come from the text itself, not from `URLComponents`: Foundation
    /// decodes an ASCII (`xn--`) host to Unicode, which WebKit never reports,
    /// and reads a port that overflows `Int` as no port at all.
    private static func hostAndPort(of text: String) -> (host: String, port: Int?)? {
        guard let separator = text.range(of: "://") else { return nil }
        var authority = text[separator.upperBound...]
        if authority.hasSuffix("/") { authority = authority.dropLast() }

        let host: Substring
        let portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let address = authority[authority.index(after: authority.startIndex)..<close]
            guard !address.isEmpty, address.unicodeScalars.allSatisfy(isIPv6Character) else { return nil }
            host = authority[...close]
            let rest = authority[authority.index(after: close)...]
            if rest.isEmpty {
                portText = nil
            } else if rest.hasPrefix(":") {
                portText = rest.dropFirst()
            } else {
                return nil
            }
        } else {
            let colon = authority.firstIndex(of: ":")
            host = authority[..<(colon ?? authority.endIndex)]
            portText = colon.map { authority[authority.index(after: $0)...] }
            guard !host.isEmpty, host.unicodeScalars.allSatisfy(isHostCharacter) else { return nil }
        }

        guard let portText else { return (String(host), nil) }
        // An explicit port must be digits in 1...65535. Port 0 means "the
        // default port" only in what WebKit reports.
        guard !portText.isEmpty,
              portText.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
              let port = Int(portText), (1...65535).contains(port) else {
            return nil
        }
        return (String(host), port)
    }

    /// Whether the origin of a page at `url` has an explicit `:0` port. A
    /// `blob:` URL carries the origin that created it in its inner URL
    /// (`blob:slimbridge-test://app:0/<uuid>`), so its port is read there.
    static func hasExplicitZeroPort(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.scheme?.lowercased() == "blob" {
            let inner = url.absoluteString.drop(while: { $0 != ":" }).dropFirst()
            return URL(string: String(inner))?.port == 0
        }
        return url.port == 0
    }

    /// The origin as text: `scheme://host` or `scheme://host:port`.
    var description: String {
        let hostText = host.contains(":") ? "[\(host)]" : host
        guard let port else { return "\(scheme)://\(hostText)" }
        return "\(scheme)://\(hostText):\(port)"
    }

    /// Whether `scalar` may appear in an allowlist entry's host name or IPv4
    /// address: an ASCII letter or digit, `-`, `.`, or `_`. This rejects
    /// wildcards (`*`), Unicode, and percent-encoding, which no origin that
    /// WebKit reports contains.
    private static func isHostCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", ".", "_":
            return true
        default:
            return false
        }
    }

    /// Whether `scalar` may appear between the brackets of an IPv6 address:
    /// a hexadecimal digit, `:`, or the `.` of an embedded IPv4 address.
    private static func isIPv6Character(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."f", "A"..."F", "0"..."9", ":", ".":
            return true
        default:
            return false
        }
    }

    /// Parses `text` as an IPv6 address without brackets and serializes it
    /// as the URL Standard does: lowercase hexadecimal pieces without leading
    /// zeros, the first longest run of two or more zero pieces written `::`,
    /// and an embedded IPv4 address written as two pieces. Returns `nil` if
    /// `text` is not a valid IPv6 address.
    ///
    /// This follows the URL Standard's IPv6 parser, which WebKit implements.
    static func serializedIPv6(_ text: String) -> String? {
        let input = Array(text.utf8)
        let colon = UInt8(ascii: ":"), dot = UInt8(ascii: ".")
        var address = [UInt16](repeating: 0, count: 8)
        var pieceIndex = 0
        var compress: Int?
        var pointer = 0

        if input.first == colon {
            guard input.count >= 2, input[1] == colon else { return nil }
            pointer = 2
            pieceIndex = 1
            compress = pieceIndex
        }
        while pointer < input.count {
            guard pieceIndex < 8 else { return nil }
            if input[pointer] == colon {
                guard compress == nil else { return nil }
                pointer += 1
                pieceIndex += 1
                compress = pieceIndex
                continue
            }
            var value: UInt16 = 0
            var length = 0
            while length < 4, pointer < input.count, let digit = hexValue(input[pointer]) {
                value = value * 0x10 + digit
                pointer += 1
                length += 1
            }
            if pointer < input.count, input[pointer] == dot {
                // An embedded IPv4 address fills the last two pieces.
                guard length > 0, pieceIndex <= 6 else { return nil }
                pointer -= length
                var numbersSeen = 0
                while pointer < input.count {
                    if numbersSeen > 0 {
                        guard input[pointer] == dot, numbersSeen < 4 else { return nil }
                        pointer += 1
                    }
                    guard pointer < input.count, let first = decimalValue(input[pointer]) else { return nil }
                    var number = first
                    pointer += 1
                    while pointer < input.count, let digit = decimalValue(input[pointer]) {
                        // No leading zeros, and at most 255.
                        guard number != 0 else { return nil }
                        number = number * 10 + digit
                        guard number <= 255 else { return nil }
                        pointer += 1
                    }
                    address[pieceIndex] = address[pieceIndex] * 0x100 + number
                    numbersSeen += 1
                    if numbersSeen == 2 || numbersSeen == 4 { pieceIndex += 1 }
                }
                guard numbersSeen == 4 else { return nil }
                break
            } else if pointer < input.count, input[pointer] == colon {
                pointer += 1
                guard pointer < input.count else { return nil }
            } else if pointer < input.count {
                return nil
            }
            address[pieceIndex] = value
            pieceIndex += 1
        }

        if let compress {
            var swaps = pieceIndex - compress
            pieceIndex = 7
            while pieceIndex != 0, swaps > 0 {
                address.swapAt(pieceIndex, compress + swaps - 1)
                pieceIndex -= 1
                swaps -= 1
            }
        } else if pieceIndex != 8 {
            return nil
        }

        // Find the first longest run of two or more zero pieces.
        var compressed: Int?
        var longest = 1
        var index = 0
        while index < 8 {
            guard address[index] == 0 else {
                index += 1
                continue
            }
            var end = index
            while end < 8, address[end] == 0 { end += 1 }
            if end - index > longest {
                compressed = index
                longest = end - index
            }
            index = end
        }

        var output = ""
        var piece = 0
        while piece < 8 {
            if piece == compressed {
                output += piece == 0 ? "::" : ":"
                piece += longest
                continue
            }
            output += String(address[piece], radix: 16)
            if piece != 7 { output += ":" }
            piece += 1
        }
        return output
    }

    /// Whether the host `text` ends in a number, so that the URL Standard
    /// parses it as an IPv4 address: its last label (a trailing `.` aside)
    /// is decimal digits, or a number that ``ipv4Number(_:)`` accepts, such
    /// as `0x7f`.
    private static func endsInANumber(_ text: String) -> Bool {
        var parts = text.split(separator: ".", omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true {
            guard parts.count > 1 else { return false }
            parts.removeLast()
        }
        guard let last = parts.last else { return false }
        if !last.isEmpty, last.utf8.allSatisfy({ decimalValue($0) != nil }) { return true }
        return ipv4Number(last) != nil
    }

    /// Parses `text` as an IPv4 address and serializes it as the URL
    /// Standard does: four decimal numbers in 0...255 joined by `.`. Returns
    /// `nil` if `text` is not a valid IPv4 address.
    ///
    /// This follows the URL Standard's IPv4 parser, which WebKit implements:
    /// one to four parts (a trailing `.` aside), each decimal, octal (a
    /// leading `0`), or hexadecimal (`0x`); every part but the last at most
    /// 255, and the last filling the remaining bytes, so `127.1` is
    /// `127.0.0.1`.
    static func serializedIPv4(_ text: String) -> String? {
        var parts = text.split(separator: ".", omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true, parts.count > 1 { parts.removeLast() }
        guard parts.count <= 4 else { return nil }
        var numbers: [UInt64] = []
        for part in parts {
            guard let number = ipv4Number(part) else { return nil }
            numbers.append(number)
        }
        guard let last = numbers.popLast(),
              numbers.allSatisfy({ $0 <= 255 }),
              last < UInt64(1) << (8 * (4 - numbers.count)) else {
            return nil
        }
        var address = last
        for (counter, number) in numbers.enumerated() {
            address += number << (8 * (3 - counter))
        }
        return [24, 16, 8, 0].map { String((address >> $0) & 0xff) }.joined(separator: ".")
    }

    /// Parses one part of an IPv4 address: decimal, octal after a leading
    /// `0`, or hexadecimal after `0x` or `0X` (`0x` alone is 0). Returns `nil`
    /// for an empty part or a digit outside the radix. Values too large for
    /// any IPv4 address are returned as `1 << 33`, so they never overflow.
    private static func ipv4Number(_ part: Substring) -> UInt64? {
        var input = Array(part.utf8)[...]
        guard !input.isEmpty else { return nil }
        var radix: UInt64 = 10
        if input.count >= 2, input[input.startIndex] == UInt8(ascii: "0"),
           input[input.startIndex + 1] == UInt8(ascii: "x") || input[input.startIndex + 1] == UInt8(ascii: "X") {
            input = input.dropFirst(2)
            radix = 16
        } else if input.count >= 2, input[input.startIndex] == UInt8(ascii: "0") {
            input = input.dropFirst()
            radix = 8
        }
        var value: UInt64 = 0
        for byte in input {
            guard let digit = hexValue(byte).map({ UInt64($0) }), digit < radix else { return nil }
            value = min(value * radix + digit, 1 << 33)
        }
        return value
    }

    private static func hexValue(_ byte: UInt8) -> UInt16? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return UInt16(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return UInt16(byte - UInt8(ascii: "a") + 10)
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return UInt16(byte - UInt8(ascii: "A") + 10)
        default: return nil
        }
    }

    private static func decimalValue(_ byte: UInt8) -> UInt16? {
        guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
        return UInt16(byte - UInt8(ascii: "0"))
    }

    private static let defaultPorts: [String: Int] = ["http": 80, "https": 443, "ws": 80, "wss": 443]

    /// The URL Standard's special schemes, whose hosts are domains or IP
    /// addresses rather than opaque text.
    private static let specialSchemes: Set<String> = ["ftp", "file", "http", "https", "ws", "wss"]
}

/// The allowlist of one module, with its origins parsed.
enum OriginRule: Sendable, Equatable {
    case exact(Set<WebOrigin>)
    case any

    /// Parses `allowed`, or throws ``BridgeRegistrationError/invalidOrigin(_:)``
    /// for the first entry (in sorted order) that is not a valid origin.
    init(_ allowed: AllowedOrigins) throws {
        switch allowed {
        case .anyOrigin:
            self = .any
        case .origins(let texts):
            var origins = Set<WebOrigin>()
            for text in texts.sorted() {
                guard let origin = WebOrigin(parsing: text) else {
                    throw BridgeRegistrationError.invalidOrigin(text)
                }
                origins.insert(origin)
            }
            self = .exact(origins)
        }
    }

    /// Whether web content from `origin` (`nil` for an opaque origin) may
    /// call the module.
    func allows(_ origin: WebOrigin?) -> Bool {
        switch self {
        case .any:
            return true
        case .exact(let origins):
            guard let origin else { return false }
            return origins.contains(origin)
        }
    }
}
