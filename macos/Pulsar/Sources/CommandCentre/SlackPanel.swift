import AppKit
import SwiftUI
import WebKit

/// Slack, as a top-level web view of app.slack.com.
///
/// Slack sends `X-Frame-Options: SAMEORIGIN`, so it can't be framed inside a page,
/// but a WKWebView *is* the top-level browsing context, so it loads normally. The
/// user signs in to any workspace themselves; the session lives in WebKit's
/// default persistent store (this app's own container), so it is remembered
/// across launches. Pulsar never reads the cookies or the page.
@MainActor
final class SlackWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let home = URL(string: "https://app.slack.com/client")!
    private static let lastURLKey = "commandCentre.slackLastURL"
    /// Slack serves a "browser not supported" page to unknown user agents, so
    /// present as the Safari this WebKit already is.
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    @Published var canGoBack = false
    @Published var isLoading = false
    @Published var title = "Slack"

    lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = Self.userAgent
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        let start = UserDefaults.standard.string(forKey: Self.lastURLKey)
            .flatMap(URL.init(string:))
            .flatMap { Self.isSlack($0) ? $0 : nil } ?? Self.home
        wv.load(URLRequest(url: start))
        return wv
    }()

    func goHome() { webView.load(URLRequest(url: Self.home)) }
    func reload() { webView.reload() }

    static func isSlack(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "slack.com" || host.hasSuffix(".slack.com")
    }

    // Stay on Slack and its sign-in providers inside the panel; anything else
    // (a link someone posted) opens in the user's browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.allow) }
        let userClickedOut = action.navigationType == .linkActivated && action.targetFrame?.isMainFrame != false
            && url.scheme != "blob"
            && !Self.isSlack(url) && !Self.isSignInHost(url)
        if userClickedOut || (url.scheme != "https" && url.scheme != "about" && url.scheme != "blob") {
            NSWorkspace.shared.open(url)
            return decisionHandler(.cancel)
        }
        decisionHandler(action.shouldPerformDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attachment = disposition.split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment"
        decisionHandler(!navigationResponse.canShowMIMEType || attachment ? .download : .allow)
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

    /// SSO and "Sign in with Google/Apple" open popups; keep them in this view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url {
            if Self.isSlack(url) || Self.isSignInHost(url) || url.scheme == "blob" { webView.load(action.request) } else { NSWorkspace.shared.open(url) }
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { isLoading = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { isLoading = false }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { canGoBack = webView.canGoBack }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        title = webView.title?.isEmpty == false ? webView.title! : "Slack"
        if let url = webView.url, Self.isSlack(url), url.host?.lowercased() == "app.slack.com" {
            UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        }
    }

    private static func isSignInHost(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return ["accounts.google.com", "appleid.apple.com", "login.microsoftonline.com"].contains(h)
            || h.hasSuffix(".okta.com") || h.hasSuffix(".onelogin.com")
    }
}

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
                Image(systemName: "bubble.left.and.bubble.right").resizable().scaledToFit()
            }
        }
        .frame(width: size, height: size)
    }
}

struct SlackWebView: NSViewRepresentable {
    @ObservedObject var model: SlackWebModel
    func makeNSView(context: Context) -> WKWebView { model.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct SlackPanel: View {
    @ObservedObject var model: SlackWebModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SlackAppIcon(size: 14)
                Text(model.title).font(.callout.weight(.semibold)).lineLimit(1)
                if model.isLoading { ProgressView().controlSize(.small) }
                Spacer()
                Button { model.webView.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!model.canGoBack)
                    .help("Back")
                Button { model.goHome() } label: { Image(systemName: "house") }
                    .help("Slack home")
                Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Reload")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Divider()
            SlackWebView(model: model)
        }
    }
}
