import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Pulsar

/// Screenshots of conversation history: the list with fixture conversations, search with
/// results, and an opened old conversation, in light and dark at normal and narrow widths.
/// Opt-in and offline: run with PULSAR_REVIEW_CAPTURE_DIR=<output dir>. A replay transport
/// stands in for the CLI; the store is a temporary folder of fixture records.
@MainActor
final class ChatHistoryCaptureTests: XCTestCase {
    private var destination = URL(fileURLWithPath: NSTemporaryDirectory())
    private var dark = false
    private var files: [String] = []
    private var notes: [String] = []
    private let widths: [(String, CGSize)] = [("normal", CGSize(width: 900, height: 700)), ("narrow", CGSize(width: 420, height: 700))]

    func testCaptureHistoryStates() async throws {
        guard let path = ProcessInfo.processInfo.environment["PULSAR_REVIEW_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_REVIEW_CAPTURE_DIR=<output dir> to render the history screenshots.")
        }
        _ = NSApplication.shared
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for isDark in [false, true] {
            dark = isDark
            for (label, size) in widths { try await captureStates(label: label, size: size) }
        }
        try notes.joined(separator: "\n").write(to: destination.appendingPathComponent("history-capture-notes.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(files.count, 16)
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-history-capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Neutral fixture conversations spread over the day groups.
    private func fixtureStore() throws -> ChatConversationStore {
        let store = ChatConversationStore(directory: try folder().appendingPathComponent("Conversations")) { _ in }
        let now = Date()
        func save(_ id: String, _ title: String, ago: TimeInterval, parent: String? = nil, _ turns: [(String, String)]) throws {
            let date = now.addingTimeInterval(-ago)
            var messages: [ChatMessageRecord] = []
            for (index, turn) in turns.enumerated() {
                messages.append(ChatMessageRecord(id: "\(id)-u\(index)", role: .user, text: turn.0, createdAt: date))
                messages.append(ChatMessageRecord(id: "\(id)-a\(index)", role: .assistant, text: turn.1, createdAt: date))
            }
            try store.save(ChatConversationRecord(id: id, title: title, providerID: "claude-code", createdAt: date, updatedAt: date,
                                                  messages: messages, providerState: ["claude.session": "fixture-\(id)"], parentID: parent))
        }
        let long = (0..<14).map { index in
            ("Step \(index + 1): what should happen in week \(index + 1) of the bed plan?",
             index == 9 ? "In week 10, **thin the seedlings** at the second true leaf and start a weekly watering check on the greenhouse benches."
                        : "Week \(index + 1): keep the soil moist, check for slugs at dusk and note what has come up in the planting log.")
        }
        try save("spring-beds", "Plan the spring beds", ago: 20 * 60, long)
        try save("watering", "Greenhouse watering schedule", ago: 3 * 3_600,
                 [("How often should the greenhouse be watered in summer?", "Daily in hot spells, early in the morning. Pots dry out faster than beds.")])
        try save("watering-branch", "Greenhouse watering schedule", ago: 2 * 3_600, parent: "watering",
                 [("How often should the greenhouse be watered in spring?", "Every two to three days, more often for seedlings.")])
        try save("compost", "Compost bin troubleshooting", ago: 26 * 3_600,
                 [("The compost smells sour. What went wrong?", "Too much green material and not enough air. Add dry leaves and turn it.")])
        try save("tools", "Which hand tools to buy first", ago: 3 * 86_400,
                 [("Which hand tools should I buy first?", "A trowel, a hand fork, secateurs and a watering can with a fine rose.")])
        try save("frost", "Frost dates and fleece", ago: 5 * 86_400,
                 [("When is the last frost?", "Check your local average; keep fleece ready for two weeks after it, and water before a frost.")])
        try save("seed-order", "Seed order for next year", ago: 21 * 86_400,
                 [("Make a seed order list", "Peas, broad beans, two lettuces, carrots and a short row of beetroot.")])
        try save("shed", "Shed shelving layout", ago: 60 * 86_400,
                 [("Help me lay out shelves in the shed", "Heavy items low, seeds in a dry box up high, tools on a wall rail.")])
        store.reload()
        return store
    }

    private func makeModel(_ store: ChatConversationStore) throws -> NativeChatModel {
        let home = try folder()
        return NativeChatModel(transport: CaptureTransport(), cwd: home, accounts: ClaudeAccounts(home: home),
                               permissions: PermissionCenter(home: home), conversations: store,
                               resolve: { URL(fileURLWithPath: "/fixture/claude") })
    }

    private func captureStates(label: String, size: CGSize) async throws {
        // 01 the list, with the conversation on screen highlighted
        do {
            let store = try fixtureStore(), model = try makeModel(store)
            XCTAssertTrue(model.openConversation("watering"))
            model.historyVisible = true
            let window = try await mount(model, size: size)
            note(label, "01 list: groups=" + ChatHistory.groups(store.summaries).map { "\($0.bucket.rawValue)(\($0.items.count))" }.joined(separator: ", ")
                 + " visible=" + visibleText(window))
            try await capture(window, "history-01-list", label)
            dispose(window)
        }
        // 02 search with results
        do {
            let store = try fixtureStore(), model = try makeModel(store)
            model.historyVisible = true
            model.historySearch = "watering"
            let window = try await mount(model, size: size)
            note(label, "02 search hits=" + store.search("watering").map(\.conversationID).joined(separator: ", "))
            try await capture(window, "history-02-search", label)
            dispose(window)
        }
        // 03 an old conversation opened from a search result, scrolled to the match
        do {
            let store = try fixtureStore(), model = try makeModel(store)
            let hit = try XCTUnwrap(store.search("thin the seedlings").first)
            let window = try await mount(model, size: size)
            XCTAssertTrue(model.openConversation(hit.conversationID, scrollTo: hit.messageID))
            try await settle(window); try await SafeSleep.sleep(.milliseconds(350)); try await settle(window)
            note(label, "03 opened=\(hit.conversationID) target=\(hit.messageID ?? "-") entries=\(model.entries.count) session=\(model.sessionID ?? "-")")
            try await capture(window, "history-03-opened", label)
            dispose(window)
        }
        // 04 a search with no results
        do {
            let store = try fixtureStore(), model = try makeModel(store)
            model.historyVisible = true
            model.historySearch = "no such words"
            let window = try await mount(model, size: size)
            note(label, "04 no-result search hits=\(store.search("no such words").count)")
            try await capture(window, "history-04-no-results", label)
            dispose(window)
        }
    }

    // MARK: Rendering (same approach as ChatDesignReviewCaptureTests)

    private func mount(_ model: NativeChatModel, size: CGSize) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: NativeChatView(model: model, embedded: true, previews: ChatArtifactPreviews(permitsLoading: false))
            .defaultAppStorage(UISnapshotMode.defaults)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.surface))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.orderFront(nil)
        try await settle(window); try await settle(window)
        XCTAssertFalse(window.isOnAnyScreen)
        return window
    }
    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
        try await SafeSleep.sleep(.milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    private func capture(_ window: OffscreenTestWindow, _ state: String, _ width: String, prepare: (() -> Void)? = nil) async throws {
        prepare?()
        try await settle(window)
        let name = "\(state)-\(width)-\(dark ? "dark" : "light").png"
        let view = try XCTUnwrap(window.contentView)
        let cached = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: cached)
        let data = try XCTUnwrap(cached.representation(using: .png, properties: [:]))
        try data.write(to: destination.appendingPathComponent(name), options: .atomic)
        files.append(name)
    }
    private func dispose(_ window: OffscreenTestWindow) { window.orderOut(nil); window.contentView = nil; window.close() }
    private func note(_ label: String, _ line: String) { if !dark { notes.append("[\(label)] " + line) } }
    private func walk(_ object: AnyObject, depth: Int = 0, _ visit: (AnyObject) -> Void) {
        guard depth < 40 else { return }
        visit(object)
        for child in object.accessibilityChildren?() ?? [] { walk(child as AnyObject, depth: depth + 1, visit) }
    }
    private func visibleText(_ window: NSWindow) -> String {
        guard let root = window.contentView else { return "" }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        var parts: [String] = []
        walk(root) { object in
            if let label = object.accessibilityLabel?(), !label.isEmpty { parts.append(label) }
        }
        return parts.prefix(40).joined(separator: " | ")
    }
}

@MainActor
private final class CaptureTransport: ChatTransport {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        AsyncStream { _ in }
    }
    func write(_ data: Data) throws {}
    func interrupt() throws {}
    func stop() {}
}
