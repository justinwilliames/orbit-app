import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class ArtifactCardTests: XCTestCase {
    private func fixture() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/artifact-stream.jsonl"))
    }
    private func model() throws -> NativeChatModel {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return NativeChatModel(accounts: ClaudeAccounts(home: home), permissions: PermissionCenter(home: home), resolve: { nil })
    }
    func testBothURLFormatsAndStrictLookalikeRejection() throws {
        let uuid = "00000000-0000-4000-8000-000000000003"
        for host in ["claude.ai", "CLAUDE.AI", "Claude.Ai"] {
            for path in ["/artifact/sample-123", "/code/artifact/" + uuid] {
                for suffix in ["", "/", "?view=preview", "#overview", "/?view=preview#overview"] {
                    let raw = "https://\(host)\(path)\(suffix)"
                    XCTAssertEqual(NativeChatModel.artifactURLs("[Artifact](\(raw))").first?.absoluteString, raw, raw)
                }
            }
        }
        for raw in ["http://claude.ai/artifact/id", "https://claude.ai.evil.test/artifact/id", "https://evil.test/claude.ai/artifact/id",
                    "https://claude.ai@evil.test/artifact/id", "https://user@claude.ai/artifact/id", "https://claude.ai:443/artifact/id",
                    "https://claude.ai/artifact/", "https://claude.ai/artifact/id/extra", "https://claude.ai/artifact/id//",
                    "https://claude.ai/Artifact/id", "https://claude.ai/code/artifact/not-a-uuid", "https://claude.ai/code/" + uuid,
                    "https://claude.ai/artifact-lookalike/id", "https://claude.ai/artifact/id%2Fextra"] {
            XCTAssertTrue(NativeChatModel.artifactURLs(raw).isEmpty, raw)
        }
    }
    func testArtifactFixtureAndReplayProduceExactlyOneTitledCard() throws {
        let model = try model()
        for byte in try fixture() { model.receive(Data([byte])) }
        model.receive(try fixture())
        let cards = model.entries.filter { $0.kind == .artifact }
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.text, "Sample overview")
        XCTAssertEqual(cards.first?.url?.absoluteString, "https://claude.ai/code/artifact/00000000-0000-4000-8000-000000000003?view=preview#overview")
    }
    func testNamedLinksSupplyArtifactTitleAndDoNotReplaceExplicitResultTitle() throws {
        let model = try model()
        model.receiveTranscript(try ChatWire.line(["type": "assistant", "uuid": "named", "message": ["content": "[Quarterly summary](https://claude.ai/artifact/summary)"]]))
        XCTAssertEqual(model.entries.first { $0.kind == .artifact }?.text, "Quarterly summary")
        model.receive(try fixture())
        model.receiveTranscript(try ChatWire.line(["type": "assistant", "uuid": "generic", "message": ["content": "[Artifact](https://claude.ai/code/artifact/00000000-0000-4000-8000-000000000003?view=preview#overview)"]]))
        XCTAssertEqual(model.entries.first { $0.url?.path.hasSuffix("00000000-0000-4000-8000-000000000003") == true }?.text, "Sample overview")
    }

    func testArtifactIdentifierResultAlsoProducesACard() throws {
        let model = try model()
        model.receive(try ChatWire.line(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "artifact-tool", "name": "Artifact"]]]]))
        model.receive(try ChatWire.line(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "artifact-tool", "content": ["id": "00000000-0000-4000-8000-000000000003", "title": "Identifier fixture"]]]]]))
        XCTAssertEqual(model.entries.filter { $0.kind == .artifact }.count, 1)
        XCTAssertEqual(model.entries.first { $0.kind == .artifact }?.text, "Identifier fixture")
        XCTAssertEqual(model.entries.first { $0.kind == .artifact }?.url?.path, "/code/artifact/00000000-0000-4000-8000-000000000003")
    }
    func testTranscriptAndRevisionsDiscoverLinksWithoutDuplicateCards() throws {
        let model = try model()
        func record(_ text: String) throws -> Data {
            try ChatWire.line(["type": "assistant", "uuid": "fixture-assistant", "message": ["content": [["type": "text", "text": text]]]])
        }
        model.receiveTranscript(try record("See https://claude.ai/artifact/sample"))
        model.receiveTranscript(try record("See https://CLAUDE.AI/artifact/sample/?view=preview#overview"))
        XCTAssertEqual(model.entries.filter { $0.kind == .artifact }.count, 1)
        XCTAssertEqual(model.entries.first { $0.kind == .artifact }?.text, "Artifact")
    }
    func testTokenSplitURLWaitsForCompletionInsteadOfMakingPartialCards() throws {
        let model = try model()
        for text in ["See https://claude.ai/artifact/", "sam", "ple"] {
            model.receive(try ChatWire.line(["type": "stream_event", "event": ["type": "content_block_delta", "delta": ["text": text]]]))
            XCTAssertTrue(model.entries.filter { $0.kind == .artifact }.isEmpty)
        }
        model.receive(try ChatWire.line(["type": "stream_event", "event": ["type": "content_block_stop"]]))
        XCTAssertEqual(model.entries.filter { $0.kind == .artifact }.count, 1)
        XCTAssertEqual(model.entries.first { $0.kind == .artifact }?.url?.path, "/artifact/sample")
    }
    func testFallbackKeySelectsModuleAndIgnoresRetiredBetaKey() throws {
        let suite = "ArtifactSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(NativeChatSettings.enabled(in: defaults), "claude.ai is the default Orchestrator chat")
        defaults.set(true, forKey: NativeChatSettings.key)
        XCTAssertFalse(NativeChatSettings.enabled(in: defaults), "the retired beta key never turns the CLI chat on")
        defaults.set(true, forKey: NativeChatSettings.fallbackKey)
        XCTAssertFalse(NativeChatSettings.enabled(in: defaults))
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        XCTAssertTrue(NativeChatSettings.enabled(in: defaults))
    }
    func testFallbackPreferenceActuallySwitchesTheMountedChatModule() async throws {
        _ = NSApplication.shared
        let suite = "ArtifactModule." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let connection = ClaudeConnection()
        connection.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
        let host = NSHostingView(rootView: OrchestratorChatSlot(native: try model(), connection: connection,
            legacyChat: { AnyView(Text("Legacy fallback fixture")) }).defaultAppStorage(defaults).frame(maxWidth: .infinity, maxHeight: .infinity))
        host.sizingOptions = []
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("legacy fallback fixture"), "claude.ai chat is the default")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        try await settle(host)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("what can i help with"), "opting in mounts the CLI chat")
        defaults.set(true, forKey: NativeChatSettings.fallbackKey)
        try await settle(host)
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("legacy fallback fixture"))
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).contains("what can i help with"))
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        let deadline = Date().addingTimeInterval(3)
        while !UISnapshotHarness.visibleText(in: window).contains("what can i help with") && Date() < deadline { try await settle(host) }
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("what can i help with"), UISnapshotHarness.visibleText(in: window))
        XCTAssertTrue(descendants(host).compactMap { $0 as? WKWebView }.isEmpty)
        XCTAssertFalse(window.isOnAnyScreen)
    }
    func testPageTitleFillsFallbackAndNeverReplacesToolTitle() throws {
        let model = try model()
        model.receiveTranscript(try ChatWire.line(["type": "assistant", "uuid": "link", "message": ["content": "https://claude.ai/artifact/sample"]]))
        let url = URL(string: "https://claude.ai/artifact/sample")!
        model.artifactPageLoaded(url, title: "Loaded page title")
        XCTAssertEqual(model.entries.first { $0.url == url }?.text, "Loaded page title")
        model.receive(try fixture())
        let titled = try XCTUnwrap(model.entries.first { $0.kind == .artifact && $0.text == "Sample overview" })
        model.artifactPageLoaded(try XCTUnwrap(titled.url), title: "Different page title")
        XCTAssertEqual(model.entries.first { $0.url == titled.url }?.text, "Sample overview")
    }
    func testOnePreviewRendererCancellationAndIconFallback() throws {
        var created = 0
        let previews = ChatArtifactPreviews(makeWeb: {
            created += 1
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            return WKWebView(frame: .zero, configuration: config)
        }, load: { _, _ in }) // no navigation/network
        let first = URL(string: "https://claude.ai/artifact/one")!, second = URL(string: "https://claude.ai/artifact/two")!
        let a = UUID(), b = UUID()
        previews.request(first, token: a); previews.request(second, token: b)
        XCTAssertEqual(created, 1); XCTAssertEqual(previews.activeLoadCount, 1)
        previews.cancel(first, token: a)
        XCTAssertEqual(created, 2); XCTAssertEqual(previews.activeLoadCount, 1)
        previews.cancel(second, token: b)
        XCTAssertEqual(previews.activeLoadCount, 0)
        XCTAssertTrue(previews.previews.isEmpty)
    }
    func testCardClickOpensExactURLInSheetAndCloseRetainsScrollOffscreen() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        let model = try model()
        let previews = ChatArtifactPreviews(permitsLoading: false)
        var pageCreations = 0
        let host = NSHostingView(rootView: NativeChatView(model: model, previews: previews, makeLinkWebView: {
            pageCreations += 1
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            return WKWebView(frame: .zero, configuration: config) // deliberately never navigates
        }).frame(width: 900, height: 650))
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 650), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { model.closeLink(); window.orderOut(nil); window.contentView = nil }
        try await settle(host)
        let clip = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first { !($0.documentView is ChatComposerTextView) }?.contentView)
        // Populate a mounted transcript so the shipping ScrollViewReader scrolls to
        // the final row, rather than scrolling to a lazy stack's estimated height.
        for index in 0..<18 {
            model.receiveTranscript(try ChatWire.line(["type": "user", "uuid": "earlier-\(index)", "message": ["content": "Earlier sample discussion \(index)."]]))
        }
        model.receive(try fixture())
        let card = try XCTUnwrap(model.entries.first { $0.kind == .artifact })
        for _ in 0..<4 { try await settle(host) }
        let button = try XCTUnwrap(accessible(host).first { $0.accessibilityIdentifier?() == "chat-artifact-card" })
        func cardOnScreen() throws -> CGRect {
            try XCTUnwrap(accessible(host).first { $0.accessibilityIdentifier?() == "chat-artifact-card" }?.accessibilityFrame())
        }
        // The card's distance from the top of the transcript document, in points.
        func cardInDocument() throws -> CGFloat {
            let document = try XCTUnwrap(clip.documentView)
            let rect = document.convert(window.convertFromScreen(try cardOnScreen()), from: nil)
            return document.isFlipped ? rect.minY : document.frame.height - rect.maxY
        }
        let seen = try cardOnScreen(), above = try cardInDocument()
        XCTAssertGreaterThan(seen.height, 0)
        let origin = clip.bounds.origin
        XCTAssertGreaterThan(origin.y, 0, "Exercise a scrolled transcript, not just its origin")
        // Invoke the shipping SwiftUI button without showing or clicking a window.
        XCTAssertTrue(button.accessibilityPerformPress?() ?? false)
        try await settle(host)
        XCTAssertEqual(model.openedLink?.url, card.url)
        XCTAssertEqual(pageCreations, 1)
        XCTAssertTrue(accessible(host).contains { $0.accessibilityIdentifier?() == "chat-artifact-sheet" })
        let close = try XCTUnwrap(accessible(host).first { $0.accessibilityLabel?() == "Close" })
        XCTAssertTrue(close.accessibilityPerformPress?() ?? false)
        try await settle(host)
        XCTAssertNil(model.openedLink)
        // What the reader sees stays put. Lazy rows above the card may be remeasured (they are
        // with always-visible scroll bars), and the offset must move by exactly that much.
        // A remeasure below the card changes the document height but must not move the offset.
        XCTAssertEqual(try cardOnScreen(), seen)
        let remeasured = try cardInDocument() - above
        XCTAssertEqual(clip.bounds.origin, CGPoint(x: origin.x, y: origin.y + remeasured))
        XCTAssertFalse(window.isOnAnyScreen)
    }
    func testLivePublishedArtifactProducesVisibleCard() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_ARTIFACT_LIVE_TEST"] == "1",
              let path = ProcessInfo.processInfo.environment["PULSAR_ARTIFACT_LIVE_STREAM"] else {
            throw XCTSkip("Only scripts/test-artifact-card.sh opts into real private publication.")
        }
        let model = try model()
        model.receive(try Data(contentsOf: URL(fileURLWithPath: path)))
        let cards = model.entries.filter { $0.kind == .artifact }
        XCTAssertTrue(model.entries.contains { $0.kind == .tool && $0.text.hasPrefix("Artifact") && $0.text.hasSuffix(" · done") }, "The real CLI must complete an Artifact tool call")
        XCTAssertEqual(cards.count, 1, "A real Artifact result must produce exactly one card")
        let card = try XCTUnwrap(cards.first)
        let host = NSHostingView(rootView: ChatArtifactCard(entry: card, previews: ChatArtifactPreviews(permitsLoading: false), open: {}))
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 180), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host)
        XCTAssertTrue(accessible(host).contains { $0.accessibilityIdentifier?() == "chat-artifact-card" })
        XCTAssertFalse(window.isOnAnyScreen)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func accessible(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [value] + (value.accessibilityChildren?() ?? []).flatMap { accessible($0 as AnyObject, depth: depth + 1) }
    }
    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
        try await SafeSleep.sleep(.milliseconds(100))
        host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
    }
}
