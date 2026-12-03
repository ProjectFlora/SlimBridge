//
// Origins of web content and the per-module origin allowlist (issue #15).
//

import Foundation

/// The origins that may call the methods of one module. Set it with
/// ``Bridge/setAllowedOrigins(_:forModule:)``.
///
/// A module without an allowlist is not callable from any origin.
public enum AllowedOrigins: Sendable, Equatable {
    /// Only these exact origins, each written `scheme://host` or
    /// `scheme://host:port`, such as `https://app.example`. There are no
    /// wildcards: `https://app.example` does not allow
    /// `https://www.app.example` or `http://app.example`. An empty set allows
    /// no origin.
    case origins(Set<String>)
    /// Any origin, opaque origins (`about:blank`, `data:`, `file:`, a page
    /// loaded without a base URL) included. Use it only for modules that are
    /// safe to expose to any web content.
    case anyOrigin
}

/// The origin of web content (RFC 6454): a scheme, a host, and a port, compared
/// exactly after normalization.
struct WebOrigin: Hashable, Sendable, CustomStringConvertible {
    /// The scheme, in lowercase.
    let scheme: String
    /// The host, in lowercase; an IPv6 address without brackets.
    let host: String
    /// The port, or `nil` for the scheme's default port.
    let port: Int?

    /// Creates an origin from its parts, as `WKSecurityOrigin` reports them.
    ///
    /// Returns `nil` for an opaque origin (an empty scheme or host) and for a
    /// port outside 0...65535. A port of 0, or the scheme's default port, is
    /// stored as `nil`.
    init?(scheme: String, host: String, port: Int) {
        var host = host
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        guard !scheme.isEmpty, !host.isEmpty, (0...65535).contains(port) else { return nil }
        let scheme = scheme.lowercased()
        self.scheme = scheme
        self.host = host.lowercased()
        self.port = port == 0 || port == Self.defaultPorts[scheme] ? nil : port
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

    private static let defaultPorts: [String: Int] = ["http": 80, "https": 443, "ws": 80, "wss": 443]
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
