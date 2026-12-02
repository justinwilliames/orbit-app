import AppKit
import SwiftUI
import WebKit

/// Validation is independent of WebKit and does not fetch a page.
enum ChatArtifactURL {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    static func identity(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "claude.ai",
              parts.user == nil, parts.password == nil, parts.port == nil,
              !parts.percentEncodedPath.contains("%") else { return nil }
        var path = parts.path
        if path.hasSuffix("/") { path.removeLast() }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        let id: String
        switch components.dropFirst().map(String.init) {
        case let values where values.count == 2 && ["artifact", "artifacts"].contains(values[0]): id = values[1]
        case let values where values.count == 3 && values[0] == "code" && values[1] == "artifact":
            guard UUID(uuidString: values[2]) != nil else { return nil }; id = values[2]
        case let values where values.count == 3 && values[0] == "public" && values[1] == "artifacts": id = values[2]
        default: return nil
        }
        guard !id.isEmpty, id.utf8.count <= 200,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return UUID(uuidString: id) == nil ? id : id.lowercased()
    }

    static func detect(_ text: String, requireTerminator: Bool = false) -> [URL] {
        guard text.localizedCaseInsensitiveContains("claude.ai") else { return [] }
        var seen = Set<String>()
        return (detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).compactMap {
            if requireTerminator && NSMaxRange($0.range) == (text as NSString).length { return nil }
            guard let url = $0.url, let id = identity(url), seen.insert(id).inserted else { return nil }
            return url
        }
    }

    /// Some Artifact results carry an identifier rather than a formatted link.
    static func resultURL(_ value: Any?, artifactTool: Bool) -> URL? {
        if let text = value as? String, let data = text.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) {
            return resultURL(json, artifactTool: artifactTool)
        }
        if let values = value as? [Any] { return values.compactMap { resultURL($0, artifactTool: artifactTool) }.first }
        guard let object = value as? [String: Any] else { return nil }
        if let id = object["artifact_id"] as? String ?? (artifactTool ? object["id"] as? String : nil) {
            let route = UUID(uuidString: id) == nil ? "artifact/" : "code/artifact/"
            if let url = URL(string: "https://claude.ai/" + route + id), identity(url) != nil { return url }
        }
        return object.keys.sorted().compactMap { resultURL(object[$0], artifactTool: artifactTool) }.first
    }

    /// Tool servers may return a dictionary, content blocks, or JSON inside a text block.
    static func result(_ value: Any?) -> (text: String, title: String?) {
        guard let value else { return ("", nil) }
        if let text = value as? String {
            if let data = text.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data), !(json is String) {
                let parsed = result(json); return (text + "\n" + parsed.text, parsed.title)
            }
            return (text, nil)
        }
        if let values = value as? [Any] {
            let parsed = values.map { result($0) }
            return (parsed.map(\.text).joined(separator: "\n"), parsed.compactMap(\.title).first)
        }
        if let object = value as? [String: Any] {
            let parsed = object.keys.sorted().map { result(object[$0]) }
            let title = (object["title"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : String($0.prefix(200)) }
            return (parsed.map(\.text).joined(separator: "\n"), title ?? parsed.compactMap(\.title).first)
        }
        return ("", nil)
    }
}

struct ChatOpenedLink: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    let title: String
}

/// One short-lived, non-interactive WebKit renderer across all visible cards.
/// The cards retain only images. Requests cancel when their lazy row disappears.
@MainActor
final class ChatArtifactPreviews: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = ChatArtifactPreviews()
    struct Preview { var image: NSImage?; var title: String? }
    @Published private(set) var previews: [URL: Preview] = [:]
    private var pending: [(URL, UUID)] = []
    private var listeners: [URL: Set<UUID>] = [:]
    private var active: URL?
    private var web: WKWebView?
    private var timeout: Task<Void, Never>?
    private var generation = UUID()
    private let makeWeb: () -> WKWebView
    private let load: (WKWebView, URL) -> Void
    private let permitsLoading: Bool
    var activeLoadCount: Int { active == nil ? 0 : 1 }

    init(permitsLoading: Bool = true, initialPreviews: [URL: Preview] = [:], makeWeb: (() -> WKWebView)? = nil, load: ((WKWebView, URL) -> Void)? = nil) {
        self.permitsLoading = permitsLoading
        self.previews = initialPreviews
        self.makeWeb = makeWeb ?? {
            if UISnapshotMode.enabled { return UISnapshotWebPage.make(label: "Artifact preview", inline: true) }
            let model = ChiefOfStaffWebModel.shared
            let config = ChatArtifactPane.configuration(store: model.store, pool: model.chatProcessPool)
            config.preferences.inactiveSchedulingPolicy = .none
            return WKWebView(frame: .zero, configuration: config)
        }
        self.load = load ?? { web, url in if !UISnapshotMode.enabled { web.load(URLRequest(url: url)) } }
    }

    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(forWebView webView: WKWebView) -> Data? { WebCryptoMasterKey.key() }
    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(forWebView webView: WKWebView, completionHandler: @escaping (Data?) -> Void) {
        completionHandler(WebCryptoMasterKey.key())
    }

    func request(_ url: URL, token: UUID) {
        guard permitsLoading, previews[url] == nil else { return }
        if UISnapshotMode.enabled {
            let image = ImageRenderer(content: UISnapshotWebPlaceholder(label: "Artifact preview").frame(width: 640, height: 360)).nsImage
            previews[url] = Preview(image: image, title: nil)
            return
        }
        listeners[url, default: []].insert(token)
        if active != url && !pending.contains(where: { $0.0 == url }) { pending.append((url, token)) }
        startNext()
    }
    func cancel(_ url: URL, token: UUID) {
        listeners[url]?.remove(token)
        guard listeners[url]?.isEmpty != false else { return }
        pending.removeAll { $0.0 == url }
        if active == url { finish(image: nil, title: nil, cache: false) }
    }
    private func startNext() {
        guard active == nil, !pending.isEmpty else { return }
        let url = pending.removeFirst().0
        active = url; generation = UUID()
        let view = makeWeb(); web = view
        view.frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        view.navigationDelegate = self; view.uiDelegate = self
        view.setAccessibilityElement(false)
        load(view, url)
        let token = generation
        timeout = Task { [weak self] in
            try? await SafeSleep.sleep(.seconds(12))
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.finish(image: nil, title: self.web?.title)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        let token = generation
        webView.takeSnapshot(with: nil) { [weak self, weak webView] image, _ in
            guard let self, self.generation == token, webView === self.web else { return }
            self.finish(image: image, title: webView?.title)
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { if webView === web { finish(image: nil, title: nil) } }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { if webView === web { finish(image: nil, title: nil) } }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "chat-artifact")
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        WebDownloads.shared.accept(download, panel: "chat-artifact")
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if WebDownloads.wantsDownload(action) { return decisionHandler(.download) }
        if UISnapshotMode.enabled {
            decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
        } else {
            decisionHandler(action.request.url.flatMap(ChatArtifactURL.identity) != nil ? .allow : .cancel)
        }
    }
    private func finish(image: NSImage?, title: String?, cache: Bool = true) {
        guard let url = active else { return }
        // Invalidate before stopping: cancellation callbacks belong to the old renderer.
        generation = UUID(); active = nil; timeout?.cancel(); timeout = nil
        web?.navigationDelegate = nil; web?.uiDelegate = nil; web?.stopLoading(); web = nil
        if cache {
            let pageTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            previews[url] = Preview(image: image, title: pageTitle?.isEmpty == false ? String(pageTitle!.prefix(200)) : nil)
            if previews.count > 32, let key = previews.keys.first(where: { $0 != url }) { previews.removeValue(forKey: key) }
        }
        listeners.removeValue(forKey: url)
        startNext()
    }
}

struct ChatArtifactCard: View {
    let entry: ChatEntry
    @ObservedObject var previews: ChatArtifactPreviews
    let open: () -> Void
    @State private var token = UUID()
    private var preview: ChatArtifactPreviews.Preview? { entry.url.flatMap { previews.previews[$0] } }
    private var title: String { entry.artifactTitleProvided || entry.text != "Artifact" ? entry.text : preview?.title ?? entry.text }
    var body: some View {
        EventButton(id: "ChatArtifact.open", surface: "chat", action: open) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(DesignTokens.fill)
                    if let image = preview?.image { Image(nsImage: image).resizable().scaledToFill() }
                    else { Image(systemName: "doc.richtext").font(.system(size: 28)).foregroundStyle(DesignTokens.textSecondary) }
                }.frame(width: 140, height: 84).clipped().allowsHitTesting(false)
                VStack(alignment: .leading, spacing: 6) {
                    Text(UserFacingText.line(title, fallback: "Preview")).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Label("Claude artifact", systemImage: "doc.richtext").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                    Text("Click to expand").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.left.and.arrow.down.right").foregroundStyle(DesignTokens.textSecondary)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesignTokens.border))
                .contentShape(Rectangle())
        }.buttonStyle(GhostButtonStyle())
        .accessibilityIdentifier("chat-artifact-card")
        .accessibilityLabel("Expand " + UserFacingText.line(title, fallback: "preview"))
        .onAppear { if let url = entry.url { previews.request(url, token: token) } }
        .onDisappear { if let url = entry.url { previews.cancel(url, token: token) } }
    }
}
