import Foundation
import Observation
import SlimBridge
import WebKit

/// Sets up the bridge and the web view, and runs the app's side of the demo.
///
/// The controller keeps a strong reference to the bridge for as long as the
/// web view uses it: WebKit holds the bridge only weakly.
@MainActor
@Observable
final class BridgeController {
    /// What happened, newest first: diagnostics, and the results of the
    /// app's emits and calls.
    private(set) var log: [String] = []
    /// Whether the `secret` module allows the page's origin.
    private(set) var secretAllowed = false

    let webView: WKWebView

    @ObservationIgnored private let bridge: Bridge
    @ObservationIgnored private let contentServer = LocalContentServer()
    @ObservationIgnored private var tickCount = 0

    init() {
        // 1. Create the bridge. Protocol problems, such as a refused request,
        //    are reported to onDiagnostic; nothing reported there reaches
        //    the page.
        weak var weakSelf: BridgeController?
        bridge = Bridge(options: .init(onDiagnostic: { diagnostic in
            weakSelf?.append("diagnostic \(diagnostic.kind): \(diagnostic.message)")
        }))

        // 2. Register the methods the page may call. Handlers run off the
        //    main actor.
        do {
            try bridge.register("demo.add") { (params: AddParams) async throws -> Int in
                // A plain `+` would trap on overflow and end the app; answer
                // the page with an application error instead. Application
                // errors use codes outside the protocol's reserved range.
                let (sum, overflow) = params.a.addingReportingOverflow(params.b)
                guard !overflow else {
                    throw BridgeError(code: 1, message: "The sum is outside the supported integer range")
                }
                return sum
            }
            try bridge.register("demo.status") { () async throws -> Status in
                Status(platform: Status.currentPlatform, time: Date().ISO8601Format())
            }
            try bridge.register("secret.key") { () async throws -> String in
                "not-a-real-key"
            }

            // 3. Allow the page's origin for the `demo` module only. The
            //    `secret` module has no allowlist yet, so no page may call
            //    it: the page gets -32000 (Origin not allowed).
            try bridge.setAllowedOrigins(.origins([LocalContentServer.origin]), forModule: "demo")

            // 4. Delivery is closed by default: the app's events and calls
            //    reach the page only while its origin is on the delivery
            //    allowlist. Allow the page's origin, so the Emit and Call
            //    buttons below deliver.
            try bridge.setDeliveryAllowedOrigins(.origins([LocalContentServer.origin]))
        } catch {
            // The names and origins above are constants, so this only fails
            // if they are edited into invalid ones.
            fatalError("SlimBridge setup failed: \(error)")
        }

        // 5. Attach the bridge before creating the web view, then load the
        //    page from the custom scheme, so that it has a real origin.
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(contentServer, forURLScheme: LocalContentServer.scheme)
        bridge.attach(to: configuration)
        webView = WKWebView(frame: .zero, configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.load(URLRequest(url: LocalContentServer.startURL))

        weakSelf = self
    }

    /// Allows or disallows the page's origin for the `secret` module.
    func setSecretAllowed(_ allowed: Bool) {
        if allowed {
            do {
                try bridge.setAllowedOrigins(.origins([LocalContentServer.origin]), forModule: "secret")
            } catch {
                append("setAllowedOrigins failed: \(error)")
                return
            }
            append("secret: allowed \(LocalContentServer.origin)")
        } else {
            bridge.removeAllowedOrigins(forModule: "secret")
            append("secret: removed the allowlist")
        }
        secretAllowed = allowed
    }

    /// Sends a `demo.tick` event to the page.
    func emitTick() {
        tickCount += 1
        do {
            try bridge.emit("demo.tick", data: [
                "count": .number(String(tickCount)),
                "at": .string(Date().ISO8601Format()),
            ])
            append("emit demo.tick #\(tickCount)")
        } catch {
            append("emit demo.tick failed: \(error)")
        }
    }

    /// Runs `page.getState`, a method the page registered.
    func callPageState() {
        Task {
            do {
                let state: JSONValue = try await bridge.call("page.getState", timeout: .seconds(5))
                append("page.getState → \(state.jsonText)")
            } catch let error as BridgeError {
                append("page.getState failed: \(error.code) \(error.message)")
            } catch {
                append("page.getState failed: \(error)")
            }
        }
    }

    /// Reloads the page. The bridge reconnects to the new page by itself.
    func reload() {
        webView.load(URLRequest(url: LocalContentServer.startURL))
        append("reload")
    }

    private func append(_ line: String) {
        log.insert(line, at: 0)
        if log.count > 50 { log.removeLast() }
    }
}

/// The params of `demo.add`: the page sends `{ a, b }`.
private struct AddParams: Decodable {
    var a: Int
    var b: Int
}

/// The result of `demo.status`.
private struct Status: Encodable {
    var platform: String
    var time: String

    static var currentPlatform: String {
        #if os(macOS)
        "macOS"
        #else
        "iOS"
        #endif
    }
}
