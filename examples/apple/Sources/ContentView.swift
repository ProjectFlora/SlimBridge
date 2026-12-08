import SwiftUI
import WebKit

/// The native controls beside the web view (above it in a compact width).
struct ContentView: View {
    @State private var controller = BridgeController()
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var isCompact: Bool { sizeClass == .compact }
    #else
    private let isCompact = false
    #endif

    var body: some View {
        if isCompact {
            VStack(spacing: 0) {
                controls.frame(maxHeight: 320)
                Divider()
                WebView(webView: controller.webView)
            }
        } else {
            HStack(spacing: 0) {
                controls.frame(width: 300)
                Divider()
                WebView(webView: controller.webView)
            }
            .frame(minWidth: 760, minHeight: 520)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("App side").font(.headline)

            Button("Emit demo.tick") { controller.emitTick() }
            Button("Call page.getState") { controller.callPageState() }
            Toggle("Allow the page to call secret.*", isOn: Binding(
                get: { controller.secretAllowed },
                set: { controller.setSecretAllowed($0) }
            ))
            Button("Reload page") { controller.reload() }

            Text("Log").font(.subheadline).foregroundStyle(.secondary)
            List(Array(controller.log.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            .listStyle(.plain)
        }
        .padding()
    }
}

#if os(macOS)
/// Shows the controller's web view in SwiftUI.
private struct WebView: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
/// Shows the controller's web view in SwiftUI.
private struct WebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
