import AppKit
import SwiftUI
import WebKit

/// The expanded page stays inside the module; its overlay never changes transcript geometry.
/// This also allows all test windows to remain OffscreenTestWindow instances.
struct ChatLinkSheet: View {
    let link: ChatOpenedLink
    var makeWebView: (() -> WKWebView)? = nil
    var didLoadTitle: (String?) -> Void = { _ in }
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.richtext")
                Text(link.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(link.url.host ?? "").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                EventButton(id: "NativeChatView.close", surface: "chat", "Close", action: close).keyboardShortcut(.cancelAction)
            }.padding(14)
            Divider()
            ChatArtifactPane(url: link.url, makeWebView: makeWebView, didLoadTitle: didLoadTitle)
        }
        .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
        .shadow(color: DesignTokens.shadow.opacity(0.33), radius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-artifact-sheet")
        .onExitCommand(perform: close)
    }
}

/// Expanded pages share the exact persistent data store and process pool with legacy chat.
struct ChatArtifactPane: NSViewRepresentable {
    var url: URL
    var makeWebView: (() -> WKWebView)? = nil
    var didLoadTitle: (String?) -> Void = { _ in }
    func makeNSView(context: Context) -> NSView {
        context.coordinator.didLoadTitle = didLoadTitle
        if let makeWebView {
            context.coordinator.requestedURL = url
            return makeWebView() // offline fixture owns its local loading policy
        }
        if UISnapshotMode.enabled {
            context.coordinator.requestedURL = url
            return NSHostingView.frameSized(rootView: UISnapshotWebPlaceholder(label: "Artifact preview"))
        }
        let model = ChiefOfStaffWebModel.shared
        let view = WKWebView(frame: .zero, configuration: Self.configuration(store: model.store, pool: model.chatProcessPool))
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        context.coordinator.requestedURL = url
        context.coordinator.watchTitle(view)
        view.load(URLRequest(url: url))
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard let view = view as? WKWebView else { return }
        context.coordinator.didLoadTitle = didLoadTitle
        if context.coordinator.requestedURL != url {
            context.coordinator.requestedURL = url
            if !UISnapshotMode.enabled && makeWebView == nil { view.load(URLRequest(url: url)) }
        }
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        guard let view = view as? WKWebView else { return }
        coordinator.titleObservation = nil
        view.stopLoading(); view.navigationDelegate = nil; view.uiDelegate = nil
    }
    static func configuration(store: WKWebsiteDataStore, pool: WKProcessPool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store; config.processPool = pool
        return config
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        @objc(_webCryptoMasterKeyForWebView:)
        func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }
        @objc(_webCryptoMasterKeyForWebView:completionHandler:)
        func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
            completionHandler(WebCryptoMasterKey.key())
        }
        var requestedURL: URL?
        var didLoadTitle: (String?) -> Void = { _ in }
        var titleObservation: NSKeyValueObservation?
        func watchTitle(_ view: WKWebView) {
            titleObservation = view.observe(\.title, options: [.new]) { [weak self] view, _ in self?.publishTitle(view) }
        }
        private func publishTitle(_ view: WKWebView) {
            guard let requestedURL, let identity = ChatArtifactURL.identity(requestedURL),
                  let currentURL = view.url, ChatArtifactURL.identity(currentURL) == identity else { return }
            didLoadTitle(view.title)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { publishTitle(webView) }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            WebDownloads.shared.accept(download, panel: "chat")
        }
        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            WebDownloads.shared.accept(download, panel: "chat")
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
            decisionHandler(["https", "http", "about"].contains(action.request.url?.scheme?.lowercased() ?? "") ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runOpenPanelWith: parameters, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runJavaScriptAlertPanelWithMessage: message, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
            ChiefOfStaffWebModel.shared.webView(webView, runJavaScriptConfirmPanelWithMessage: message, initiatedByFrame: frame, completionHandler: completionHandler)
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            // Keep target=_blank links within this same in-app page and cookie store.
            if let url = action.request.url, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                webView.load(action.request)
            }
            return nil
        }
    }
}
