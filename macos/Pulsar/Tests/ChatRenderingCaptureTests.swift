import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import Pulsar

/// Review capture of reply rendering and message actions. Opt-in and offline: run with
/// PULSAR_UI_SNAPSHOTS=1 and PULSAR_REVIEW_CAPTURE_DIR=<output dir>. Entries are installed
/// directly (no CLI, no network); images in replies are never fetched.
@MainActor
final class ChatRenderingCaptureTests: XCTestCase {
    private var destination = URL(fileURLWithPath: NSTemporaryDirectory())
    private var dark = false
    private var files: [String] = []
    private var appearance: String { dark ? "dark" : "light" }

    func testCaptureRenderingMatrix() async throws {
        let env = ProcessInfo.processInfo.environment
        guard UISnapshotMode.enabled, let path = env["PULSAR_REVIEW_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS=1 and PULSAR_REVIEW_CAPTURE_DIR=<output dir> to render the reply rendering matrix.")
        }
        _ = NSApplication.shared
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-render-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        for isDark in [false, true] {
            dark = isDark
            for (label, width) in [("normal", CGFloat(900)), ("narrow", CGFloat(420))] {
                let model = NativeChatModel(transport: CaptureTransport(), cwd: home, accounts: ClaudeAccounts(home: home),
                                            permissions: PermissionCenter(home: home), resolve: { nil })
                model.installUISnapshot(Self.entries)
                // The chat shell as it appears (top of the transcript), actions shown as on hover.
                let chat = try await mount(NativeChatView(model: model, embedded: true, previews: ChatArtifactPreviews(permitsLoading: false))
                    .environment(\.chatMessageActionsPinned, true), size: CGSize(width: width, height: 700))
                try await capture(chat, "render-01-chat", label)
                dispose(chat)
                // The whole long reply, unclipped, so every block can be checked.
                let rows = VStack(alignment: .leading, spacing: 12) {
                    ForEach(model.entries) { entry in
                        ChatMessageRow(entry: entry, model: model, previews: ChatArtifactPreviews(permitsLoading: false),
                                       expanded: .constant([]), openLink: { _, _ in })
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .environment(\.chatMessageActionsPinned, true)
                let full = try await mount(rows, size: CGSize(width: width, height: width < 600 ? 2300 : 1500))
                try await capture(full, "render-02-full-reply", label)
                dispose(full)
                // A reply mid-stream: an unclosed fence and a table header still waiting for its separator.
                let partial = ChatReplyBubble { ChatMarkdownView(text: Self.partial, streaming: true).frame(maxWidth: .infinity, alignment: .leading) }
                    .padding(12)
                let streaming = try await mount(VStack { partial; Spacer(minLength: 0) }, size: CGSize(width: width, height: 360))
                try await capture(streaming, "render-03-streaming", label)
                dispose(streaming)
            }
        }
        XCTAssertEqual(files.count, 12, files.joined(separator: ", "))
        print("CHAT_RENDER_CAPTURES " + files.joined(separator: " "))
    }

    static let partial = """
    Here is the script so far:

    ```python
    def plant(bed):
        for row in range(3):
            print(f"Sowing row {row} in {bed}")
    """

    static var entries: [ChatEntry] {
        [ChatEntry(kind: .user, text: "Plan my spring beds and give me the watering script."),
         ChatEntry(kind: .assistant, text: ChatRenderingFixture.reply, turn: UUID()),
         ChatEntry(kind: .user, text: "Shorter version please."),
         ChatEntry(kind: .assistant, text: "### Short version\n\nPeas first, then beans. Water **twice a week**:\n\n```sh\nwater --beds north,south --days tue,fri\n```", turn: UUID())]
    }

    private func mount<V: View>(_ view: V, size: CGSize) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: view
            .defaultAppStorage(UISnapshotMode.defaults)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
        try await SafeSleep.sleep(.milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    private func capture(_ window: OffscreenTestWindow, _ state: String, _ width: String) async throws {
        try await settle(window)
        let name = "\(state)-\(width)-\(appearance).png"
        let view = try XCTUnwrap(window.contentView)
        let cached = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: cached)
        let data = try XCTUnwrap(cached.representation(using: .png, properties: [:]))
        try data.write(to: destination.appendingPathComponent(name), options: .atomic)
        files.append(name)
    }
    private func dispose(_ window: OffscreenTestWindow) { window.orderOut(nil); window.contentView = nil; window.close() }
}

@MainActor
private final class CaptureTransport: ChatTransport {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> { AsyncStream { $0.finish() } }
    func write(_ data: Data) throws {}
    func interrupt() throws {}
    func stop() {}
}
