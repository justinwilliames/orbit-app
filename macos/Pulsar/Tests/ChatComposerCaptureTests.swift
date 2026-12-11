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

    /// Image in a sent bubble, two queued messages mid-turn, and the thread after an
    /// interrupt. PULSAR_CAPTURE_LABEL names the build (before, after). Uses only the model's
    /// public sends, so the same test renders origin/main.
    func testCaptureQueueInterruptImageStates() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PULSAR_COMPOSER_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_COMPOSER_CAPTURE_DIR=<output dir> to render the queue states.")
        }
        let label = env["PULSAR_CAPTURE_LABEL"] ?? "after"
        _ = NSApplication.shared
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-queue-capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/claude-interrupt-stream.jsonl")
        let interruptLines = try Data(contentsOf: fixture)
        let picture = try XCTUnwrap(ChatImageAttach.prepare(Self.png()))
        for (width, size) in [("1280", CGSize(width: 1280, height: 760)), ("420", CGSize(width: 420, height: 760))] {
            do {
                let model = makeModel()
                model.attach([picture]); model.draft = "What is in this picture?"; model.sendDraft()
                model.receive(try Self.line(["type": "assistant", "message": ["content": [["type": "text", "text": "A green square with a yellow band across it."]]]]))
                model.receive(try Self.line(["type": "result", "is_error": false]))
                let window = try await mount(model, size)
                try await capture(window, "queue-interrupt-images-\(label)-1-image-sent", width); dispose(window)
            }
            func queuedModel() throws -> NativeChatModel {
                let model = makeModel()
                model.draft = "Plan the spring beds"; model.sendDraft()
                model.receive(try Self.line(["type": "assistant", "message": ["content": [["type": "text", "text": "Here is a first pass at the north bed."]]]]))
                model.attach([picture]); model.draft = "Also the watering, using this sketch"; model.sendDraft()
                model.draft = "And the greenhouse"; model.sendDraft()
                return model
            }
            do {
                let model = try queuedModel()
                let window = try await mount(model, size)
                try await capture(window, "queue-interrupt-images-\(label)-2-queued", width); dispose(window)
            }
            do {
                let model = try queuedModel()
                model.interrupt()
                model.receive(interruptLines)
                let window = try await mount(model, size)
                try await capture(window, "queue-interrupt-images-\(label)-3-after-interrupt", width); dispose(window)
            }
        }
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
