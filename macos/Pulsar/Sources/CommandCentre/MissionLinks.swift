import AppKit
import SwiftUI
import WebKit

/// Every click in Missions starts a message to the Orchestrator (Justin, 8 Dec 2026: "clicking anything
/// in missions should pre-populate in the orchestrator, not open browsers or external apps"). `ask` puts
/// a short prompt about the item in the Orchestrator's composer, link included, and never sends it.
/// `open` is the in-app browser for pages outside Missions (Support development). Slack links open in the
/// Slack pane, claude.ai links in a page signed in with the Orchestrator's account, the rest in the
/// in-app browser window. Nothing here hands a URL to the system: no default browser, no desktop app.
enum MissionLinks {
    /// The one prompt shape for a Missions item: "<title>: <detail>. <link>". The user finishes and sends it.
    static func prompt(title: String, detail: String? = nil, url: URL? = nil) -> String {
        func flat(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let name = flat(title).isEmpty ? "This work" : flat(title)
        var parts: [String] = []
        if let detail, !flat(detail).isEmpty {
            let line = flat(detail)
            parts.append(line.last.map { ".!?".contains($0) } == true ? line : line + ".")
        }
        if let url, destination(url) != nil { parts.append(url.absoluteString) }
        return parts.isEmpty ? name + ": " : name + ": " + parts.joined(separator: " ")
    }

    /// Replaced in tests. Live: opens the Orchestrator chat and stages the text in its composer.
    @MainActor static var drafter: @MainActor (String, String) -> Void = { SessionLink.draft($0, title: $1) }

    /// The single path for every click in Missions.
    @MainActor static func ask(title: String, detail: String? = nil, url: URL? = nil) {
        drafter(prompt(title: title, detail: detail, url: url), title)
    }
    enum Destination: Equatable {
        case slack(URL)
        case claude(URL)
        case browser(URL)
    }

    static let showSlack = Notification.Name("Pulsar.missions.showSlack")

    /// Web pages only. Files, app schemes (slack://, claude://, mailto:) and embedded sign-in are refused.
    static func destination(_ url: URL) -> Destination? {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        if scheme == "https", host == "slack.com" || host.hasSuffix(".slack.com") { return .slack(url) }
        if scheme == "https", host == "claude.ai" || host.hasSuffix(".claude.ai") { return .claude(url) }
        return .browser(url)
    }

    /// Replaced in tests so nothing is presented; it never reaches the system either way.
    @MainActor static var presenter: @MainActor (Destination, String) -> Void = { present($0, title: $1) }

    @MainActor static func open(_ url: URL, title: String = "Link") {
        guard let destination = destination(url) else { return }
        presenter(destination, title)
    }

    /// For SwiftUI `Link`s and Markdown links inside Missions views: the link goes to the Orchestrator.
    @MainActor static func urlAction(title: String = "Link") -> OpenURLAction {
        OpenURLAction { url in ask(title: title, url: url); return .handled }
    }

    @MainActor private static func present(_ destination: Destination, title: String) {
        switch destination {
        case .slack(let url):
            if !UISnapshotMode.enabled { AppDelegate.shared?.openCommandCentre() }
            SlackWebModel.shared.show(url)
            NotificationCenter.default.post(name: showSlack, object: nil)
        case .claude(let url):
            InAppBrowser.shared.open(url, title: title, profile: .claude)
        case .browser(let url):
            InAppBrowser.shared.open(url, title: title, profile: .web)
        }
    }
}

/// One reusable in-app browser window with back, forward, reload and close.
@MainActor
final class InAppBrowser: NSObject, ObservableObject {
    static let shared = InAppBrowser()

    enum Profile: Equatable {
        /// The Orchestrator's claude.ai sign-in, so artifacts and sessions open signed in.
        case claude
        /// A separate persistent store for GitHub, Notion, Braze and other sites.
        case web
    }

    enum Decision: Equatable { case allow, loadHere, cancel }

    private static let webStoreID = UUID(uuidString: "6B1F0A52-3C8E-4D7A-9E21-5F4B8C0D2A17")!

    @Published private(set) var title = ""
    @Published private(set) var host = ""
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var url: URL?
    private(set) var profile: Profile?
    private(set) var webView: WKWebView?
    private var window: NSWindow?
    private var observations: [NSKeyValueObservation] = []

    /// Pages stay in this window. Anything that is not a web page is dropped, never handed to the system.
    nonisolated static func decide(_ url: URL?, opensNewWindow: Bool) -> Decision {
        guard let scheme = url?.scheme?.lowercased(), ["https", "http", "about", "blob", "data"].contains(scheme) else { return .cancel }
        if opensNewWindow { return ["https", "http"].contains(scheme) ? .loadHere : .cancel }
        return .allow
    }

    func open(_ url: URL, title: String, profile: Profile) {
        if webView == nil || self.profile != profile { makeWebView(profile) }
        self.title = title
        self.url = url
        host = url.host ?? ""
        webView?.load(URLRequest(url: url))
        guard !UISnapshotMode.enabled else { return }
        showWindow()
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }
    func close() { window?.close() }

    private func makeWebView(_ profile: Profile) {
        tearDown()
        let config = WKWebViewConfiguration()
        switch profile {
        case .claude:
            let model = ChiefOfStaffWebModel.shared
            config.websiteDataStore = model.store
            config.processPool = model.chatProcessPool
        case .web:
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.webStoreID)
        }
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        observations = [
            view.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in if let title = view.title, !title.isEmpty { self?.title = title } }
            },
            view.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.url = view.url; self?.host = view.url?.host ?? "" }
            },
            view.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoBack = view.canGoBack }
            },
            view.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoForward = view.canGoForward }
            },
        ]
        webView = view
        self.profile = profile
        window?.contentView = NSHostingView(rootView: InAppBrowserView(browser: self))
    }

    private func tearDown() {
        observations = []
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
    }

    private func showWindow() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Orbit"
            window.setFrameAutosaveName("OrbitInAppBrowser")
            window.contentView = NSHostingView(rootView: InAppBrowserView(browser: self))
            if window.frame.origin == .zero { window.center() }
            self.window = window
        }
        // Only ever reached from a user's click on a Missions link.
        if let window { UserWindowPresentation.show(window) }
    }
}

extension InAppBrowser: WKNavigationDelegate, WKUIDelegate {
    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }
    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoMasterKey.key())
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
        decisionHandler(Self.decide(action.request.url, opensNewWindow: false) == .allow ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "browser")
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "browser")
    }

    /// target=_blank and window.open load in this same window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if Self.decide(action.request.url, opensNewWindow: true) == .loadHere { webView.load(action.request) }
        return nil
    }
}

struct InAppBrowserView: View {
    @ObservedObject var browser: InAppBrowser

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                EventButton(id: "InAppBrowser.back", surface: "browser") { browser.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canGoBack).help("Back").accessibilityLabel("Back")
                EventButton(id: "InAppBrowser.forward", surface: "browser") { browser.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!browser.canGoForward).help("Forward").accessibilityLabel("Forward")
                EventButton(id: "InAppBrowser.reload", surface: "browser") { browser.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload").accessibilityLabel("Reload")
                Text(browser.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Text(browser.host).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                EventButton(id: "InAppBrowser.close", surface: "browser", "Close") { browser.close() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            InAppBrowserPage(webView: browser.webView)
        }
        .background(DesignTokens.surface)
        .accessibilityIdentifier("in-app-browser")
    }
}

private struct InAppBrowserPage: NSViewRepresentable {
    let webView: WKWebView?
    func makeNSView(context: Context) -> NSView { container() }
    func updateNSView(_ view: NSView, context: Context) {
        guard let webView, webView.superview !== view else { return }
        view.subviews.forEach { $0.removeFromSuperview() }
        attach(webView, to: view)
    }
    private func container() -> NSView {
        let view = NSView()
        if let webView { attach(webView, to: view) }
        return view
    }
    private func attach(_ webView: WKWebView, to view: NSView) {
        webView.removeFromSuperview()
        webView.frame = view.bounds
        webView.autoresizingMask = [.width, .height]
        view.addSubview(webView)
    }
}
