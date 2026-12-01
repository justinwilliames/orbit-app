import SwiftUI
import WebKit

/// Explicit offline fixture, never a representation of an authenticated web page.
/// Native rendering keeps offscreen snapshots independent of WebKit helper services.
struct UISnapshotWebPlaceholder: View {
    let label: String
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(label).font(.title2).fixedSize(horizontal: false, vertical: true)
            Text("Offline fixture · web content not loaded").fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            RoundedRectangle(cornerRadius: 8).fill(DesignTokens.fill).frame(height: 24).frame(maxWidth: 360)
            RoundedRectangle(cornerRadius: 8).fill(DesignTokens.fill).frame(minHeight: 0, maxHeight: 180)
            RoundedRectangle(cornerRadius: 8).fill(DesignTokens.fill).frame(minHeight: 0, maxHeight: 64)
            Spacer(minLength: 0)
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DesignTokens.surfaceAlt)
            .accessibilityIdentifier("offline-web-fixture")
    }
}

@MainActor
enum UISnapshotWebPage {
    private final class NoNavigation: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(.cancel)
        }
    }
    private static let navigation = NoNavigation()
    /// Models retain their typed web identity, but the snapshot's representable mounts
    /// a disclosed native fixture. No local or remote navigation is attempted.
    static func make(label: String, inline: Bool = false) -> WKWebView {
        precondition(UISnapshotMode.enabled)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = PanelWebView(frame: .zero, configuration: config)
        view.identifier = NSUserInterfaceItemIdentifier(label)
        view.navigationDelegate = navigation
        return view
    }
    static func placeholder(for web: WKWebView) -> NSView {
        NSHostingView.frameSized(rootView: UISnapshotWebPlaceholder(label: web.identifier?.rawValue ?? "Web preview"))
    }
}
