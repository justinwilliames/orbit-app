import XCTest
import Network
import WebKit
import Combine
@testable import Pulsar

/// Retry on the Orchestrator pane after a failed load.
@MainActor
final class OrchestratorRetryTests: XCTestCase {
    @MainActor private final class FakeScheduler {
        var pending: [(delay: TimeInterval, work: @MainActor () -> Void)] = []
        func schedule(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) { pending.append((delay, work)) }
        func fireAll() { let jobs = pending; pending.removeAll(); jobs.forEach { $0.work() } }
    }

    func testManualRetryAfterFailureLoadsAgainAndSuccessClearsFailure() {
        let scheduler = FakeScheduler()
        var loads: [OrchestratorLoadRecovery.Trigger] = []
        let recovery = OrchestratorLoadRecovery(schedule: scheduler.schedule) { loads.append($0) }

        recovery.didFail()
        XCTAssertTrue(recovery.failed)
        recovery.retry()
        XCTAssertEqual(loads, [.manual], "Retry must attempt a new load")

        recovery.didSucceed()
        XCTAssertFalse(recovery.failed, "A successful load clears the failure")
        scheduler.fireAll()
        XCTAssertEqual(loads, [.manual], "No automatic attempt after success")
    }

    func testAutomaticRetryBacksOffAndManualRetrySupersedesPendingAttempt() {
        let scheduler = FakeScheduler()
        var loads: [OrchestratorLoadRecovery.Trigger] = []
        let recovery = OrchestratorLoadRecovery(schedule: scheduler.schedule) { loads.append($0) }

        var delays: [TimeInterval] = []
        for _ in 0..<7 {
            recovery.didFail()
            delays.append(scheduler.pending.last!.delay)
            scheduler.fireAll()
        }
        XCTAssertEqual(delays, [2, 5, 10, 30, 60, 60, 60])
        XCTAssertEqual(loads, Array(repeating: .automatic, count: 7))

        loads.removeAll()
        recovery.didFail()
        recovery.retry()
        scheduler.fireAll()
        XCTAssertEqual(loads, [.manual], "The pending automatic attempt is dropped once Retry is pressed")

        recovery.didSucceed()
        recovery.didFail()
        XCTAssertEqual(scheduler.pending.last?.delay, 2, "Backoff resets after a success")
    }

    func testNetworkReturnRetriesOnlyAfterFailure() {
        var loads: [OrchestratorLoadRecovery.Trigger] = []
        let recovery = OrchestratorLoadRecovery(schedule: { _, _ in }) { loads.append($0) }
        recovery.networkBecameAvailable()
        XCTAssertEqual(loads, [])
        recovery.didFail()
        recovery.networkBecameAvailable()
        XCTAssertEqual(loads, [.networkReturned])
    }

    /// End to end with a real web view: the first load fails (nothing listening), Retry
    /// loads again, the server is now up, and the failure state clears.
    func testRetryButtonPathRecoversRealWebViewAfterFailedFirstLoad() async throws {
        let server = try LocalPage()
        let url = URL(string: "http://127.0.0.1:\(server.port)/code")!
        let model = ChiefOfStaffWebModel(voicePage: NoVoicePage(), sessionURL: url,
                                         coordinator: ComposerCoordinator(), store: .nonPersistent())

        // The pane only navigates to claude.ai. Every other delegate call reaches the model
        // unchanged; only the origin check lets this loopback page through.
        let proxy = LoopbackPolicyProxy(model: model)
        let watch = model.$webView.sink { $0?.navigationDelegate = proxy }
        defer { watch.cancel() }

        model.retryLoad() // no web view yet: creates it and loads the session URL
        try await waitUntil { model.needsReconnect }
        XCTAssertNil(model.webView?.url, "A failed first load leaves no URL: the old draft check refused here")
        XCTAssertEqual(model.recoveryLoadCount, 1)

        try server.start()
        model.retryLoad()
        try await waitUntil { model.hasFinishedInitialLoad }
        XCTAssertEqual(model.recoveryLoadCount, 2, "Retry attempted a new load")
        XCTAssertFalse(model.needsReconnect, "The error state clears on success")
        XCTAssertEqual(model.webView?.url, url)
        server.stop()
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("Timed out"); return }
            try await SafeSleep.sleep(.milliseconds(50))
        }
    }
}

/// Forwards navigation events to the model; allows loopback pages past the claude.ai-only policy.
private final class LoopbackPolicyProxy: NSObject, WKNavigationDelegate {
    let model: ChiefOfStaffWebModel
    init(model: ChiefOfStaffWebModel) { self.model = model }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.host == "127.0.0.1" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        model.webView(webView, didStartProvisionalNavigation: navigation)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        model.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        model.webView(webView, didFail: navigation, withError: error)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        model.webView(webView, didFinish: navigation)
    }
}

@MainActor private func NoVoicePage() -> VoiceComposerPage {
    VoiceComposerPage(url: { nil }, isLoading: { false }, generation: { 0 }, evaluate: { _ in nil }, focus: {})
}

/// A one-page HTTP server on a fixed loopback port, started on demand.
private final class LocalPage: @unchecked Sendable {
    let port: UInt16
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "orchestrator-retry-tests")

    init() throws {
        // Reserve a free port, then release it so the first load is refused.
        let probe = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        probe.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        probe.newConnectionHandler = { $0.cancel() }
        probe.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = probe.port!.rawValue
        probe.cancel()
    }

    func start() throws {
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let body = "<html><body><p>Orchestrator</p></body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        self.listener = listener
    }

    func stop() { listener?.cancel() }
}
