import AppKit
import SwiftUI
import WebKit

/// Slack, as a top-level web view of app.slack.com.
///
/// Slack sends `X-Frame-Options: SAMEORIGIN`, so it can't be framed inside a page,
/// but a WKWebView *is* the top-level browsing context, so it loads normally. The
/// user signs in to any workspace themselves; the session lives in WebKit's
/// dedicated persistent store, so it is remembered across launches.
@MainActor
final class SlackWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKHTTPCookieStoreObserver {
    // WebKit's master-key hooks (both selector forms exist in current WebKit): answering
    // them keeps WebKit from reading or creating its keychain item. See WebCryptoMasterKey.
    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }

    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoMasterKey.key())
    }

    static let home = URL(string: "https://app.slack.com/client")!
    // The identifier keeps login stable across rebuilds and separate from future panels (claude.ai).
    private static let storeID = UUID(uuidString: "9C02598D-D743-48B3-ACB5-3CF4D20AE9B7")!
    private static let lastURLKey = "commandCentre.slackLastURL"
    /// Slack serves a "browser not supported" page to unknown user agents, so
    /// present as the Safari this WebKit already is.
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    static let shared = SlackWebModel()
    private var navigationReasons: [ObjectIdentifier: String] = [:]
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var signInSheets: [ObjectIdentifier: NSWindow] = [:]

    private var defaultsObservation: NSObjectProtocol?
    private weak var loadedWebView: WKWebView?
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    var store: WKWebsiteDataStore { webView.configuration.websiteDataStore }

    @Published var workspaceName: String?
    @Published var unread = 0
    @Published var hasUnread = false
    @Published var needsReconnect = false
    @Published var signedIn = false
    @Published var lastSuccessfulLoad: Date?
    @Published var offline = false
    @Published var signingOut = false
    @Published var hasFinishedInitialLoad = false
    @Published var loading = true
    @Published var showSignInHint = false

    override init() {
        super.init()
        if UISnapshotMode.enabled {
            hasFinishedInitialLoad = true
            loading = false
            return
        }
        defaultsObservation = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let webView = self?.loadedWebView, webView.pageZoom != Self.pageZoom else { return }
                webView.pageZoom = Self.pageZoom
            }
        }
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for (path, permissions) in [("WebKit/\(bundleID)", 0o700),
                                    ("HTTPStorages/\(bundleID)", 0o700),
                                    ("HTTPStorages/\(bundleID).binarycookies", 0o600)] {
            try? FileManager.default.setAttributes([.posixPermissions: permissions],
                                                  ofItemAtPath: library.appendingPathComponent(path).path)
        }
    }

    deinit {
        if let defaultsObservation { NotificationCenter.default.removeObserver(defaultsObservation) }
    }

    private static var pageZoom: Double {
        let zoom = (UserDefaults.standard.object(forKey: "commandCentre.slackZoom") as? NSNumber)?.doubleValue ?? 0.85
        return min(1, max(0.7, zoom))
    }

    private var started = false

    func preload() {
        guard !UISnapshotMode.enabled else { _ = webView; return }
        guard !started else { return }
        // The lazy constructor starts enabled panes; enabling later starts the same instance.
        let view = webView
        guard !started else { return }
        started = true
        view.load(URLRequest(url: startURL))
    }

    private var startURL: URL {
        UserDefaults.standard.string(forKey: Self.lastURLKey)
            .flatMap(URL.init(string:)).flatMap { Self.isSlack($0) ? $0 : nil } ?? Self.home
    }

    lazy var webView: WKWebView = {
        if UISnapshotMode.enabled {
            return UISnapshotWebPage.make(label: "Slack content")
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: SlackWebModel.storeID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Public macOS 14 API: keep hidden, window-attached panes running.
        config.preferences.inactiveSchedulingPolicy = .none
        // Inherit the app's appearance; Slack controls its own theme.
        let wv = PanelWebView(frame: .zero, configuration: config)
        wv.customUserAgent = Self.userAgent
        wv.pageZoom = Self.pageZoom
        loadedWebView = wv
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        config.websiteDataStore.httpCookieStore.add(self)
        titleObservation = wv.observe(\.title, options: [.new]) { [weak self] webView, _ in
            Task { @MainActor [weak self] in self?.updateTitle(webView) }
        }
        urlObservation = wv.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.showSignInHint = self.webView.url.map(Self.isSignInPage) ?? false
            }
        }
        if !started && (UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true) {
            started = true
            wv.load(URLRequest(url: startURL))
        }
        return wv
    }()

    func goHome() {
        started = true
        webView.load(URLRequest(url: Self.home))
    }

    func refreshSignIn() async {
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        guard !self.signingOut else { return }
        self.signedIn = cookies.contains {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return $0.name == "d" && (domain == "slack.com" || domain.hasSuffix(".slack.com"))
        }
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { Task { await refreshSignIn() } }

    func signOut() {
        signingOut = true
        webView.stopLoading()
        for sheet in Array(signInSheets.values) { sheet.sheetParent?.endSheet(sheet) }
        signInSheets.removeAll()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            self.signedIn = false
            self.workspaceName = nil
            self.unread = 0
            self.hasUnread = false
            self.signingOut = false
            self.goHome()
        }
    }

    private func updateTitle(_ webView: WKWebView) {
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        unread = 0
        hasUnread = false
        workspaceName = nil
        guard let url = webView.url, Self.isSlack(url), !Self.isSignInPage(url) else { return }
        guard !title.lowercased().hasPrefix("sign in"), !title.lowercased().hasPrefix("log in") else { return }
        var name = title
        if let prefix = title.range(of: #"^(\(\d+\)|\d+\s*·)\s*"#, options: .regularExpression) {
            unread = Int(title[prefix].filter(\.isNumber)) ?? 0
            name = String(title[prefix.upperBound...])
        } else if title.hasPrefix("*") {
            hasUnread = true
            name = String(title.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let parts = name.replacingOccurrences(of: " | ", with: " - ").components(separatedBy: " - ")
        if parts.count >= 2, parts.last == "Slack" {
            let workspace = parts[parts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
            if !workspace.isEmpty { workspaceName = workspace }
        }
    }

    static func isSlack(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "slack.com" || host.hasSuffix(".slack.com")
    }

    private static var loggedRefusedSchemes = Set<String>()

    /// mailto: and tel: leave the pane only on a user click; every other non-web scheme is
    /// dropped. The first refusal of each scheme is logged (scheme only, never the URL).
    private static func openExternalIfClicked(_ url: URL, clicked: Bool) {
        let scheme = url.scheme?.lowercased() ?? "none"
        if clicked, scheme == "mailto" || scheme == "tel" {
            NSWorkspace.shared.open(url)
            return
        }
        if loggedRefusedSchemes.insert(scheme).inserted {
            NSLog("[Pulsar] Slack panel refused a %@ link (%@)", scheme, clicked ? "clicked" : "not clicked")
        }
    }

    // Keep unrelated pages in the default browser until Pulsar's Browser feature exists.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == true {
            navigationReasons[ObjectIdentifier(webView)] = String(describing: action.navigationType)
        }
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        guard ["https", "about", "blob"].contains(url.scheme ?? "") else {
            // Message links must never launch arbitrary apps (including slack:// and claude://).
            Self.openExternalIfClicked(url, clicked: action.navigationType == .linkActivated)
            return decisionHandler(.cancel)
        }
        let signInRedirect = action.navigationType != .linkActivated
            && webView.url.map { (Self.isSlack($0) && Self.isSignInPage($0)) || Self.isSignInHost($0) } == true
        if action.targetFrame?.isMainFrame != false && url.scheme == "https"
            && !Self.isSlack(url) && !Self.isSignInHost(url) && !signInRedirect {
            logSignInDecision(webView, url, action, "external")
            NSWorkspace.shared.open(url)
            return decisionHandler(.cancel)
        }
        if action.targetFrame?.isMainFrame != false { logSignInDecision(webView, url, action, "allow") }
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        logSignInHop(webView, navigationResponse)
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attachment = disposition.split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment"
        decisionHandler(!navigationResponse.canShowMIMEType || attachment ? .download : .allow)
    }

    /// Sign-in diagnostics for main-frame decisions off app.slack.com: allow, or external (handed
    /// to the default browser, which drops a POST body). Host, two path segments, method and
    /// navigation type only.
    private func logSignInDecision(_ webView: WKWebView, _ url: URL, _ action: WKNavigationAction, _ decision: String) {
        guard let host = url.host?.lowercased(), host != "app.slack.com" else { return }
        let path = "/" + url.pathComponents.dropFirst().prefix(2).joined(separator: "/")
        NSLog("[Pulsar] Slack sign-in nav (%@) %@ %@ %@%@ type %d", webView === self.webView ? "panel" : "popup",
              decision, action.request.httpMethod ?? "GET", host, path, action.navigationType.rawValue)
    }

    /// Sign-in diagnostics: one unified-log line per main-frame response during sign-in
    /// (anything off app.slack.com, or any error). Host and the first two path segments only:
    /// never query strings, fragments or tokens.
    private func logSignInHop(_ webView: WKWebView, _ response: WKNavigationResponse) {
        guard response.isForMainFrame, let http = response.response as? HTTPURLResponse,
              let url = http.url, let host = url.host?.lowercased() else { return }
        guard host != "app.slack.com" || http.statusCode >= 400 else { return }
        let path = "/" + url.pathComponents.dropFirst().prefix(2).joined(separator: "/")
        let frame = webView === self.webView ? "panel" : "popup"
        NSLog("[Pulsar] Slack sign-in hop (%@) %d %@%@", frame, http.statusCode, host, path)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { completionHandler(nil); return }
        let filename = (suggestedFilename as NSString).lastPathComponent
        let original = folder.appendingPathComponent(filename.isEmpty ? "Download" : filename)
        var destination = original
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) || downloadDestinations.values.contains(destination) {
            let ext = original.pathExtension
            let stem = original.deletingPathExtension().lastPathComponent
            destination = folder.appendingPathComponent("\(stem) (\(suffix))" + (ext.isEmpty ? "" : ".\(ext)"))
            suffix += 1
        }
        downloadDestinations[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window = webView.window {
            panel.beginSheetModal(for: window) { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    private func present(_ alert: NSAlert, for webView: WKWebView,
                         completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: completionHandler)
        } else {
            completionHandler(alert.runModal())
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        present(alert, for: webView) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        present(alert, for: webView) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        present(alert, for: webView) { completionHandler($0 == .alertFirstButtonReturn ? input.stringValue : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        decisionHandler(origin.protocol == "https" && (host == "slack.com" || host.hasSuffix(".slack.com")) ? .prompt : .deny)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = action.request.url else { return nil }
        guard ["https", "about", "blob"].contains(url.scheme ?? "") else {
            Self.openExternalIfClicked(url, clicked: action.navigationType == .linkActivated)
            return nil
        }
        // OAuth popups usually open as about:blank and set their location afterwards. Loading
        // that into the main view (as this used to) orphaned the popup and broke SSO sign-in,
        // so they get a real child view like any other sign-in popup.
        let blankPopup = url.scheme == "about" || url.scheme == "blob"
        guard blankPopup || Self.isSlack(url) || Self.isSignInHost(url) else {
            NSWorkspace.shared.open(url)
            return nil
        }
        guard let parent = webView.window else { return nil }
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.customUserAgent = Self.userAgent
        child.navigationDelegate = self
        child.uiDelegate = self
        child.allowsBackForwardNavigationGestures = false
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 640),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: WebSignInSheet(webView: child, close: { [weak self, weak child] in
            if let child { self?.webViewDidClose(child) }
        }))
        signInSheets[ObjectIdentifier(child)] = sheet
        parent.beginSheet(sheet) { [weak self, weak child] _ in
            sheet.orderOut(nil)
            if let child { self?.signInSheets.removeValue(forKey: ObjectIdentifier(child)) }
        }
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let sheet = signInSheets.removeValue(forKey: ObjectIdentifier(webView)) else { return }
        webView.stopLoading()
        sheet.sheetParent?.endSheet(sheet)
    }

    private(set) var navigationStartCount = 0

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard (webView as? PanelWebView)?.memoryPressureBlank != true else { return }
        navigationStartCount += 1
        NSLog("[Pulsar] Slack navigation %@", navigationReasons.removeValue(forKey: ObjectIdentifier(webView)) ?? "request")
        guard webView === self.webView else { return }
        loading = true
        needsReconnect = false
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut].contains((error as NSError).code)
        if webView === self.webView { loading = false; needsReconnect = true; PulsarPerformance.preloadFinished("Slack") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let failed = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL
        NSLog("[Pulsar] Slack sign-in load failed (%@) %@ code %d", webView === self.webView ? "panel" : "popup",
              failed.map { ($0.host ?? "?") + "/" + $0.pathComponents.dropFirst().prefix(2).joined(separator: "/") } ?? "?",
              (error as NSError).code)
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        offline = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorTimedOut].contains((error as NSError).code)
        if webView === self.webView { loading = false; needsReconnect = true; PulsarPerformance.preloadFinished("Slack") }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { loading = false; needsReconnect = true; PulsarPerformance.preloadFinished("Slack") }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard (webView as? PanelWebView)?.memoryPressureBlank != true else { return }
        guard webView === self.webView else { return }
        needsReconnect = false
        loading = false
        updateTitle(webView)
        Task { await refreshSignIn() }
        hasFinishedInitialLoad = true
        lastSuccessfulLoad = Date(); offline = false
        PulsarPerformance.preloadFinished("Slack")
        // Remember the client, and also a workspace's own sign-in page (e.g. an Enterprise
        // Grid org's), so a relaunch mid-sign-in starts on the right route instead of
        // Slack's generic "find your team". Never a page with a query string (flow tokens).
        if let url = webView.url, Self.isSlack(url),
           url.host?.lowercased() == "app.slack.com"
            || (Self.isSignInPage(url) && url.query == nil && !Self.isSignInHost(url)
                && url.host?.lowercased() != "slack.com") {
            UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        }
    }

    private static func isSignInPage(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return isSignInHost(url) || path.contains("/sign_in") || path.contains("/signin") || path.contains("workspace-signin") || path.contains("/sso")
    }

    private static func isSignInHost(_ url: URL) -> Bool {
        guard url.scheme == "https", let h = url.host?.lowercased() else { return false }
        return ["accounts.google.com", "appleid.apple.com", "login.microsoftonline.com",
                "sso.jumpcloud.com", "login.live.com"].contains(h)
            || h.hasSuffix(".okta.com") || h.hasSuffix(".onelogin.com")
            || h.hasSuffix(".jumpcloud.com") || h.hasSuffix(".auth0.com") || h.hasSuffix(".duosecurity.com")
            // Cloudflare Access fronts some orgs' SAML (e.g. in front of JumpCloud). Without it,
            // a click on its IdP chooser left the panel and the browser lost the POST (Google 400).
            || h.hasSuffix(".cloudflareaccess.com")
    }
}

final class PanelWebView: WKWebView {
    private(set) var pressureSavedURL: URL?
    var memoryPressureBlank: Bool { pressureSavedURL != nil }
    override func load(_ request: URLRequest) -> WKNavigation? {
        // Explicit navigation (including disconnect/reconnect) supersedes a saved
        // pressure URL. Showing a pane must never undo a newer user action.
        if request.url?.absoluteString != "about:blank" { pressureSavedURL = nil }
        return super.load(request)
    }
    private var visibilityObserver: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MemoryPressureController.shared.register(self)
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        visibilityObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restorePressureContentIfVisible() }
        }
        restorePressureContentIfVisible()
    }
    private var windowShown: Bool {
        window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && !NSApp.isHidden } ?? false
    }
    @discardableResult func releaseHiddenContent() -> Bool {
        guard !panelVisible || !windowShown, pressureSavedURL == nil,
              let current = url, current.scheme == "https" || current.isFileURL else { return false }
        pressureSavedURL = current
        stopLoading()
        load(URLRequest(url: URL(string: "about:blank")!))
        return true
    }
    func restorePressureContentIfVisible() {
        guard panelVisible, windowShown, let saved = pressureSavedURL else { return }
        pressureSavedURL = nil
        load(URLRequest(url: saved))
    }
    deinit { if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) } }

    var onReload: (() -> Void)?
    private(set) var panelVisible = true
    private weak var lastPanelResponder: NSView?
    func setPanelVisible(_ visible: Bool) {
        defer { restorePressureContentIfVisible() }
        guard panelVisible != visible else { return }
        if !visible, let responder = window?.firstResponder as? NSView,
           responder === self || responder.isDescendant(of: self) {
            lastPanelResponder = responder
            window?.makeFirstResponder(nil)
        }
        panelVisible = visible
        if visible {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panelVisible, let window = self.window, window.isKeyWindow else { return }
                window.makeFirstResponder(self.lastPanelResponder ?? self)
            }
        }
    }
    override var acceptsFirstResponder: Bool { panelVisible && super.acceptsFirstResponder }
    override func keyDown(with event: NSEvent) {
        guard panelVisible else { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard panelVisible else { return false }
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "r",
           let responder = window?.firstResponder as? NSView,
           responder === self || responder.isDescendant(of: self) {
            if let onReload { onReload() } else { reload() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct SlackWebView: NSViewRepresentable {
    let webView: WKWebView
    @Environment(\.webPanelVisible) private var visible
    func makeNSView(context: Context) -> NSView { UISnapshotMode.enabled ? UISnapshotWebPage.placeholder(for: webView) : webView }
    func updateNSView(_ nsView: NSView, context: Context) {
        if let panel = nsView as? PanelWebView { panel.setPanelVisible(visible) }
        else if !visible, let responder = nsView.window?.firstResponder as? NSView,
                responder === nsView || responder.isDescendant(of: nsView) { nsView.window?.makeFirstResponder(nil) }
        nsView.isHidden = !visible
    }
}

struct SlackPanel: View {
    @ObservedObject var model: SlackWebModel
    @Environment(\.webPanelVisible) private var visible

    var body: some View {
        VStack(spacing: 0) {
            PaneHealthBanner(pane: "Slack", signedIn: model.signedIn, failed: model.needsReconnect,
                offline: model.offline, updatedAt: model.lastSuccessfulLoad) { model.goHome() }
            if model.showSignInHint {
                Text("Use email sign-in here — Google and Apple buttons may not work inside apps.")
                    .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5).padding(.horizontal, DesignTokens.Space.xs)
                    .background(DesignTokens.surfaceAlt)
            }
            SlackWebView(webView: model.webView)
                .overlay {
                    if model.needsReconnect {
                        ErrorState(text: "Slack couldn’t load. Check your connection and try again.") { model.goHome() }
                    } else if !model.hasFinishedInitialLoad { SkeletonLayout(text: "Loading Slack…") }
                }
        }
        .background(DesignTokens.surface)
        .onChange(of: visible, initial: true) { _, visible in
            if visible { model.preload() }
        }
    }
}

// Slack's own app icon from the installed Slack app (the user asked for the real icon, not a glyph).
struct SlackAppIcon: View {
    let size: CGFloat
    private static let icon: NSImage? = NSWorkspace.shared
        .urlForApplication(withBundleIdentifier: "com.tinyspeck.slackmacgap")
        .map { NSWorkspace.shared.icon(forFile: $0.path) }

    var body: some View {
        Group {
            if let icon = Self.icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                Icon(.messagesSquare, size: .medium)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct WebPanelVisibleKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var webPanelVisible: Bool {
        get { self[WebPanelVisibleKey.self] }
        set { self[WebPanelVisibleKey.self] = newValue }
    }
}

/// Native popup chrome shared by both web panels. Page content belongs to the provider.
struct WebSignInSheet: View {
    let webView: WKWebView
    let close: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Close", action: close)
            }.padding(DesignTokens.Space.sm)
            SlackWebView(webView: webView)
        }
    }
}
