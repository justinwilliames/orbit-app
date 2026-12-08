import AppKit
import Network
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class WebDownloadTests: XCTestCase {
    func testUniqueDownloadsNeverOverwriteAndStripDirectories() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-downloads-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lane = WebDownloads(directory: folder)
        let first = try lane.destination(filename: "../sample.txt")
        try Data("original".utf8).write(to: first)
        let second = try lane.destination(filename: "sample.txt")
        XCTAssertEqual(first.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(second.lastPathComponent, "sample (2).txt")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "original")
    }
    private final class Navigation: NSObject, WKNavigationDelegate {
        let downloads: WebDownloads
        var loaded: (() -> Void)?
        init(_ downloads: WebDownloads) { self.downloads = downloads }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { loaded?() }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(WebDownloads.wantsDownload(action) ? .download : .allow)
        }
        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(WebDownloads.wantsDownload(response) ? .download : .allow)
        }
        func webView(_ view: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { downloads.accept(download) }
        func webView(_ view: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { downloads.accept(download) }
    }
    func testLocalDownloadAttributeBlobDataAndAttachmentProduceFiles() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" else {
            throw XCTSkip("Set PULSAR_WEBKIT_TESTS=1 for real WebKit helper downloads")
        }
        _ = NSApplication.shared
        let server = try DownloadFixtureServer()
        let ready = expectation(description: "Local fixture listening")
        server.ready = { ready.fulfill() }; server.start()
        await fulfillment(of: [ready], timeout: 5)
        if let failure = server.failure { throw XCTSkip("Loopback fixture unavailable: " + failure) }
        let port = try XCTUnwrap(server.port)
        defer { server.stop() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-web-download-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let downloads = WebDownloads(directory: folder)
        let navigation = Navigation(downloads)
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.navigationDelegate = navigation
        let window = OffscreenTestWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web; window.orderBack(nil)
        defer { web.stopLoading(); window.orderOut(nil); window.contentView = nil }
        let loaded = expectation(description: "Fixture page loaded")
        navigation.loaded = { loaded.fulfill() }
        web.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!))
        await fulfillment(of: [loaded], timeout: 15)
        guard web.url?.host == "127.0.0.1", !web.isLoading else { return XCTFail("WebKit fixture did not load; download assertions cannot run") }
        navigation.loaded = nil
        var files: [URL] = []
        for id in ["attribute", "blob", "data", "attachment"] {
            let saved = expectation(description: "Saved " + id)
            downloads.completed = { url in files.append(url); saved.fulfill() }
            _ = try await web.evaluateJavaScript("document.getElementById('\(id)').click()")
            await fulfillment(of: [saved], timeout: 15)
            XCTAssertEqual(downloads.notice, "Saved to Downloads")
            XCTAssertNotNil(downloads.savedURL)
        }
        XCTAssertEqual(files.count, 4)
        XCTAssertEqual(Set(files).count, 4)
        for file in files {
            XCTAssertEqual(file.deletingLastPathComponent().path, folder.path)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "fixture payload")
        }
        XCTAssertFalse(window.isOnAnyScreen)
    }
}

private final class DownloadFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "pulsar.download.fixture")
    var ready: (() -> Void)?
    private(set) var failure: String?
    var port: UInt16? { listener.port?.rawValue }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.ready?()
            case .failed(let error): self?.failure = error.localizedDescription; self?.ready?()
            case .waiting(let error): self?.failure = error.localizedDescription; self?.ready?()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let page = request.hasPrefix("GET / HTTP")
                let payload = "fixture payload"
                let html = """
                <html><body>
                <a id="attribute" download="sample.txt" href="/file">download</a>
                <a id="blob" download="sample.txt">blob</a>
                <a id="data" download="sample.txt" href="data:text/plain;base64,Zml4dHVyZSBwYXlsb2Fk">data</a>
                <a id="attachment" href="/attachment">attachment</a>
                <script>document.getElementById('blob').href=URL.createObjectURL(new Blob(['fixture payload'],{type:'text/plain'}));</script>
                </body></html>
                """
                let body = Data((page ? html : payload).utf8)
                let attachment = request.hasPrefix("GET /attachment ") ? "Content-Disposition: attachment; filename=sample.txt\r\n" : ""
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(page ? "text/html" : "text/plain")\r\n\(attachment)Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
    }
    func stop() { listener.cancel() }
}
