import AppKit
import QuartzCore
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

/// Design review capture of the CLI chat and its artifact/link preview pane.
/// Opt-in and offline: run with PULSAR_UI_SNAPSHOTS=1 and PULSAR_REVIEW_CAPTURE_DIR=<output dir>.
/// The same file renders the "before" and "after" builds unchanged; only the output dir differs.
/// No CLI, no network, no daemon: a replay transport feeds stream-json lines and every web
/// page is a local HTML fixture under Fixtures/review loaded into a non-persistent store.
@MainActor
private final class ReviewChatTransport: ChatTransport {
    var writes = 0
    var interrupted = false
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes += 1 }
    func interrupt() throws { interrupted = true }
    func stop() { continuation?.finish() }
}

/// Allows only about: and file: loads, so a fixture page can never reach the network.
@MainActor
private final class ReviewOfflinePages: NSObject, WKNavigationDelegate {
    var failures: [ObjectIdentifier: String] = [:]
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? "about"
        decisionHandler(["about", "file"].contains(scheme) ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failures[ObjectIdentifier(webView)] = error.localizedDescription
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failures[ObjectIdentifier(webView)] = error.localizedDescription
    }
}

@MainActor
final class ChatDesignReviewCaptureTests: XCTestCase {
    private var destination = URL(fileURLWithPath: NSTemporaryDirectory())
    private var home = URL(fileURLWithPath: NSTemporaryDirectory())
    private var dark = false
    private var log: [String] = []
    private var files: [String] = []
    private var unrendered: [String] = []
    private let pages = ReviewOfflinePages()
    private let artifactA = URL(string: "https://claude.ai/code/artifact/00000000-0000-4000-8000-0000000000a1")!
    private let artifactB = URL(string: "https://claude.ai/code/artifact/00000000-0000-4000-8000-0000000000b2")!
    private let widths: [(String, CGSize)] = [("normal", CGSize(width: 900, height: 700)), ("narrow", CGSize(width: 420, height: 700))]
    private var fixtures: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/review") }
    private var appearance: String { dark ? "dark" : "light" }

    func testCaptureChatDesignReviewMatrix() async throws {
        let env = ProcessInfo.processInfo.environment
        guard UISnapshotMode.enabled, let path = env["PULSAR_REVIEW_CAPTURE_DIR"], !path.isEmpty else {
            throw XCTSkip("Set PULSAR_UI_SNAPSHOTS=1 and PULSAR_REVIEW_CAPTURE_DIR=<output dir> to render the chat review matrix.")
        }
        _ = NSApplication.shared
        destination = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-review-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        log = ["# Chat design review capture", "",
               "Offline: replay transport (no CLI), local HTML fixtures (no network), OffscreenTestWindow only.",
               "Embedded = true, as in Command Centre > Orchestrator in CLI-chat mode.",
               "Sends go to the replay transport with a fixture resolver, so busy, queued and multi-turn states are real.", ""]
        defer { writeLog() }

        for isDark in [false, true] {
            dark = isDark
            for (label, size) in widths {
                try await captureChatStates(label: label, size: size)
                try await capturePreviewStates(label: label, size: size)
            }
        }
        dark = false
        try await keyboardFlow()
        contrastTable()
        XCTAssertFalse(files.isEmpty)
    }

    // MARK: Chat states

    private func makeModel(installed: Bool = true) -> (NativeChatModel, ReviewChatTransport) {
        let transport = ReviewChatTransport()
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                                    permissions: PermissionCenter(home: home), resolve: { installed ? URL(fileURLWithPath: "/fixture/claude") : nil })
        return (model, transport)
    }

    private func lines(_ objects: [[String: Any]]) throws -> Data {
        var data = Data()
        for object in objects { data.append(try JSONSerialization.data(withJSONObject: object)); data.append(0x0a) }
        return data
    }
    private func reply(_ text: String) -> [String: Any] { ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]] }
    private let done: [String: Any] = ["type": "result", "is_error": false]

    private static let markdownOne = """
    ## Spring bed plan

    Here is a first pass. **Peas** go in first, then *broad beans*.

    1. Clear the north bed
    2. Add compost
    3. Sow peas along the fence

    - Keep soil moist
    - Thin seedlings at the second leaf

    > Frost can still arrive in early spring, so keep fleece nearby.

    ```swift
    let beds = ["North", "South", "Greenhouse"]
    for bed in beds { print("Prepare \\(bed)") }
    ```

    | Bed | Crop | Week |
    | --- | --- | --- |
    | North | Peas | 1 |
    | South | Beans | 2 |

    See the [planting guide](https://example.com/planting) for spacing, and `inline code` for the config key.
    """
    private static let markdownTwo = """
    ### Watering

    Water deeply twice a week rather than a little every day. A long line follows to show wrapping at narrow widths: the greenhouse needs a short daily cycle because pots dry out quickly in direct sun.
    """

    private func sendTurn(_ model: NativeChatModel, prompt: String, answer: String) throws {
        model.draft = prompt; model.sendDraft()
        model.receive(try lines([reply(answer), done]))
    }

    private func captureChatStates(label: String, size: CGSize) async throws {
        let wide = label == "normal"
        // 01 empty
        do {
            let (model, _) = makeModel()
            let window = try await mount(model: model, size: size)
            try await capture(window, "chat-01-empty", label, axDump: wide)
            dispose(window)
        }
        // 02 composer focused (record first responder)
        do {
            let (model, _) = makeModel()
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Focus after mount (empty chat): " + responderName(window)) }
            try await capture(window, "chat-02-composer-focused", label)
            dispose(window)
        }
        // 03 composer with long text
        do {
            let (model, _) = makeModel()
            model.draft = (1...9).map { "Line \($0) of a long draft message that keeps going so the composer has to wrap and scroll." }.joined(separator: "\n")
            let window = try await mount(model: model, size: size)
            try await capture(window, "chat-03-composer-long-text", label)
            dispose(window)
        }
        // 04 sending (busy, no reply yet)
        do {
            let (model, _) = makeModel()
            model.draft = "Plan the spring beds"; model.sendDraft()
            let window = try await mount(model: model, size: size)
            try await capture(window, "chat-04-sending", label, axDump: wide)
            dispose(window)
        }
        // 05 queued message + draft typed while busy
        do {
            let (model, _) = makeModel()
            model.draft = "Plan the spring beds"; model.sendDraft()
            model.draft = "Also check the watering zones"; model.sendDraft()
            model.draft = "And one more while it works"
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Queued state: queued=\(model.queued.count) status=\"\(model.status)\" busy=\(model.busy)") }
            try await capture(window, "chat-05-queued", label, axDump: wide)
            dispose(window)
        }
        // 06 two-turn markdown conversation: bottom (default) and top
        do {
            let (model, _) = makeModel()
            try sendTurn(model, prompt: "Help me plan the spring beds", answer: Self.markdownOne)
            try sendTurn(model, prompt: "And watering?", answer: Self.markdownTwo)
            let window = try await mount(model: model, size: size)
            try await capture(window, "chat-06-markdown-bottom", label, axDump: wide)
            scrollTranscript(window, toTop: true)
            try await capture(window, "chat-06-markdown-top", label)
            dispose(window)
        }
        // 07/08 tool rows collapsed, expanded, one failed
        do {
            let (model, _) = makeModel()
            model.draft = "Check my notes and run the tests"; model.sendDraft()
            model.receive(try lines([
                ["type": "assistant", "message": ["content": [
                    ["type": "tool_use", "id": "review-read", "name": "Read", "input": ["file_path": "docs/garden-notes.md"]],
                    ["type": "tool_use", "id": "review-bash", "name": "Bash", "input": ["command": "swift test --filter GardenTests", "description": "Run the garden tests"]]]]],
                ["type": "user", "message": ["content": [
                    ["type": "tool_result", "tool_use_id": "review-read", "content": "12 beds, 4 zones"],
                    ["type": "tool_result", "tool_use_id": "review-bash", "is_error": true, "content": "error: GardenTests failed (2 of 14)"]]]],
                reply("I read your notes. Two garden tests fail; the details are in the Bash row above."), done]))
            let window = try await mount(model: model, size: size)
            try await capture(window, "chat-07-tools-collapsed", label, axDump: wide)
            let pressedRead = press(containing: "read", in: window)
            let pressedBash = press(containing: "bash", in: window)
            try await settle(window)
            if wide && !dark { note("Tool rows expand via accessibility press: Read=\(pressedRead) Bash=\(pressedBash)") }
            try await capture(window, "chat-08-tools-expanded", label, axDump: wide)
            dispose(window)
        }
        // 09 permission requested mid-turn
        do {
            let (model, _) = makeModel()
            model.draft = "Run the tests"; model.sendDraft()
            model.receive(try lines([["type": "control_request", "request_id": "review-permission",
                "request": ["subtype": "can_use_tool", "tool_name": "Bash", "input": ["command": "npm test"]]]]))
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Permission pending: pendingPermissionCount=\(model.pendingPermissionCount); chat shows: " + visibleText(window)) }
            try await capture(window, "chat-09-permission-pending", label, axDump: wide)
            dispose(window)
        }
        // 10 CLI exited mid-turn
        do {
            let (model, transport) = makeModel()
            model.draft = "Plan the spring beds"; model.sendDraft()
            transport.continuation?.yield(.exited(1))
            try await waitFor { model.failedPrompt != nil }
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Exit state: status=\"\(model.status)\" failedPrompt=\(model.failedPrompt != nil)") }
            try await capture(window, "chat-10-exit-error", label, axDump: wide)
            dispose(window)
        }
        // 11 usage limit
        do {
            let (model, transport) = makeModel()
            model.draft = "Plan the spring beds"; model.sendDraft()
            transport.continuation?.yield(.usageLimit)
            try await waitFor { model.waitingForUsageReset }
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Usage limit: status=\"\(model.status)\"") }
            try await capture(window, "chat-11-usage-limit", label, axDump: wide)
            dispose(window)
        }
        // 12 header actions (Cmd-K) open, with a conversation behind
        do {
            let (model, _) = makeModel()
            try sendTurn(model, prompt: "Hello", answer: "Hi. What would you like to plan?")
            let window = try await mount(model: model, size: size)
            let pressed = press(containing: "actions", in: window)
            try await settle(window)
            if wide && !dark { note("Actions button pressed=\(pressed)") }
            try await capture(window, "chat-12-actions-open", label, axDump: wide)
            dispose(window)
        }
        // 13 header account label (two accounts configured). The chat header reads the real
        // accounts file, so the label is rendered with the same view and an injected count.
        do {
            let header = VStack(alignment: .leading, spacing: 10) {
                HStack { AccountNameTag(name: "default", configuredAccountCount: 2); Spacer() }
                HStack { AccountNameTag(name: "work", configuredAccountCount: 2); Spacer() }
            }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let window = try await mount(header, size: CGSize(width: size.width, height: 120))
            try await capture(window, "chat-13-account-label", label)
            dispose(window)
        }
        // 14 long conversation (42 entries), opened at the latest message
        do {
            let model = try longModel()
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Long conversation: entries=\(model.entries.count)") }
            try await capture(window, "chat-14-long", label, axDump: wide)
            dispose(window)
        }
        // 15 streaming mid-reply: deltas arrived, no result yet
        do {
            let (model, _) = makeModel()
            try sendTurn(model, prompt: "Help me plan the spring beds", answer: Self.markdownTwo)
            model.draft = "Now the north bed in detail"; model.sendDraft()
            model.receive(try lines([["type": "system", "subtype": "init", "model": "fixture-model-large"],
                ["type": "stream_event", "event": ["type": "message_start"]],
                ["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta",
                    "text": "## North bed\n\nStart by clearing last year's stems, then spread two barrows of compost and"]]]]))
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Streaming: busy=\(model.busy) currentModel=\(model.currentModel ?? "none")") }
            try await capture(window, "chat-15-streaming", label, axDump: wide)
            dispose(window)
        }
        // 16 scrolled up: the reader left the bottom, two replies landed, the pill counts them
        do {
            let model = try longModel()
            let window = try await mount(model: model, size: size)
            // Lazy rows above re-measure as they come into view; scroll again once they have.
            scrollTranscript(window, toTop: true); try await settle(window)
            scrollTranscript(window, toTop: true)
            if let scroll = transcriptScroll(window) { NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll) }
            try await settle(window)
            model.receive(try lines([["type": "stream_event", "event": ["type": "message_start"]], reply("A reply that lands while you read further up.")]))
            model.receive(try lines([["type": "stream_event", "event": ["type": "message_start"]], reply("And a second one.")]))
            try await settle(window)
            if wide && !dark { note("Scrolled up: pill buttons=" + axButtons(window).filter { $0.hasPrefix("Jump") }.joined(separator: " | ")) }
            // No full accessibility dump here: reading the label of the selectable user bubble at
            // the top of a scrolled-up transcript recurses inside SwiftUI and crashes the runner
            // (ChatMessageList, reported as a side finding). The pill's buttons are noted above.
            try await capture(window, "chat-16-scrolled-up", label)
            dispose(window)
        }
        // 17 the command-line app is not installed: the send stays in the box, the banner says what to do
        do {
            let (model, _) = makeModel(installed: false)
            model.draft = "Plan the spring beds"; model.sendDraft()
            let window = try await mount(model: model, size: size)
            if wide && !dark { note("Not installed: setupProblem=\"\(model.setupProblem ?? "none")\" draft=\"\(model.draft)\"") }
            try await capture(window, "chat-17-not-installed", label, axDump: wide)
            dispose(window)
        }
        // 18 offline
        do {
            let (model, _) = makeModel()
            let network = ChatNetworkStatus(monitor: false); network.online = false
            let window = try await mount(model: model, size: size, network: network)
            try await capture(window, "chat-18-offline", label, axDump: wide)
            dispose(window)
        }
    }

    private func longModel() throws -> NativeChatModel {
        let (model, _) = makeModel()
        for index in 1...21 {
            try sendTurn(model, prompt: "Question \(index): what goes in bed \(index)?",
                         answer: "Bed \(index) takes peas along the fence and lettuce in the shade. Water it twice a week.")
        }
        return model
    }

    private func transcriptScroll(_ window: NSWindow) -> NSScrollView? {
        descendants(window.contentView!).compactMap { $0 as? NSScrollView }
            .max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) })
    }

    // MARK: Preview pane states

    private func fixtureWeb(_ name: String?, load: Bool = true) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        web.navigationDelegate = pages
        web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        guard load, let name else { return web }
        if name == "missing" {
            web.loadFileURL(fixtures.appendingPathComponent("does-not-exist.html"), allowingReadAccessTo: fixtures)
        } else {
            let html = try String(contentsOf: fixtures.appendingPathComponent(name + ".html"), encoding: .utf8)
            web.loadHTMLString(html, baseURL: nil)
        }
        try await waitFor(seconds: 10) { !web.isLoading }
        return web
    }

    private func previewImage(_ name: String) async throws -> NSImage? {
        let web = try await fixtureWeb(name)
        let holder = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        holder.contentView = web
        holder.orderFront(nil)
        defer { holder.orderOut(nil); holder.contentView = nil; holder.close() }
        try await SafeSleep.sleep(.milliseconds(150))
        return try? await web.takeSnapshot(configuration: nil)
    }

    private func cardModel() throws -> NativeChatModel {
        let (model, _) = makeModel()
        try sendTurn(model, prompt: "Make me two artifacts",
                     answer: "Here are both: [Garden planner overview](\(artifactA.absoluteString)) and [Watering schedule](\(artifactB.absoluteString)).")
        return model
    }

    private func capturePreviewStates(label: String, size: CGSize) async throws {
        let wide = label == "normal"
        let thumbA = try await previewImage("artifact-a"), thumbB = try await previewImage("artifact-b")
        if thumbA == nil || thumbB == nil { unrendered.append("artifact card thumbnails (\(appearance) \(label)): WebKit snapshot unavailable; icon fallback shown") }
        let previews = ChatArtifactPreviews(permitsLoading: false, initialPreviews: [
            artifactA: .init(image: thumbA, title: "Garden planner overview"),
            artifactB: .init(image: thumbB, title: "Watering schedule")])
        // 20 artifact cards in the transcript
        do {
            let model = try cardModel()
            let window = try await mount(model: model, size: size, previews: previews)
            try await capture(window, "preview-20-cards-in-chat", label, axDump: wide)
            dispose(window)
        }
        // 21 opened artifact A from its card, 22 scrolled
        do {
            let model = try cardModel()
            let web = try await fixtureWeb("artifact-a")
            let window = try await mount(model: model, size: size, previews: previews, web: { web })
            let opened = press(containing: "expand garden", in: window)
            try await settle(window)
            if !opened { model.openLink(artifactA, title: "Garden planner overview"); try await settle(window) }
            if wide && !dark { note("Card press opened sheet via accessibility: \(opened); focus with sheet open: " + responderName(window)) }
            try await capture(window, "preview-21-open-artifact", label, axDump: wide)
            _ = try? await web.evaluateJavaScript("document.getElementById('s3').scrollIntoView()")
            try await settle(window)
            try await capture(window, "preview-22-scrolled", label)
            dispose(window)
        }
        // 23 loading: the pane before the page has produced a frame
        do {
            let model = try cardModel()
            let web = try await fixtureWeb(nil, load: false)
            model.openLink(artifactA, title: "Garden planner overview")
            let window = try await mount(model: model, size: size, previews: previews, web: { web })
            try await capture(window, "preview-23-loading", label)
            dispose(window)
        }
        // 24 load error: a local file that does not exist
        do {
            let model = try cardModel()
            let web = try await fixtureWeb("missing")
            model.openLink(artifactA, title: "Garden planner overview")
            let window = try await mount(model: model, size: size, previews: previews, web: { web })
            if wide && !dark { note("Error state: WebKit failure=\(pages.failures[ObjectIdentifier(web)] ?? "none")") }
            try await capture(window, "preview-24-load-error", label, axDump: wide)
            dispose(window)
        }
        // 25 sign-in wall stand-in (local, generic, not a real service)
        do {
            let model = try cardModel()
            let web = try await fixtureWeb("signin-wall")
            model.openLink(artifactA, title: "Garden planner overview")
            let window = try await mount(model: model, size: size, previews: previews, web: { web })
            try await capture(window, "preview-25-signin-wall", label)
            dispose(window)
        }
        // 26 switching: close A, open B from the second card
        do {
            let model = try cardModel()
            let webA = try await fixtureWeb("artifact-a"), webB = try await fixtureWeb("artifact-b")
            let window = try await mount(model: model, size: size, previews: previews,
                                         web: { model.openedLink?.url == self.artifactB ? webB : webA })
            model.openLink(artifactA, title: "Garden planner overview")
            try await settle(window)
            model.closeLink()
            try await settle(window)
            let opened = press(containing: "expand watering", in: window)
            try await settle(window)
            if !opened { model.openLink(artifactB, title: "Watering schedule"); try await settle(window) }
            if wide && !dark {
                note("Switch A to B: opened via card=\(opened); sheet title now \"\(model.openedLink?.title ?? "none")\"")
                let labels = axButtons(window)
                note("Preview sheet controls (accessibility buttons): " + labels.joined(separator: " | "))
                for wanted in ["open in browser", "back", "reload", "copy link"] {
                    if !labels.contains(where: { $0.lowercased().contains(wanted) }) { unrendered.append("preview '\(wanted)' control: not present in this build") }
                }
            }
            try await capture(window, "preview-26-switched-to-b", label, axDump: wide)
            dispose(window)
        }
    }

    // MARK: Keyboard flow

    private func key(_ window: NSWindow, _ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    private func keyboardFlow() async throws {
        note(""); note("## Keyboard flow (light, 900 wide, offscreen key events)")
        let (model, transport) = makeModel()
        let web = try await fixtureWeb("artifact-a")
        let window = try await mount(model: model, size: CGSize(width: 900, height: 700), titled: true, web: { web })
        window.makeKey()
        try await settle(window)
        note("1. After mount, first responder: " + responderName(window))
        guard let composer = window.firstResponder as? ChatComposerTextView ?? descendants(window.contentView!).compactMap({ $0 as? ChatComposerTextView }).first else {
            note("No composer text view found; keyboard flow not runnable"); return
        }
        if window.firstResponder !== composer { window.makeFirstResponder(composer) }
        composer.insertText("Plan the beds", replacementRange: composer.selectedRange())
        composer.keyDown(with: key(window, 36, "\r", .shift))
        try await settle(window)
        note("2. Shift-Return: composer contains newline=\(composer.string.contains("\n")); entries=\(model.entries.count)")
        composer.insertText("please", replacementRange: composer.selectedRange())
        composer.keyDown(with: key(window, 36, "\r"))
        try await settle(window)
        note("3. Return: sent=\(model.entries.contains { $0.kind == .user }); busy=\(model.busy); draft empty=\(model.draft.isEmpty); writes=\(transport.writes); first responder: " + responderName(window))
        composer.keyDown(with: key(window, 53, "\u{1b}"))
        try await settle(window)
        note("4. Esc while busy: interrupt sent=\(transport.interrupted); status=\"\(model.status)\"")
        let before = composer.string
        composer.keyDown(with: key(window, 48, "\t"))
        try await settle(window)
        note("5. Tab in composer: inserted tab=\(composer.string.count > before.count && composer.string.contains("\t")); first responder: " + responderName(window))
        window.makeFirstResponder(composer)
        var chain: [String] = []
        for _ in 0..<6 { window.selectNextKeyView(nil); chain.append(responderName(window)) }
        note("6. Key-view loop from composer (window.selectNextKeyView x6): " + chain.joined(separator: " -> "))
        let handledK = window.performKeyEquivalent(with: key(window, 40, "k", .command))
        try await settle(window)
        note("7. Cmd-K: handled=\(handledK); 'New conversation' visible=\(visibleText(window).contains("new conversation"))")
        model.openLink(artifactA, title: "Garden planner overview")
        try await settle(window)
        note("8. Sheet open: first responder: " + responderName(window))
        let handledEsc = window.performKeyEquivalent(with: key(window, 53, "\u{1b}"))
        try await settle(window)
        var closed = model.openedLink == nil
        note("9. Esc as key equivalent with sheet open: handled=\(handledEsc); sheet closed=\(closed)")
        if !closed {
            window.sendEvent(key(window, 53, "\u{1b}"))
            try await settle(window)
            closed = model.openedLink == nil
            note("   Esc via window.sendEvent: sheet closed=\(closed)")
        }
        try await settle(window)
        note("10. After sheet closes, first responder: " + responderName(window))
        dispose(window)
    }

    // MARK: Contrast (instrumented from DesignTokens)

    private func contrastTable() {
        note(""); note("## Token contrast (WCAG ratio, current theme)")
        func rgb(_ token: ThemePalette.Token, dark: Bool) -> NSColor {
            var out = NSColor.black
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                out = DesignTokens.nativeColour(token).usingColorSpace(.sRGB) ?? .black
            }
            return out
        }
        func lum(_ c: NSColor) -> Double {
            func ch(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * ch(c.redComponent) + 0.7152 * ch(c.greenComponent) + 0.0722 * ch(c.blueComponent)
        }
        let pairs: [(ThemePalette.Token, ThemePalette.Token)] = [(.text, .surface), (.textSecondary, .surface), (.textSecondary, .surfaceAlt),
            (.text, .accentTint), (.accentText, .surfaceAlt), (.textTertiary, .surface), (.border, .surface),
            (.text, .raised), (.textSecondary, .raised), (.textSecondary, .fill), (.text, .warningTint), (.textSecondary, .warningTint)]
        for isDark in [false, true] {
            for (fg, bg) in pairs {
                let a = lum(rgb(fg, dark: isDark)), b = lum(rgb(bg, dark: isDark))
                note(String(format: "- %@ %@ on %@: %.2f:1", isDark ? "dark" : "light", "\(fg)", "\(bg)", (max(a, b) + 0.05) / (min(a, b) + 0.05)))
            }
        }
    }

    // MARK: Mount / capture helpers

    private func mount(model: NativeChatModel, size: CGSize, titled: Bool = false, previews: ChatArtifactPreviews? = nil,
                       web: (() -> WKWebView)? = nil, network: ChatNetworkStatus? = nil) async throws -> OffscreenTestWindow {
        let cards = previews ?? ChatArtifactPreviews(permitsLoading: false)
        return try await mount(NativeChatView(model: model, embedded: true, previews: cards, makeLinkWebView: web,
                                              network: network ?? ChatNetworkStatus(monitor: false)), size: size, titled: titled)
    }

    private func mount<V: View>(_ view: V, size: CGSize, titled: Bool = false) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
            styleMask: titled ? [.titled, .closable, .resizable] : [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: view
            .defaultAppStorage(UISnapshotMode.defaults)
            .environment(\.colorScheme, dark ? .dark : .light)
            .transaction { $0.disablesAnimations = true }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DesignTokens.surface))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.orderFront(nil)
        try await settle(window)
        try await settle(window)
        XCTAssertFalse(window.isOnAnyScreen)
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
        try await SafeSleep.sleep(.milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }

    private func waitFor(seconds: Double = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline { try await SafeSleep.sleep(.milliseconds(30)) }
    }

    private func capture(_ window: OffscreenTestWindow, _ state: String, _ width: String, axDump: Bool = false) async throws {
        try await settle(window)
        let name = "\(state)-\(width)-\(appearance).png"
        let view = try XCTUnwrap(window.contentView)
        let cached = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: cached)
        let pixels = CGSize(width: cached.pixelsWide, height: cached.pixelsHigh)
        let scale = pixels.width / max(1, view.bounds.width)
        var webPages: [(NSImage, CGRect)] = []
        for web in descendants(view).compactMap({ $0 as? WKWebView }) where !web.isHiddenOrHasHiddenAncestor && web.bounds.width > 2 {
            let rect = web.convert(web.bounds, to: view)
            let y = view.isFlipped ? view.bounds.height - rect.maxY : rect.minY
            if let image = try? await web.takeSnapshot(configuration: nil) {
                webPages.append((image, CGRect(x: rect.minX * scale, y: y * scale, width: rect.width * scale, height: rect.height * scale)))
            } else {
                unrendered.append("\(name): WebKit snapshot unavailable; native chrome only")
            }
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.windowBackgroundColor.setFill()
        NSRect(origin: .zero, size: pixels).fill()
        if let image = cached.cgImage { NSImage(cgImage: image, size: pixels).draw(in: NSRect(origin: .zero, size: pixels)) }
        for (page, rect) in webPages { page.draw(in: rect) }
        NSGraphicsContext.restoreGraphicsState()
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: destination.appendingPathComponent(name), options: .atomic)
        files.append(name)
        if axDump && !dark {
            note(""); note("### \(state) (\(width)) accessibility")
            note("Visible text: " + visibleText(window))
            note("Buttons: " + axButtons(window).joined(separator: " | "))
            let unlabeled = axUnlabeledControls(window)
            note("Controls with no label: " + (unlabeled.isEmpty ? "none" : unlabeled.joined(separator: ", ")))
        }
    }

    private func scrollTranscript(_ window: NSWindow, toTop: Bool) {
        guard let scroll = descendants(window.contentView!).compactMap({ $0 as? NSScrollView })
            .max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }),
              let document = scroll.documentView else { return }
        let maxOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
        let y: CGFloat = toTop ? (document.isFlipped ? 0 : maxOffset) : (document.isFlipped ? maxOffset : 0)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func withAccessibility<T>(_ body: () -> T) -> T {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        return body()
    }

    private func walk(_ object: AnyObject, depth: Int = 0, _ visit: (AnyObject) -> Void) {
        guard depth < 40 else { return }
        visit(object)
        for child in object.accessibilityChildren?() ?? [] { walk(child as AnyObject, depth: depth + 1, visit) }
    }

    private func visibleText(_ window: NSWindow) -> String {
        withAccessibility {
            var parts: [String] = []
            walk(window.contentView!) { object in
                if let label = object.accessibilityLabel?(), !label.isEmpty { parts.append(label) }
                if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
                   let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String, !text.isEmpty { parts.append(text) }
            }
            return parts.joined(separator: " · ").lowercased()
        }
    }

    private func axButtons(_ window: NSWindow) -> [String] {
        withAccessibility {
            var labels: [String] = []
            walk(window.contentView!) { object in
                guard let role = object.accessibilityRole?(), role == .button else { return }
                let enabled = (object.isAccessibilityEnabled?() ?? true) ? "" : " [disabled]"
                labels.append((object.accessibilityLabel?() ?? "") + enabled)
            }
            return labels
        }
    }

    private func axUnlabeledControls(_ window: NSWindow) -> [String] {
        withAccessibility {
            var found: [String] = []
            walk(window.contentView!) { object in
                guard let role = object.accessibilityRole?(), [.button, .textArea, .textField, .link].contains(role) else { return }
                let label = object.accessibilityLabel?() ?? ""
                let title = object.accessibilityTitle?() ?? ""
                if label.isEmpty && title.isEmpty { found.append(role.rawValue) }
            }
            return found
        }
    }

    private func press(containing text: String, in window: NSWindow) -> Bool {
        withAccessibility {
            var pressed = false
            walk(window.contentView!) { object in
                guard !pressed, object.accessibilityRole?() == .button,
                      (object.accessibilityLabel?() ?? "").lowercased().contains(text) else { return }
                pressed = object.accessibilityPerformPress?() == true
            }
            return pressed
        }
    }

    private func responderName(_ window: NSWindow) -> String {
        guard let responder = window.firstResponder else { return "none" }
        if responder === window { return "window (nothing focused)" }
        if let view = responder as? NSView {
            let label = view.accessibilityLabel() ?? ""
            return String(describing: type(of: view)) + (label.isEmpty ? "" : " \"\(label)\"")
        }
        return String(describing: type(of: responder))
    }

    private func note(_ line: String) { log.append(line) }

    private func writeLog() {
        var out = log
        out += ["", "## Files (\(files.count) PNG)"] + files.map { "- \($0)" }
        out += ["", "## Could not render"] + (unrendered.isEmpty ? ["- none"] : Array(Set(unrendered)).sorted().map { "- \($0)" })
        try? out.joined(separator: "\n").write(to: destination.appendingPathComponent("CAPTURE-LOG.md"), atomically: true, encoding: .utf8)
    }

    private func dispose(_ window: OffscreenTestWindow) {
        window.orderOut(nil); window.contentView = nil; window.close()
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
