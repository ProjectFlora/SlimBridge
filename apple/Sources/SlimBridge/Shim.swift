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

    /// The kinds of page-start messages (`kind` in the message body).
    enum PageMessageKind: String {
        /// A new page started (document start).
        case start
        /// WebKit restored the page from its back/forward cache.
        case restore
        /// The page was already loaded when the bridge attached to its web
        /// view: it gets a token, and its state is kept.
        case attach
    }

    /// The page-start script, which posts `{ kind, page }` to the
    /// `__slimbridgePage` handler. `kind` is `firstKind` at once, then
    /// `restore` each time WebKit restores the page from its back/forward
    /// cache; `page` is a random token made once for the page.
    ///
    /// Each page posts `start` first, and WebKit delivers a frame's script
    /// messages in the order they were posted, so the native side resets the
    /// page's handshake state before it receives the page's hello. User
    /// scripts do not run again when a page is restored from the back/forward
    /// cache, but the `pageshow` listener lives in the page and survives with
    /// it, so the native side can switch back to the restored page's own
    /// handshake state (spec §13.4). An event the page dispatches itself is
    /// not trusted and is ignored.
    ///
    /// The listener uses the capture phase, which runs before the page's own
    /// `pageshow` listeners on `window`, even those registered before it (on
    /// a page the bridge attached to late): a page listener that calls the
    /// native side on a restore posts after the restore message.
    ///
    /// The script runs once per page: the `attach` script, evaluated in a
    /// page that a navigation replaced in the meantime, does nothing in a
    /// page whose page-start script already ran, so the page has one token.
    ///
    /// The script is inert after the bridge is detached: it looks the
    /// handler up on each post, with optional chaining, so it neither throws
    /// on a new page nor posts once the handler is gone. The marker comment
    /// identifies the bridge's scripts among a controller's user scripts.
    static func pageScript(firstKind: PageMessageKind) -> String {
        """
        /*! SlimBridge page-start | do not edit. */
        (() => {
          const marker = Symbol.for('\(pageStartName)');
          if (Object.hasOwn(window, marker)) return;
          Object.defineProperty(window, marker, { value: true });
          const post = (kind, page) => window.webkit?.messageHandlers?.\(pageStartName)?.postMessage({ kind, page });
          const bytes = crypto.getRandomValues(new Uint8Array(16));
          const page = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
          post('\(firstKind.rawValue)', page);
          window.addEventListener('pageshow', (event) => {
            if (event.persisted && event.isTrusted) post('\(PageMessageKind.restore.rawValue)', page);
          }, { capture: true });
        })();
        """
    }

    /// The page-start script that runs at document start in every page.
    static let pageStartSource = pageScript(firstKind: .start)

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
    /// message, the function name, and `failOnMissingReceiver` are passed as
    /// arguments, never in the source text.
    ///
    /// If the receive function is absent and `failOnMissingReceiver` is true,
    /// the script throws, so that WebKit reports a failed delivery: the
    /// native side settles the request with -32004 (spec §13.6) instead of
    /// letting it time out, or wait forever, and sends the hello result as
    /// the reply instead. With it false (`slimbridge.ready`) it returns
    /// `false` instead: the page's own hello completes the handshake without
    /// the delivery channel, so a receiver that is not there yet is no
    /// failure.
    static let deliverSource = """
        const f = globalThis[receiveName];
        if (typeof f !== 'function') {
          if (failOnMissingReceiver) throw new Error('SlimBridge: the receive function is missing');
          return false;
        }
        f(message);
        return true;
        """
}
