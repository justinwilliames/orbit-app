import AppKit
import WebKit
import XCTest
@testable import Pulsar

/// The same local HTML and shipping JS run in an actual WebKit DOM. In-process WebView is
/// test-only: restricted runners cannot launch WKWebView's XPC content helper. Set
/// PULSAR_WEBKIT_TESTS=1 to exercise WKWebView itself with the identical tests/fixture.
@MainActor
final class MissionFixturePage {
    let view: NSView
    private let modern: WKWebView?
    private let legacy: WebKit.WebView?
    var frame: NSRect { view.frame }
    var isLoading: Bool { modern?.isLoading ?? legacy?.isLoading ?? false }
    var url: URL? { modern?.url ?? legacy?.mainFrameURL.flatMap(URL.init(string:)) }
    init(url: URL) throws {
        let frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        if ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" {
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            config.preferences.inactiveSchedulingPolicy = .none
            let web = WKWebView(frame: frame, configuration: config)
            modern = web; legacy = nil; view = web
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            let web = try XCTUnwrap(WebKit.WebView(frame: frame, frameName: nil, groupName: nil))
            let preferences = WebPreferences(identifier: UUID().uuidString)!
            preferences.autosaves = false; preferences.isJavaScriptEnabled = true
            web.preferences = preferences
            modern = nil; legacy = web; view = web
            web.mainFrame.load(URLRequest(url: url))
        }
    }
    func stopLoading() { modern?.stopLoading(); legacy?.stopLoading(nil); legacy?.close() }
    func evaluateJavaScript(_ script: String) async throws -> Any? {
        if let modern { return try await modern.evaluateJavaScript(script) }
        let encoded = OrchestratorComposer.encoded(script)
        let wrapper = "(() => { try { return JSON.stringify({value: (0,eval)(" + encoded + ") ?? null}); } catch(e) { return JSON.stringify({error: String(e)}); } })()"
        guard let raw = legacy?.stringByEvaluatingJavaScript(from: wrapper), let data = raw.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InboxOutbox.Failure("Local fixture JavaScript unavailable")
        }
        if let error = object["error"] as? String { throw InboxOutbox.Failure(error) }
        return object["value"]
    }
    func deliver(_ payload: String, url: URL, timeout: TimeInterval) async -> MissionRemoteResult {
        await MissionRemoteComposer.deliver(payload, url: url, timeout: timeout, loading: { self.isLoading }, evaluate: { try await self.evaluateJavaScript($0) })
    }
}
