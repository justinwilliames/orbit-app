import AppKit
import SwiftUI
import WebKit

/// The Chief of Staff chat: claude.ai/code as a top-level web view, so the user can
/// type to their Chief of Staff session (Remote Control on) and watch replies stream.
///
/// It has its own persistent WebKit store, separate from Slack's, so the claude.ai
/// sign-in is remembered across launches and signing out clears only this panel.
/// Pop-up and sign-in handling follow SlackWebModel.
@MainActor
final class ChiefOfStaffWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    /// One model for the window's lifetime, so switching tabs keeps the chat loaded.
    static let shared = ChiefOfStaffWebModel()
    static let home = URL(string: "https://claude.ai/code")!
    // Fixed so the login survives rebuilds; distinct from Slack's store identifier.
    private static let storeID = UUID(uuidString: "4E7A2C1B-93D5-4F60-8B2E-7C1D5A9F3E84")!
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private var signInSheets: [ObjectIdentifier: NSWindow] = [:]
    var store: WKWebsiteDataStore { webView.configuration.websiteDataStore }

    /// The Chief of Staff session, if ~/.claude/command-centre.json names one.
    let chiefOfStaffSessionId: String?
    /// claude.ai/code address of that session's Remote Control link, when the desktop
    /// app's session record has one; otherwise the claude.ai/code session list.
    let sessionURL: URL

    @Published var signedIn = false
    @Published var signingOut = false
    @Published var needsReconnect = false
    @Published var hasFinishedInitialLoad = false

    override init() {
        let id = Self.readChiefOfStaffSessionId()
        chiefOfStaffSessionId = id
        sessionURL = id.flatMap(Self.remoteSessionURL(forLocalId:)) ?? Self.home
        super.init()
    }

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: ChiefOfStaffWebModel.storeID)
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = Self.userAgent
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        config.websiteDataStore.httpCookieStore.add(self)
        wv.load(URLRequest(url: sessionURL))
        return wv
    }()

    func goHome() { webView.load(URLRequest(url: sessionURL)) }

    // MARK: Session lookup (read-only)

    private static func readChiefOfStaffSessionId() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/command-centre.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["chiefOfStaffSessionId"] as? String,
              id.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    /// The desktop app records a Remote Control session's claude.ai id under
    /// `bridgeSessionIds` in its per-session file. Use the newest one, if any.
    private static func remoteSessionURL(forLocalId id: String) -> URL? {
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        guard let accounts = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        var best: (date: Date, bridge: String)?
        for account in accounts {
            guard let orgs = try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil) else { continue }
            for org in orgs {
                let file = org.appendingPathComponent("\(id).json")
                guard let data = try? Data(contentsOf: file),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let bridge = (json["bridgeSessionIds"] as? [String])?.last,
                      bridge.range(of: #"^session_[A-Za-z0-9]{1,128}$"#, options: .regularExpression) != nil
                else { continue }
                let modified = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
                if best == nil || modified > best!.date { best = (modified, bridge) }
            }
        }
        return best.flatMap { URL(string: "https://claude.ai/code/\($0.bridge)") }
    }

    // MARK: Sign-in state

    func refreshSignIn() {
        store.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self, !self.signingOut else { return }
            self.signedIn = cookies.contains {
                let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return $0.name == "sessionKey" && (domain == "claude.ai" || domain.hasSuffix(".claude.ai"))
            }
        }
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { refreshSignIn() }

    /// Clears only this panel's store; Slack's sign-in is untouched.
    func signOut() {
        signingOut = true
        webView.stopLoading()
        for sheet in Array(signInSheets.values) { sheet.sheetParent?.endSheet(sheet) }
        signInSheets.removeAll()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            self.signedIn = false
            self.signingOut = false
            self.goHome()
        }
    }

    // MARK: Navigation policy

    static func isClaude(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["claude.ai", "claude.com", "anthropic.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    private static func isSignInHost(_ url: URL) -> Bool {
        guard url.scheme == "https", let h = url.host?.lowercased() else { return false }
        return ["accounts.google.com", "appleid.apple.com", "login.microsoftonline.com",
                "sso.jumpcloud.com", "login.live.com"].contains(h)
            || h.hasSuffix(".okta.com") || h.hasSuffix(".onelogin.com")
            || h.hasSuffix(".jumpcloud.com") || h.hasSuffix(".auth0.com") || h.hasSuffix(".duosecurity.com")
    }

    private static func isSignInPage(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return isSignInHost(url) || path.hasPrefix("/login") || path.contains("/magic-link") || path.contains("/sso")
    }

    /// Non-web links leave the panel only on a user click (mailto/tel); everything else is dropped.
    private static func openExternalIfClicked(_ url: URL, clicked: Bool) {
        let scheme = url.scheme?.lowercased() ?? "none"
        if clicked, scheme == "mailto" || scheme == "tel" { NSWorkspace.shared.open(url) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        guard ["https", "about", "blob"].contains(url.scheme ?? "") else {
            // Never launch arbitrary apps (claude://, slack:// and the like).
            Self.openExternalIfClicked(url, clicked: action.navigationType == .linkActivated)
            return decisionHandler(.cancel)
        }
        let clicked = action.navigationType == .linkActivated
        let signInRedirect = !clicked
            && webView.url.map { (Self.isClaude($0) && Self.isSignInPage($0)) || Self.isSignInHost($0) } == true
        if action.targetFrame?.isMainFrame != false && url.scheme == "https"
            && !Self.isClaude(url) && !Self.isSignInHost(url) && !signInRedirect {
            // Other sites open in the default browser, and only when the user clicked.
            if clicked { NSWorkspace.shared.open(url) }
            return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        decisionHandler(origin.protocol == "https" && (host == "claude.ai" || host.hasSuffix(".claude.ai")) ? .prompt : .deny)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        if let window = webView.window {
            panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        if let window = webView.window { alert.beginSheetModal(for: window) { _ in completionHandler() } }
        else { alert.runModal(); completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        if let window = webView.window {
            alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
        } else {
            completionHandler(alert.runModal() == .alertFirstButtonReturn)
        }
    }

    /// Sign-in pop-ups (often about:blank first, location set afterwards) get a child
    /// view in a sheet, exactly as the Slack panel does.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = action.request.url else { return nil }
        guard ["https", "about", "blob"].contains(url.scheme ?? "") else {
            Self.openExternalIfClicked(url, clicked: action.navigationType == .linkActivated)
            return nil
        }
        let blankPopup = url.scheme == "about" || url.scheme == "blob"
        guard blankPopup || Self.isClaude(url) || Self.isSignInHost(url) else {
            if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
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
        sheet.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Close") { [weak self, weak child] in
                    if let child { self?.webViewDidClose(child) }
                }
            }.padding(8)
            SlackWebView(webView: child)
        })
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

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView { needsReconnect = true }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView { needsReconnect = true }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { needsReconnect = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        needsReconnect = false
        hasFinishedInitialLoad = true
        refreshSignIn()
    }
}

struct ChiefOfStaffPanel: View {
    @ObservedObject var model: ChiefOfStaffWebModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.badge.checkmark").font(.system(size: 12))
                Text(model.chiefOfStaffSessionId != nil ? "Chief of Staff" : "Claude")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
                if model.needsReconnect {
                    Button("Reconnect") { model.goHome() }
                        .font(.system(size: 11)).buttonStyle(.borderless)
                }
                if model.chiefOfStaffSessionId != nil {
                    Button("Open session") { model.goHome() }
                        .font(.system(size: 11)).buttonStyle(.borderless)
                        .help("Reload the Chief of Staff session.")
                }
                if model.signedIn {
                    Button("Sign out of Claude") { model.signOut() }
                        .font(.system(size: 11)).buttonStyle(.borderless)
                        .disabled(model.signingOut)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            Divider()
            if !model.signedIn {
                Text("Sign in to Claude")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(.regularMaterial)
            }
            SlackWebView(webView: model.webView)
                .overlay {
                    if !model.hasFinishedInitialLoad && !model.needsReconnect { ProgressView().controlSize(.small) }
                }
        }
    }
}
