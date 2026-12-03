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
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        if port == 0 || port == Self.defaultPorts[self.scheme] {
            self.port = nil
        } else {
            self.port = port
        }
    }

    /// Parses an allowlist entry: `scheme://host` or `scheme://host:port`,
    /// optionally followed by `/`. Returns `nil` for anything else, such as
    /// a missing scheme or host, a user, a path, a query, or a fragment.
    init?(parsing text: String) {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme,
              let host = components.percentEncodedHost,
              host.unicodeScalars.allSatisfy(Self.isHostCharacter),
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil,
              components.percentEncodedPath.isEmpty || components.percentEncodedPath == "/" else {
            return nil
        }
        // Port 0 means "the default port" only in what WebKit reports.
        if let port = components.port, port <= 0 { return nil }
        self.init(scheme: scheme, host: host, port: components.port ?? 0)
    }

    /// The origin as text: `scheme://host` or `scheme://host:port`.
    var description: String {
        let hostText = host.contains(":") ? "[\(host)]" : host
        guard let port else { return "\(scheme)://\(hostText)" }
        return "\(scheme)://\(hostText):\(port)"
    }

    /// Whether `scalar` may appear in an allowlist entry's host: an ASCII
    /// letter or digit, `-`, `.`, `_`, or the `[`, `]`, and `:` of an IPv6
    /// address. This rejects wildcards (`*`) and percent-encoding, which no
    /// origin that WebKit reports contains.
    private static func isHostCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "a"..."z", "A"..."Z", "0"..."9", "-", ".", "_", "[", "]", ":":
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
