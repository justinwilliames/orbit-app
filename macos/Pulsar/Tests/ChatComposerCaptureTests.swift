import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Pulsar

/// Screenshots of the composer states. Opt-in and offline: run with
/// PULSAR_COMPOSER_CAPTURE_DIR=<output dir>. A fake transport stands in for the CLI and every
/// model gets a temporary home. It runs outside PULSAR_UI_SNAPSHOTS on purpose: snapshot mode
/// turns off the CLI resolver, so a send never reaches the fake transport and the streaming
/// state (Stop instead of Send) could not be shown.
@MainActor
private final class ComposerCaptureTransport: ChatTransport {
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws {}
    func interrupt() throws {}
    func stop() { continuation?.finish() }
}

@MainActor
final class ChatComposerCaptureTests: XCTestCase {
    private var destination = URL(fileURLWithPath: NSTemporaryDirectory())
    private var home = URL(fileURLWithPath: NSTemporaryDirectory())
    private var dark = false
    private var files: [String] = []

    func testCaptureComposerStates() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PULSAR_COMPOSER_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_COMPOSER_CAPTURE_DIR=<output dir> to render the composer states.")
        }
        _ = NSApplication.shared
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-composer-capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for isDark in [false, true] {
            dark = isDark
            for (label, size) in [("wide", CGSize(width: 1280, height: 700)), ("normal", CGSize(width: 900, height: 700)), ("narrow", CGSize(width: 420, height: 700))] {
                try await states(label, size)
            }
        }
        XCTAssertEqual(files.count, 42, files.joined(separator: ", "))
    }

    private func makeModel() -> NativeChatModel {
        NativeChatModel(transport: ComposerCaptureTransport(), cwd: home, accounts: ClaudeAccounts(home: home),
                        permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
    }

    private func states(_ width: String, _ size: CGSize) async throws {
        do { // empty: one line with the placeholder
            let model = makeModel()
            let window = try await mount(model, size)
            try await capture(window, "b-01-empty", width); dispose(window)
        }
        do { // multi-line: the box grows, then scrolls
            let model = makeModel()
            model.draft = (1...30).map { "Line \($0) of a longer draft that keeps going so the box grows, then scrolls." }.joined(separator: "\n")
            let window = try await mount(model, size)
            try await capture(window, "b-02-multiline", width); dispose(window)
        }
        do { // image and file chips
            let model = makeModel()
            let csv = home.appendingPathComponent("Garden plan.csv"); try Data("bed,crop\nnorth,peas\n".utf8).write(to: csv)
            let pdf = home.appendingPathComponent("Seed order.pdf"); try Data("%PDF-1.4 fixture".utf8).write(to: pdf)
            let png = home.appendingPathComponent("bed.png"); try Self.png().write(to: png)
            model.attachFiles([png, csv, pdf])
            model.draft = "Compare these with last year"
            let window = try await mount(model, size)
            try await capture(window, "b-03-chips", width); dispose(window)
        }
        do { // slash menu open
            let model = makeModel()
            model.draft = "/"
            let window = try await mount(model, size)
            try await capture(window, "b-04-slash-menu", width); dispose(window)
        }
        do { // Claude Code's own commands, found by typing their start
            let model = makeModel()
            model.receive(try Self.line(["type": "system", "subtype": "init", "session_id": "capture",
                                         "slash_commands": ["compact", "context", "usage", "mcp", "code-review", "caveman:caveman-commit"],
                                         "skills": ["caveman:caveman-commit"]]))
            model.draft = "/co"
            let window = try await mount(model, size)
            try await capture(window, "b-07-cli-commands", width); dispose(window)
        }
        do { // picker open, reached by typing /model and Return
            let model = makeModel()
            model.chooseModel("sonnet"); model.chooseEffort("high")
            model.draft = "/model"
            let window = try await mount(model, size)
            let text = try XCTUnwrap(descendants(window.contentView!).compactMap { $0 as? ChatComposerTextView }.first)
            text.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
            try await capture(window, "b-05-picker", width); dispose(window)
        }
        do { // streaming: Stop replaces Send, a queued message is counted
            let model = makeModel()
            model.draft = "Plan the spring beds"; model.sendDraft()
            model.receive(try Self.line(["type": "assistant", "message": ["content": [["type": "text", "text": "Here is a first pass at the north bed"]]]]))
            model.draft = "Also the watering"; model.sendDraft()
            model.draft = "And the greenhouse"
            let window = try await mount(model, size)
            XCTAssertTrue(model.busy); XCTAssertEqual(model.queued.count, 1)
            try await capture(window, "b-06-streaming-stop", width); dispose(window)
        }
    }

    // MARK: Tool cards

    /// The chat's tool steps: a running command, a finished read, a failed command with its
    /// output open, and a helper agent with its current step. Written as
    /// tool-cards-<phase>-<wide|narrow>-<light|dark>.png; set PULSAR_TOOL_CARD_PHASE.
    func testCaptureToolCards() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PULSAR_COMPOSER_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_COMPOSER_CAPTURE_DIR=<output dir> to render the tool cards.")
        }
        _ = NSApplication.shared
        let phase = env["PULSAR_TOOL_CARD_PHASE"] ?? "after"
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-tool-capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        files = []
        for isDark in [false, true] {
            dark = isDark
            for (label, size) in [("wide", CGSize(width: 1280, height: 900)), ("narrow", CGSize(width: 420, height: 1100))] {
                let model = try toolCardModel()
                let window = try await mountRows(model, size, expanded: ["bash-fail"])
                try await capture(window, "tool-cards-" + phase, label); dispose(window)
            }
        }
        ChatToolClock.now = { Date() }
        XCTAssertEqual(files.count, 4, files.joined(separator: ", "))
    }

    /// Feeds the tool steps as stream-json lines, the way the CLI sends them.
    private func toolCardModel() throws -> NativeChatModel {
        let model = makeModel()
        model.draft = "Build the app and check the chat tests"; model.sendDraft()
        func use(_ id: String, _ name: String, _ input: [String: Any], parent: String? = nil, ago seconds: Double = 0) throws {
            toolCardClock(seconds)
            var object: [String: Any] = ["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
            if let parent { object["parent_tool_use_id"] = parent }
            model.receive(try Self.line(object))
        }
        func result(_ id: String, _ text: String, error: Bool = false, parent: String? = nil, ago seconds: Double = 0) throws {
            toolCardClock(seconds)
            var object: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": text, "is_error": error]]]]
            if let parent { object["parent_tool_use_id"] = parent }
            model.receive(try Self.line(object))
        }
        try use("read-1", "Read", ["file_path": "/repo/macos/Pulsar/Sources/LiveMap/AgentMapStore.swift"], ago: 40)
        try result("read-1", "import SwiftUI\n\n/// Where every agent sits on the map.\nfinal class AgentMapStore {}", ago: 39.6)
        let failure = (1...40).map { "Test Case 'ChatToolCardTests.testCase\($0)' " + ($0 % 9 == 0 ? "failed (0.012 seconds)." : "passed (0.004 seconds).") }
            .joined(separator: "\n") + "\nerror: 4 tests failed"
        try use("bash-fail", "Bash", ["command": "swift test --filter ChatToolCardTests"], ago: 38)
        try result("bash-fail", failure, error: true, ago: 21.7)
        try use("task-1", "Task", ["description": "Nova: check the map labels", "subagent_type": "general-purpose",
                                   "prompt": "Check that every agent on the map shows its own name."], ago: 20)
        try use("sub-grep", "Grep", ["pattern": "portraitAsset"], parent: "task-1", ago: 18)
        try result("sub-grep", "Sources/CommandCentre/LiveMapView.swift:79", parent: "task-1", ago: 17)
        try use("sub-read", "Read", ["file_path": "/repo/macos/Pulsar/Sources/CommandCentre/LiveMapView.swift"], parent: "task-1", ago: 16)
        try use("bash-run", "Bash", ["command": "cd macos/Pulsar && bash scripts/build.sh --release"], ago: 12)
        toolCardClock(0)
        return model
    }

    /// Steps are timed by the tool-card clock; the capture sets it so durations read as real ones.
    private func toolCardClock(_ secondsAgo: Double) {
        let now = Date()
        ChatToolClock.now = { now.addingTimeInterval(-secondsAgo) }
    }

    /// The transcript rows alone, with chosen rows open, so a capture can show expanded output.
    private func mountRows(_ model: NativeChatModel, _ size: CGSize, expanded: Set<String>) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let previews = ChatArtifactPreviews(permitsLoading: false)
        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 10) {
                ForEach(model.entries) { entry in
                    ChatMessageRow(entry: entry, model: model, previews: previews, expanded: .constant(expanded), openLink: { _, _ in })
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(DesignTokens.surface))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.orderFront(nil)
        try await settle(window); try await settle(window)
        return window
    }

    private static func line(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) + Data([0x0a]) }
    private static func png() -> Data {
        let context = CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.35, green: 0.6, blue: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
        context.setFillColor(CGColor(red: 0.9, green: 0.8, blue: 0.4, alpha: 1)); context.fill(CGRect(x: 20, y: 20, width: 56, height: 30))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    private func mount(_ model: NativeChatModel, _ size: CGSize) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: NativeChatView(model: model, embedded: true, previews: ChatArtifactPreviews(permitsLoading: false))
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
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
            try await SafeSleep.sleep(.milliseconds(120))
        }
    }

    private func capture(_ window: OffscreenTestWindow, _ state: String, _ width: String) async throws {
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
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
