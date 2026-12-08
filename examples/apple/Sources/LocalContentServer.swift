import Foundation
import WebKit

/// Serves the files bundled in the app's `web` folder at `example://local/`.
///
/// The page needs a real origin for the allowlist to match: a page loaded from
/// `file://`, or with `loadHTMLString(_:baseURL: nil)`, has an opaque origin,
/// which matches no allowlist entry (see "Origins and frames" in
/// apple/README.md). Served from this handler, the page's origin is
/// `example://local`.
@MainActor
final class LocalContentServer: NSObject, WKURLSchemeHandler {
    static let scheme = "example"
    static let host = "local"
    /// The origin of every page this handler serves.
    static let origin = "\(scheme)://\(host)"
    static let startURL = URL(string: "\(origin)/index.html")!

    private let root: URL?

    init(bundle: Bundle = .main) {
        root = bundle.resourceURL?.appending(path: "web", directoryHint: .isDirectory).standardizedFileURL
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, let file = fileURL(for: url),
              let data = try? Data(contentsOf: file)
        else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": Self.contentType(for: file)]
        )!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        // Responses are sent at once in `start`, so there is nothing to stop.
    }

    /// The bundled file for `url`, or `nil` if it is not under `web/`.
    private func fileURL(for url: URL) -> URL? {
        guard let root, url.host() == Self.host else { return nil }
        var path = url.path(percentEncoded: false)
        if path.isEmpty || path.hasSuffix("/") { path += "index.html" }
        let file = root.appending(path: path).standardizedFileURL
        // Refuse paths that leave the web folder, such as "/../Info.plist".
        guard file.path.hasPrefix(root.path + "/") else { return nil }
        return file
    }

    private static func contentType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "html": "text/html; charset=utf-8"
        case "js": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        default: "application/octet-stream"
        }
    }
}
