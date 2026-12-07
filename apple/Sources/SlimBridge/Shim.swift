//
// The user scripts the adapter injects into each page.
//

import Foundation
import WebKit

enum Shim {
    /// The name of the script message handler the JS bridge posts to. It is
    /// the default channel name of the shim's page bridge (`js/src/transports.ts`).
    static let channelName = "slimbridge"

    /// The global function the JS bridge receives messages through. It is the
    /// default receive name of the WebKit transport (`js/src/transports.ts`).
    static let receiveName = "__slimbridgeReceive"

    /// The name of the script message handler the page-start script posts to.
    static let pageStartName = "__slimbridgePage"

    /// The source of the injectable shim (`Resources/slimbridge.js`, generated
    /// from `js/`).
    static let source: String = {
        guard let url = Bundle.module.url(forResource: "slimbridge", withExtension: "js"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("SlimBridge: Resources/slimbridge.js is missing from the package bundle")
        }
        return text
    }()

    /// Tells the native side that a new page started, before the shim runs.
    ///
    /// Each page posts this first, and WebKit delivers a frame's script
    /// messages in the order they were posted, so the native side resets the
    /// page's handshake state before it receives the page's hello.
    ///
    /// The optional chaining is a self-guard: after the bridge is detached the
    /// handler is gone, and the script must be inert rather than throw on every
    /// new page. The marker comment identifies the bridge's scripts among a
    /// controller's user scripts.
    static let pageStartSource = """
        /*! SlimBridge page-start | do not edit. */
        window.webkit.messageHandlers.\(pageStartName)?.postMessage(null);
        """

    /// The user scripts for each page, in injection order: the page-start
    /// script, then the shim. Both run at document start, in the main frame
    /// only, in the page content world (where pages use the `SlimBridge` global).
    @MainActor
    static func userScripts(injectsShim: Bool) -> [WKUserScript] {
        var scripts = [
            WKUserScript(source: pageStartSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page),
        ]
        if injectsShim {
            scripts.append(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        return scripts
    }

    /// The function body that hands one message to the page's bridge. The
    /// message and the function name are passed as arguments, never in the
    /// source text. It returns `true` so that WebKit always has a result to
    /// return.
    static let deliverSource = """
        const f = globalThis[receiveName];
        if (typeof f === 'function') f(message);
        return true;
        """
}
