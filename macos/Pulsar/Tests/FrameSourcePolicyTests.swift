import XCTest
import WebKit
@testable import Pulsar

@MainActor
final class FrameSourcePolicyTests: XCTestCase {
    private let artifactPage = URL(string: "https://claude.ai/artifact/EXAMPLE")!

    func testArtifactPageAllowsOnlyTheFrameHostItNames() {
        var policy = FrameSourcePolicy()
        policy.add(cspHeader: "default-src 'self'; frame-src https://abc-123.frame.claudeusercontent.com; script-src 'self'",
                   documentURL: artifactPage)
        XCTAssertTrue(policy.allows(URL(string: "https://abc-123.frame.claudeusercontent.com/x")!))
        XCTAssertFalse(policy.allows(URL(string: "https://other.frame.claudeusercontent.com/")!))
        XCTAssertFalse(policy.allows(URL(string: "http://abc-123.frame.claudeusercontent.com/")!))
        // Without the page's own policy (the old fixed list), the artifact frame is refused.
        let frame = URL(string: "https://abc-123.frame.claudeusercontent.com/")!
        XCTAssertFalse(ChiefOfStaffWebModel.subframeAllowed(frame, pagePolicy: nil))
        XCTAssertTrue(ChiefOfStaffWebModel.subframeAllowed(frame, pagePolicy: policy))
    }

    func testWildcardsBareHostsSelfAndKeywords() {
        let sources = FrameSourcePolicy.sources(
            fromCSP: "frame-src 'self' a.example.com *.hcaptcha.com https://www.example.org:443/path 'none' 'nonce-x'",
            documentURL: artifactPage)
        XCTAssertEqual(sources, ["https://claude.ai", "a.example.com", "*.hcaptcha.com", "https://www.example.org:443/path"])
        var policy = FrameSourcePolicy(); policy.add(cspHeader: "frame-src " + sources.joined(separator: " "), documentURL: artifactPage)
        for ok in ["https://claude.ai/", "https://a.example.com/", "https://x.hcaptcha.com/", "https://www.example.org/"] {
            XCTAssertTrue(policy.allows(URL(string: ok)!), ok)
        }
        for no in ["https://hcaptcha.com.evil.test/", "https://b.example.com/", "https://evilclaude.ai/"] {
            XCTAssertFalse(policy.allows(URL(string: no)!), no)
        }
    }

    func testFallsBackToChildSrcThenDefaultSrcAndNeverToNothing() {
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "child-src c.test; default-src d.test", documentURL: artifactPage), ["c.test"])
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "default-src d.test", documentURL: artifactPage), ["d.test"])
        XCTAssertEqual(FrameSourcePolicy.sources(fromCSP: "script-src 'self'", documentURL: artifactPage), [])
        XCTAssertFalse(FrameSourcePolicy().allows(URL(string: "https://claude.ai/")!))
    }
}

/// Opt-in, live: loads real public artifact pages through the panel's subframe rule and
/// checks the artifact frame is allowed. Set PULSAR_LIVE_ARTIFACT_URLS to a space-separated list.
@MainActor
final class LiveArtifactFrameTests: XCTestCase, WKNavigationDelegate {
    private var policy = FrameSourcePolicy()
    private var allowedFrames: [String] = []
    private var cancelledFrames: [String] = []

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if action.targetFrame?.isMainFrame == false, url.scheme == "https" {
            let ok = ChiefOfStaffWebModel.subframeAllowed(url, pagePolicy: policy)
            (ok ? { self.allowedFrames.append(url.host ?? "") } : { self.cancelledFrames.append(url.host ?? "") })()
            return decisionHandler(ok ? .allow : .cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if let http = response.response as? HTTPURLResponse, let url = http.url,
           let csp = http.value(forHTTPHeaderField: "Content-Security-Policy") {
            policy.add(cspHeader: csp, documentURL: url)
        }
        decisionHandler(.allow)
    }

    func testRealArtifactFramesLoad() async throws {
        guard let list = ProcessInfo.processInfo.environment["PULSAR_LIVE_ARTIFACT_URLS"] else {
            throw XCTSkip("Set PULSAR_LIVE_ARTIFACT_URLS to run against live artifact pages.")
        }
        for raw in list.split(separator: " ") {
            policy = FrameSourcePolicy(); allowedFrames = []; cancelledFrames = []
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: config)
            web.navigationDelegate = self
            web.load(URLRequest(url: URL(string: String(raw))!))
            for _ in 0..<150 where !allowedFrames.contains(where: { $0.hasSuffix(".frame.claudeusercontent.com") }) {
                try await SafeSleep.sleep( .milliseconds(100))
            }
            print("ARTIFACT", raw.suffix(6), "allowed:", Set(allowedFrames.map { $0.split(separator: ".").dropFirst().joined(separator: ".") }).sorted(),
                  "cancelled:", Set(cancelledFrames).sorted())
            XCTAssertTrue(allowedFrames.contains { $0.hasSuffix(".frame.claudeusercontent.com") }, "artifact frame not allowed for \(raw)")
            XCTAssertFalse(cancelledFrames.contains { $0.hasSuffix(".frame.claudeusercontent.com") })
        }
    }
}
