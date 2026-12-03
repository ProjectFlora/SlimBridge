import Foundation
import XCTest
@testable import SlimBridge

/// Parsing, normalization, and matching of origins for the per-module
/// allowlist.
final class OriginTests: XCTestCase {
    func testParsesAndNormalizesAllowlistEntries() {
        XCTAssertEqual(WebOrigin(parsing: "https://app.example")?.description, "https://app.example")
        XCTAssertEqual(WebOrigin(parsing: "https://app.example/")?.description, "https://app.example")
        XCTAssertEqual(WebOrigin(parsing: "HTTPS://App.EXAMPLE:443")?.description, "https://app.example")
        XCTAssertEqual(WebOrigin(parsing: "http://app.example:80")?.description, "http://app.example")
        XCTAssertEqual(WebOrigin(parsing: "http://app.example:8080")?.description, "http://app.example:8080")
        XCTAssertEqual(WebOrigin(parsing: "https://app.example:80")?.description, "https://app.example:80")
        XCTAssertEqual(WebOrigin(parsing: "slimbridge-test://app")?.description, "slimbridge-test://app")
        XCTAssertEqual(WebOrigin(parsing: "http://127.0.0.1:3000")?.description, "http://127.0.0.1:3000")
        XCTAssertEqual(WebOrigin(parsing: "http://[::1]:8080")?.description, "http://[::1]:8080")
        XCTAssertEqual(WebOrigin(parsing: "https://[::1]:443/")?.description, "https://[::1]")
        XCTAssertEqual(WebOrigin(parsing: "http://app.example:65535")?.description, "http://app.example:65535")
    }

    func testLowercasesTheHostsOfEveryScheme() {
        // WebKit lowercases the host of every origin it reports, custom
        // schemes included, so entries are compared in lowercase too.
        XCTAssertEqual(WebOrigin(parsing: "SlimBridge-Test://APP")?.description, "slimbridge-test://app")
        XCTAssertEqual(WebOrigin(parsing: "HTTPS://APP.example")?.description, "https://app.example")

        let rule = try? OriginRule(.origins(["slimbridge-test://App"]))
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "slimbridge-test", host: "app", port: 0)), true)
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "slimbridge-test", host: "other", port: 0)), false)

        let special = try? OriginRule(.origins(["https://app.example"]))
        XCTAssertEqual(special?.allows(WebOrigin(scheme: "https", host: "APP.example", port: 443)), true)
    }

    func testKeepsAnExplicitZeroPortApart() {
        // WKSecurityOrigin reports 0 both for an omitted port and for an
        // explicit `:0`, which WebKit treats as another origin.
        let explicit = WebOrigin(scheme: "slimbridge-test", host: "app", port: 0, explicitZeroPort: true)
        XCTAssertEqual(explicit?.description, "slimbridge-test://app:0")
        XCTAssertNotEqual(explicit, WebOrigin(scheme: "slimbridge-test", host: "app", port: 0))
        XCTAssertEqual(
            WebOrigin(scheme: "https", host: "app.example", port: 443, explicitZeroPort: true),
            WebOrigin(parsing: "https://app.example"))

        XCTAssertTrue(WebOrigin.hasExplicitZeroPort(URL(string: "slimbridge-test://app:0/")))
        XCTAssertTrue(WebOrigin.hasExplicitZeroPort(URL(string: "blob:slimbridge-test://app:0/1234")))
        XCTAssertFalse(WebOrigin.hasExplicitZeroPort(URL(string: "slimbridge-test://app/")))
        XCTAssertFalse(WebOrigin.hasExplicitZeroPort(URL(string: "blob:slimbridge-test://app/1234")))
        XCTAssertFalse(WebOrigin.hasExplicitZeroPort(URL(string: "https://app.example:8443/")))
        XCTAssertFalse(WebOrigin.hasExplicitZeroPort(URL(string: "about:blank")))
        XCTAssertFalse(WebOrigin.hasExplicitZeroPort(nil))

        let rule = try? OriginRule(.origins(["slimbridge-test://app"]))
        XCTAssertEqual(rule?.allows(explicit), false)
        XCTAssertEqual(try? OriginRule(.anyOrigin).allows(explicit), true)
    }

    func testKeepsInternationalizedHostsInTheirASCIIForm() {
        // WebKit reports the ASCII (Punycode) form, which Foundation would
        // decode to Unicode.
        XCTAssertEqual(WebOrigin(parsing: "https://xn--bcher-kva.example")?.description, "https://xn--bcher-kva.example")
        XCTAssertEqual(
            WebOrigin(parsing: "https://XN--Bcher-KVA.example:8443/"),
            WebOrigin(scheme: "https", host: "xn--bcher-kva.example", port: 8443)
        )
        XCTAssertNil(WebOrigin(parsing: "https://bücher.example"))
    }

    func testCanonicalizesIPv6Hosts() {
        // WebKit serializes IPv6 hosts as the URL Standard does, so an entry
        // written another way must still match.
        XCTAssertEqual(WebOrigin(parsing: "http://[0:0:0:0:0:0:0:1]:8080")?.description, "http://[::1]:8080")
        XCTAssertEqual(WebOrigin(parsing: "https://[2001:DB8:0000:0:1:0:0:1]")?.description, "https://[2001:db8::1:0:0:1]")
        XCTAssertEqual(WebOrigin(parsing: "https://[::ffff:192.168.0.1]")?.description, "https://[::ffff:c0a8:1]")

        let rule = try? OriginRule(.origins(["http://[0:0:0:0:0:0:0:1]:8080"]))
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "http", host: "[::1]", port: 8080)), true)
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "http", host: "::1", port: 8080)), true)
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "http", host: "::2", port: 8080)), false)

        for (text, expected) in [
            ("::", "::"), ("::1", "::1"), ("1::", "1::"), ("1:0:0:0:0:0:0:0", "1::"),
            ("1:0:0:2:0:0:0:3", "1:0:0:2::3"), ("1:0:0:2:0:0:3:4", "1::2:0:0:3:4"),
            ("1:0:2:3:4:5:6:7", "1:0:2:3:4:5:6:7"), ("0001:02:003:4:5:6:7:8", "1:2:3:4:5:6:7:8"),
            ("::0.0.0.1", "::1"), ("1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304"),
        ] {
            XCTAssertEqual(WebOrigin.serializedIPv6(text), expected, text)
        }
        for text in [
            ":", ":1", "1:", "1::2::3", "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7::8",
            "12345::", "::1.2.3", "::1.2.3.4.5", "::1.2.3.256", "::01.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "::1.2.3.4:5",
        ] {
            XCTAssertNil(WebOrigin.serializedIPv6(text), text)
        }
    }

    func testCanonicalizesIPv4Hosts() {
        // WebKit parses the host of a special scheme that ends in a number as
        // an IPv4 address and reports it in dotted decimal, so an entry
        // written another way must still match.
        XCTAssertEqual(WebOrigin(parsing: "http://127.1:3000")?.description, "http://127.0.0.1:3000")
        XCTAssertEqual(WebOrigin(parsing: "http://0x7F.0.0.1")?.description, "http://127.0.0.1")
        XCTAssertEqual(WebOrigin(parsing: "https://0177.0.0.1/")?.description, "https://127.0.0.1")
        XCTAssertEqual(WebOrigin(parsing: "ws://2130706433")?.description, "ws://127.0.0.1")
        // Other schemes have opaque hosts, which WebKit does not parse as
        // IPv4 addresses.
        XCTAssertEqual(WebOrigin(parsing: "slimbridge-test://127.1")?.description, "slimbridge-test://127.1")

        let rule = try? OriginRule(.origins(["http://127.1:3000"]))
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "http", host: "127.0.0.1", port: 3000)), true)
        XCTAssertEqual(rule?.allows(WebOrigin(scheme: "http", host: "127.0.0.2", port: 3000)), false)

        for (text, expected) in [
            ("1.2.3.4", "1.2.3.4"), ("127.1", "127.0.0.1"), ("127.0.1", "127.0.0.1"),
            ("192.168.257", "192.168.1.1"), ("2130706433", "127.0.0.1"), ("0x7F000001", "127.0.0.1"),
            ("0x7f.1", "127.0.0.1"), ("0177.0.0.1", "127.0.0.1"), ("010.0x10.0", "8.16.0.0"),
            ("127.0.0.1.", "127.0.0.1"), ("0x", "0.0.0.0"), ("0", "0.0.0.0"), ("255.255.255.255", "255.255.255.255"),
        ] {
            XCTAssertEqual(WebOrigin.serializedIPv4(text), expected, text)
        }
        for text in [
            "", ".", "1..2", "1.2.3.4.5", "256.0.0.1", "1.2.3.256", "1.2.65536", "4294967296",
            "99999999999999999999999", "09.1.1.1", "0x1g", "app.123", "1.2.3.4..",
        ] {
            XCTAssertNil(WebOrigin.serializedIPv4(text), text)
        }
    }

    func testRejectsEntriesThatAreNotOrigins() {
        for text in [
            "", "app.example", "https://", "https://app.example/path", "https://app.example?q=1",
            "https://app.example#top", "https://user@app.example", "https://user:pw@app.example",
            "https://app.example:0", "https://*.app.example", "*", "about:blank", "mailto:a@app.example",
            // Explicit ports must be digits in 1...65535.
            "https://app.example:", "https://app.example:65536", "https://app.example:99999999999999999999",
            "https://app.example:-1", "https://app.example:+443", "https://app.example:44a",
            "https://app.example:%34%34%33", "http://[::1]:", "http://[::1]:99999999999999999999",
            // Invalid IPv6 addresses.
            "http://[1::2::3]", "http://[1:2:3]",
            // Hosts of special schemes that end in a number but are not
            // valid IPv4 addresses.
            "http://256.0.0.1", "http://1.2.3.4.5", "https://app.123", "https://09.0.0.1",
            // Percent-encoded hosts.
            "https://app%2Eexample", "https://%61pp.example",
        ] {
            XCTAssertNil(WebOrigin(parsing: text), text)
        }
    }

    func testCreatesOriginsFromWebKitParts() {
        // WKSecurityOrigin reports port 0 for the scheme's default port.
        XCTAssertEqual(WebOrigin(scheme: "https", host: "app.example", port: 0), WebOrigin(parsing: "https://app.example"))
        XCTAssertEqual(WebOrigin(scheme: "https", host: "app.example", port: 443), WebOrigin(parsing: "https://app.example"))
        XCTAssertEqual(WebOrigin(scheme: "http", host: "app.example", port: 8080)?.description, "http://app.example:8080")
        XCTAssertEqual(WebOrigin(scheme: "http", host: "[::1]", port: 8080)?.description, "http://[::1]:8080")
        XCTAssertEqual(WebOrigin(scheme: "http", host: "::1", port: 8080), WebOrigin(scheme: "http", host: "[::1]", port: 8080))
        // Opaque origins.
        XCTAssertNil(WebOrigin(scheme: "", host: "", port: 0))
        XCTAssertNil(WebOrigin(scheme: "file", host: "", port: 0))
    }

    func testRulesMatchExactOrigins() throws {
        let rule = try OriginRule(.origins(["https://app.example", "http://localhost:3000"]))
        XCTAssertTrue(rule.allows(WebOrigin(scheme: "https", host: "app.example", port: 0)))
        XCTAssertTrue(rule.allows(WebOrigin(scheme: "http", host: "localhost", port: 3000)))
        XCTAssertFalse(rule.allows(WebOrigin(scheme: "http", host: "app.example", port: 0)))
        XCTAssertFalse(rule.allows(WebOrigin(scheme: "https", host: "www.app.example", port: 0)))
        XCTAssertFalse(rule.allows(WebOrigin(scheme: "https", host: "app.example", port: 8443)))
        XCTAssertFalse(rule.allows(WebOrigin(scheme: "http", host: "localhost", port: 0)))
        XCTAssertFalse(rule.allows(nil))

        XCTAssertFalse(try OriginRule(.origins([])).allows(WebOrigin(scheme: "https", host: "app.example", port: 0)))

        let any = try OriginRule(.anyOrigin)
        XCTAssertTrue(any.allows(WebOrigin(scheme: "https", host: "evil.example", port: 0)))
        XCTAssertTrue(any.allows(nil))
    }

    func testRulesRejectInvalidEntries() {
        XCTAssertThrowsError(try OriginRule(.origins(["https://app.example", "app.example"]))) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidOrigin("app.example"))
        }
        XCTAssertThrowsError(try OriginRule(.origins(["https://app.example:99999999999999999999"]))) { error in
            XCTAssertEqual(error as? BridgeRegistrationError, .invalidOrigin("https://app.example:99999999999999999999"))
        }
    }

    func testModuleNames() {
        XCTAssertTrue(ProtocolRules.isValidModuleName("math"))
        XCTAssertTrue(ProtocolRules.isValidModuleName("myModule2"))
        XCTAssertFalse(ProtocolRules.isValidModuleName(""))
        XCTAssertFalse(ProtocolRules.isValidModuleName("Math"))
        XCTAssertFalse(ProtocolRules.isValidModuleName("math.add"))
        XCTAssertFalse(ProtocolRules.isValidModuleName("my-module"))
        XCTAssertEqual(ProtocolRules.module(of: "math.add"), "math")
        XCTAssertEqual(ProtocolRules.module(of: "a.b.c"), "a")
    }
}
