import AppKit
import Combine
import Network
import WebKit
import XCTest
@testable import Pulsar

/// Claude.ai shows as soon as its page commits, nothing stays over it, and web modules
/// get a Reload button in the module bar.
@MainActor
final class WebModuleLoadTests: XCTestCase {
    func testOverlayIsGoneOnceThePageShows() {
        XCTAssertEqual(WebModuleOverlay.state(contentShown: false, failed: false), .loading)
        XCTAssertEqual(WebModuleOverlay.state(contentShown: true, failed: false), .none,
                       "nothing may sit over the page once it has shown")
        XCTAssertEqual(WebModuleOverlay.state(contentShown: true, failed: true), .failed)
        XCTAssertEqual(WebModuleOverlay.state(contentShown: false, failed: true), .failed)
    }

    /// Justin, 8 Dec 2026: no loading state over claude.ai at all. The page loads in place.
    func testClaudeModuleHasNoLoadingOverlay() throws {
        XCTAssertEqual(WebModuleOverlay.claudeState(failed: false), .none)
        XCTAssertEqual(WebModuleOverlay.claudeState(failed: true), .failed, "only a failed load covers the page")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CommandCentre/ChiefOfStaffPanel.swift"), encoding: .utf8)
        for loader in ["ModuleLoadingGate", "ModuleLoader(", "SkeletonLayout", "ProgressView"] {
            XCTAssertFalse(source.contains(loader), "\(loader) in the Claude.ai module")
        }
    }

    /// A real web view on a page whose window load never ends (one image is held open):
    /// the module shows the page at commit instead of waiting for didFinish.
    func testClaudeModuleShowsAtCommitWithoutWaitingForWindowLoad() async throws {
        let server = try HeldImagePage()
        defer { server.stop() }
        let url = URL(string: "http://127.0.0.1:\(server.port)/code")!
        let model = ChiefOfStaffWebModel(voicePage: VoiceComposerPage(url: { nil }, isLoading: { false }, generation: { 0 },
                                                                      evaluate: { _ in nil }, focus: {}),
                                         sessionURL: url, coordinator: ComposerCoordinator(), store: .nonPersistent())
        let proxy = CommitForwardingProxy(model: model)
        let watch = model.$webView.sink { $0?.navigationDelegate = proxy }
        defer { watch.cancel() }

        model.retryLoad() // no web view yet: creates it and loads the session URL
        let deadline = Date().addingTimeInterval(15)
        while !model.contentShown, Date() < deadline { try await SafeSleep.sleep(.milliseconds(50)) }
        XCTAssertTrue(model.contentShown, "the page committed but the module still showed its loader")
        XCTAssertFalse(model.hasFinishedInitialLoad, "window load is still held open by the image")
        XCTAssertEqual(WebModuleOverlay.state(contentShown: model.contentShown, failed: model.needsReconnect), .none)
        model.webView?.stopLoading()
    }

    func testReloadButtonShowsForWebModulesOnly() {
        let name = "PulsarTests.webModuleReload." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        for id in ModuleID.allCases {
            let header = ModuleHeaderView(id: id, store: store)
            header.frame = CGRect(x: 0, y: 0, width: 400, height: 34)
            header.layoutSubtreeIfNeeded()
            let expected = WebModuleReload.isWebModule(id)
            XCTAssertEqual(!header.reloadButton.isHidden, expected, "\(id)")
            if expected {
                XCTAssertEqual(header.reloadButton.toolTip, "Reload")
                XCTAssertEqual(header.reloadButton.accessibilityLabel(), "Reload \(id.title)")
                XCTAssertTrue(header.reloadButton.frame.maxX <= header.bounds.width && header.reloadButton.frame.width > 0)
            }
        }
        XCTAssertTrue(WebModuleReload.isWebModule(.slack, nativeChat: true))
        XCTAssertTrue(WebModuleReload.isWebModule(.chat, nativeChat: false), "claude.ai is a web module")
        XCTAssertFalse(WebModuleReload.isWebModule(.chat, nativeChat: true), "the native chat is not")
        for id in [ModuleID.missions, .map, .cast, .systemHealth] {
            XCTAssertFalse(WebModuleReload.isWebModule(id, nativeChat: false), "\(id)")
        }
    }
}

/// Forwards commit and finish to the model; lets the loopback page past the claude.ai-only policy.
private final class CommitForwardingProxy: NSObject, WKNavigationDelegate {
    let model: ChiefOfStaffWebModel
    init(model: ChiefOfStaffWebModel) { self.model = model }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.host == "127.0.0.1" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        model.webView(webView, didStartProvisionalNavigation: navigation)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        model.webView(webView, didCommit: navigation)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        model.webView(webView, didFinish: navigation)
    }
}

/// Serves a page with one image whose response never completes, so window load never fires.
private final class HeldImagePage: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "web-module-load-tests")
    private final class Held: @unchecked Sendable { var connections: [NWConnection] = [] }
    private let held = Held()
    let port: UInt16

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [queue, held] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if request.hasPrefix("GET /held") {
                    // Headers promise a body that never arrives.
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 100000\r\n\r\n"
                    connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
                    held.connections.append(connection)
                    return
                }
                let body = "<html><body><p>Orchestrator</p><img src=\"/held.png\"></body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port!.rawValue
    }

    func stop() {
        queue.sync { held.connections.forEach { $0.cancel() }; held.connections.removeAll() }
        listener.cancel()
    }
}
