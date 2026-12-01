import WebKit

/// Local HTML in an ephemeral store. CSP and the navigation delegate independently
/// forbid network requests; no persistent web store is opened in snapshot mode.
@MainActor
final class UISnapshotWebPage: NSObject, WKNavigationDelegate {
    private static let policy = UISnapshotWebPage()

    static func make(label: String, inline: Bool = false) -> WKWebView {
        precondition(UISnapshotMode.enabled)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.inactiveSchedulingPolicy = .none
        let view = PanelWebView(frame: .zero, configuration: config)
        view.navigationDelegate = policy
        let html = """
        <!doctype html><html><head><title>UI snapshot</title><meta name="color-scheme" content="light dark">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <style>
        :root { color-scheme: light dark; font: 16px -apple-system, sans-serif; }
        body { margin: 0; padding: 32px; background: #eeeeee; color: #555555; }
        h1 { font-size: 20px; font-weight: 500; margin: 0 0 32px; }
        .block { height: 64px; background: #d7d7d7; border-radius: 8px; margin: 20px 0; }
        .short { width: 62%; height: 24px; } .tall { height: 180px; }
        @media(prefers-color-scheme: dark) {
          body { background: #252525; color: #bbbbbb; } .block { background: #3b3b3b; }
        }
        </style></head><body><h1>\(label)</h1><div class="block short"></div>
        <div class="block tall"></div><div class="block"></div><div class="block short"></div>
        </body></html>
        """
        if inline {
            // An in-memory local document needs no file sandbox extension or network.
            view.loadHTMLString(html, baseURL: nil)
            return view
        }
        let page = UISnapshotMode.isolatedHome.appendingPathComponent(label == "Slack content" ? "slack.html" : "claude.html")
        do {
            try html.write(to: page, atomically: true, encoding: .utf8)
            view.loadFileURL(page, allowingReadAccessTo: UISnapshotMode.isolatedHome)
        } catch { preconditionFailure("Unable to write neutral local HTML: \(error)") }
        return view
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        let localFile = url?.isFileURL == true && url?.deletingLastPathComponent().resolvingSymlinksInPath() == UISnapshotMode.isolatedHome.resolvingSymlinksInPath()
        decisionHandler(localFile || url?.absoluteString == "about:blank" ? .allow : .cancel)
    }
}
