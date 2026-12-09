import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
private final class PolishTransport: ChatTransport {
    var writes = 0
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes += 1 }
    func interrupt() throws {}
    func stop() { continuation?.finish() }
}

/// Records instead of posting: no test ever reaches the real notification centre.
@MainActor
private final class RecordingPoster: ChatNotificationPosting {
    var grant = true
    var authorizations = 0
    var posts: [(title: String, body: String)] = []
    func authorize() async -> Bool { authorizations += 1; return grant }
    func post(identifier: String, title: String, body: String) { posts.append((title, body)) }
}

@MainActor
final class ChatPolishTests: XCTestCase {
    private func lines(_ objects: [[String: Any]]) throws -> Data {
        var data = Data()
        for object in objects { data.append(try JSONSerialization.data(withJSONObject: object)); data.append(0x0a) }
        return data
    }
    private func reply(_ text: String) -> [String: Any] { ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]] }
    private let done: [String: Any] = ["type": "result", "is_error": false]
    private func makeModel(resolve: @escaping () -> URL? = { URL(fileURLWithPath: "/fixture/claude") }) -> (NativeChatModel, PolishTransport) {
        let transport = PolishTransport()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-polish-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                                    permissions: PermissionCenter(home: home), resolve: resolve)
        return (model, transport)
    }

    // MARK: Follow the stream

    func testFollowStopsWhenTheReaderScrollsUpAndCountsNewMessages() {
        var follow = ChatScrollFollow()
        XCTAssertTrue(follow.isFollowing)
        XCTAssertTrue(follow.entriesAdded([.assistant]), "At the bottom, a new reply scrolls into view")
        follow.scrolled(distanceFromBottom: 600, byReader: true)
        XCTAssertFalse(follow.isFollowing, "Scrolling up stops following")
        XCTAssertFalse(follow.followsGrowth, "A streaming reply no longer drags the reader down")
        XCTAssertFalse(follow.entriesAdded([.assistant, .tool, .artifact]))
        XCTAssertFalse(follow.entriesAdded([.notice]))
        XCTAssertEqual(follow.unseen, 2, "Tool rows and cards ride along with their reply; only messages count")
        XCTAssertEqual(follow.pillTitle, "Jump to latest · 2 new")
        XCTAssertEqual(follow.pillAccessibilityLabel, "Jump to latest message, 2 new messages")
        follow.scrolled(distanceFromBottom: 20, byReader: true)
        XCTAssertTrue(follow.isFollowing, "Back at the bottom, following resumes")
        XCTAssertEqual(follow.unseen, 0)
    }

    func testAProgrammaticJumpThatFallsShortDoesNotStopFollowing() {
        var follow = ChatScrollFollow()
        follow.scrolled(distanceFromBottom: 300, byReader: false)
        XCTAssertTrue(follow.isFollowing, "Lazy rows can land a jump short of the bottom; that is not the reader leaving")
        follow.scrolled(distanceFromBottom: 300, byReader: true)
        XCTAssertFalse(follow.isFollowing)
        follow.scrolled(distanceFromBottom: ChatScrollFollow.threshold, byReader: false)
        XCTAssertTrue(follow.isFollowing, "Any move that reaches the bottom resumes following")
    }

    func testSendingAMessageAlwaysReturnsToTheLatest() {
        var follow = ChatScrollFollow()
        follow.scrolled(distanceFromBottom: 900, byReader: true)
        _ = follow.entriesAdded([.assistant])
        XCTAssertTrue(follow.entriesAdded([.user]))
        XCTAssertTrue(follow.isFollowing)
        XCTAssertEqual(follow.unseen, 0)
        follow.stopFollowing()
        XCTAssertFalse(follow.isFollowing, "⌘↑ leaves the stream until the reader comes back")
        follow.jumpToLatest()
        XCTAssertTrue(follow.isFollowing)
    }

    /// The shell end to end: a long transcript, the reader scrolls up, a reply lands, the pill
    /// shows the count, and pressing it returns to the bottom.
    func testScrolledUpTranscriptShowsJumpToLatestWithCountOffscreen() async throws {
        _ = NSApplication.shared
        let (model, _) = makeModel()
        for index in 1...20 {
            model.draft = "Question \(index)"; model.sendDraft()
            model.receive(try lines([reply("Answer \(index), long enough to take a line or two in the transcript."), done]))
        }
        XCTAssertEqual(model.entries.count, 40)
        let window = try await mount(model, size: CGSize(width: 700, height: 500))
        defer { dispose(window) }
        let scroll = try XCTUnwrap(transcriptScroll(window))
        XCTAssertLessThan(distanceFromBottom(scroll), ChatScrollFollow.threshold + 1, "A long conversation opens at the latest message")
        XCTAssertFalse(axButtons(window).contains { $0.hasPrefix("Jump to latest") })
        scrollToTop(scroll)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await settle(window)
        model.receive(try lines([["type": "stream_event", "event": ["type": "message_start"]], reply("A reply that lands while the reader is up the page.")]))
        model.receive(try lines([["type": "stream_event", "event": ["type": "message_start"]], reply("And a second one.")]))
        try await settle(window)
        XCTAssertGreaterThan(distanceFromBottom(scroll), 200, "The view stays where the reader put it")
        let buttons = axButtons(window)
        XCTAssertTrue(buttons.contains("Jump to latest message, 2 new messages"), buttons.joined(separator: " | "))
        XCTAssertTrue(press("jump to latest", in: window))
        try await settle(window); try await settle(window)
        XCTAssertLessThan(distanceFromBottom(scroll), ChatScrollFollow.threshold + 1)
        XCTAssertFalse(axButtons(window).contains { $0.hasPrefix("Jump to latest") }, "The pill goes once the reader is back")
    }

    // MARK: Notifications

    func testNotifiesOnlyWhenTheAppIsNotFrontmostOrTheChatIsHidden() async {
        let poster = RecordingPoster()
        let defaults = MemoryDefaults.suite("ChatPolishTests.notify." + UUID().uuidString)!
        var active = true
        let notifier = ChatReplyNotifier(poster: poster, defaults: defaults, isAppActive: { active })
        notifier.chatVisible = true
        var posted = await notifier.turnFinished(reply: "Here is the plan.", isError: false)
        XCTAssertFalse(posted, "Frontmost with the chat on screen: the reader sees it already")
        XCTAssertEqual(poster.authorizations, 0, "Permission is asked lazily, only when a notification is needed")
        active = false
        posted = await notifier.turnFinished(reply: "## Plan\n\nHere is the plan.", isError: false)
        XCTAssertTrue(posted)
        XCTAssertEqual(poster.posts.last?.body, "Plan")
        active = true; notifier.chatVisible = false
        posted = await notifier.turnFinished(reply: "Second reply", isError: false)
        XCTAssertTrue(posted, "Frontmost but the chat module hidden still notifies")
        XCTAssertEqual(poster.authorizations, 1, "Permission is asked once")
        posted = await notifier.turnFinished(reply: "Failed reply", isError: true)
        XCTAssertFalse(posted, "An error turn is not a landed reply")
        notifier.enabled = false
        posted = await notifier.turnFinished(reply: "Third reply", isError: false)
        XCTAssertFalse(posted, "The Actions toggle turns notifications off")
        XCTAssertEqual(poster.posts.count, 2)
    }

    func testDeniedPermissionNeverPostsAndIsNotAskedAgain() async {
        let poster = RecordingPoster(); poster.grant = false
        let notifier = ChatReplyNotifier(poster: poster, defaults: MemoryDefaults.suite("ChatPolishTests.deny." + UUID().uuidString)!, isAppActive: { false })
        let first = await notifier.turnFinished(reply: "One", isError: false)
        let second = await notifier.turnFinished(reply: "Two", isError: false)
        XCTAssertFalse(first); XCTAssertFalse(second)
        XCTAssertEqual(poster.authorizations, 1)
        XCTAssertTrue(poster.posts.isEmpty)
    }

    func testTheTestRunnerNeverGetsTheSystemPoster() {
        XCTAssertTrue(ChatReplyNotifier.shared.poster is ChatSilentPoster)
        XCTAssertTrue(ChatReplyNotifier().poster is ChatSilentPoster)
    }

    func testFirstLineSkipsMarkdownAndCodeFences() {
        XCTAssertEqual(ChatReplyNotifier.firstLine("\n\n```swift\nlet a = 1\n```"), "let a = 1")
        XCTAssertEqual(ChatReplyNotifier.firstLine("- **Peas** first\n- beans"), "Peas first")
        XCTAssertEqual(ChatReplyNotifier.firstLine("> quote"), "quote")
        XCTAssertEqual(ChatReplyNotifier.firstLine(String(repeating: "a", count: 200)).count, 140)
        XCTAssertEqual(ChatReplyNotifier.firstLine("   \n"), "")
    }

    /// The model reports the end of a turn to the shell, which hands it to the notifier.
    func testFinishedTurnReachesTheNotifierThroughTheShellOffscreen() async throws {
        _ = NSApplication.shared
        let poster = RecordingPoster()
        let notifier = ChatReplyNotifier(poster: poster, defaults: MemoryDefaults.suite("ChatPolishTests.shell." + UUID().uuidString)!, isAppActive: { false })
        let (model, _) = makeModel()
        let window = try await mount(model, size: CGSize(width: 600, height: 500), notifier: notifier)
        defer { dispose(window) }
        model.draft = "Plan the beds"; model.sendDraft()
        model.receive(try lines([["type": "system", "subtype": "init", "model": "fixture-model-large"], reply("Beds planned.\nMore detail."), done]))
        let deadline = Date().addingTimeInterval(3)
        while poster.posts.isEmpty && Date() < deadline { try await SafeSleep.sleep(.milliseconds(30)) }
        XCTAssertEqual(poster.posts.map(\.body), ["Beds planned."])
        XCTAssertEqual(model.currentModel, "fixture-model-large")
        try await settle(window)
        XCTAssertTrue(visibleText(window).contains("model: claude code · fixture-model-large"), visibleText(window))
        XCTAssertTrue(visibleText(window).contains("plan the beds"), "The header names the conversation by its first message")
    }

    func testVoiceOverHearsHowTheReplyEnded() {
        XCTAssertEqual(ChatAnnouncer.text(isError: false), "Reply finished")
        XCTAssertEqual(ChatAnnouncer.text(isError: true), "Reply ended with an error")
    }

    // MARK: Shortcuts

    func testShortcutTableHasNoDuplicatesAndNoClashWithTheWindow() {
        XCTAssertEqual(ChatShortcuts.clashes(), [])
        XCTAssertEqual(Set(ChatShortcuts.all.map(\.action)).count, ChatShortcuts.all.count)
        XCTAssertEqual(Set(ChatShortcuts.all.map(\.display)).count, ChatShortcuts.all.count)
        // The check itself catches a clash with the layouts and with another chat shortcut.
        let layout = ChatShortcut(action: .focusComposer, title: "Bad", display: "⌘1", key: "1", modifiers: .command)
        XCTAssertFalse(ChatShortcuts.clashes(ChatShortcuts.all + [layout]).isEmpty)
        let twin = ChatShortcut(action: .stop, title: "Twin", display: "⌘L", key: "l", modifiers: .command)
        XCTAssertFalse(ChatShortcuts.clashes(ChatShortcuts.all + [twin]).isEmpty)
        XCTAssertNil(ChatShortcuts.all.first { $0.key == "f" }, "No search shortcut until a history search exists")
    }

    func testShortcutsActOffscreen() async throws {
        _ = NSApplication.shared
        let (model, _) = makeModel()
        model.draft = "Hello"; model.sendDraft()
        model.receive(try lines([reply("First reply"), done]))
        model.draft = "Again"; model.sendDraft()
        model.receive(try lines([reply("The last reply"), done]))
        let window = try await mount(model, size: CGSize(width: 700, height: 500), titled: true)
        defer { dispose(window) }
        window.makeKey()
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer { pasteboard.clearContents(); if let saved { pasteboard.setString(saved, forType: .string) } }
        XCTAssertTrue(window.performKeyEquivalent(with: key(window, 8, "c", [.command, .shift])), "⌘⇧C is handled")
        try await settle(window)
        XCTAssertEqual(pasteboard.string(forType: .string), "The last reply")
        XCTAssertTrue(window.performKeyEquivalent(with: key(window, 45, "n", .command)), "⌘N is handled")
        try await settle(window)
        XCTAssertTrue(model.entries.isEmpty, "⌘N starts a new conversation")
        XCTAssertTrue(window.performKeyEquivalent(with: key(window, 40, "k", .command)))
        try await settle(window)
        let text = visibleText(window)
        for shortcut in ChatShortcuts.all { XCTAssertTrue(text.contains(shortcut.title.lowercased()), "Actions lists \(shortcut.display)") }
    }

    // MARK: States

    func testStarterPromptsStageTextWithoutSendingOffscreen() async throws {
        _ = NSApplication.shared
        let (model, transport) = makeModel()
        let window = try await mount(model, size: CGSize(width: 700, height: 500))
        defer { dispose(window) }
        let text = visibleText(window)
        XCTAssertTrue(text.contains("what can i help with?"), text)
        let prompts = axButtons(window).filter { $0.hasPrefix("Starter prompt: ") }
        XCTAssertEqual(prompts.count, ChatStarterPrompt.all.count)
        XCTAssertTrue(press("starter prompt: make a plan", in: window))
        try await settle(window)
        XCTAssertEqual(model.draft, "Make a step-by-step plan for: ")
        XCTAssertTrue(model.entries.isEmpty, "Nothing is sent")
        XCTAssertFalse(model.busy)
        XCTAssertEqual(transport.writes, 0)
    }

    func testMissingCLIShowsWhatToDoAndKeepsTheMessage() async throws {
        _ = NSApplication.shared
        let (model, transport) = makeModel(resolve: { nil })
        model.draft = "Plan the beds"; model.sendDraft()
        XCTAssertEqual(model.setupProblem, "Install Claude Code in Settings.")
        XCTAssertEqual(model.draft, "Plan the beds", "The message goes back into the box")
        XCTAssertEqual(transport.writes, 0)
        let window = try await mount(model, size: CGSize(width: 700, height: 500))
        defer { dispose(window) }
        let text = visibleText(window)
        XCTAssertTrue(text.contains("the chat can't start yet") && text.contains("install claude code in settings"), text)
        XCTAssertTrue(axButtons(window).contains("Open Settings"))
        XCTAssertTrue(axButtons(window).contains("Try again"))
    }

    func testOfflineBannerFollowsTheNetwork() async throws {
        _ = NSApplication.shared
        let (model, _) = makeModel()
        let network = ChatNetworkStatus(monitor: false)
        let window = try await mount(model, size: CGSize(width: 700, height: 500), network: network)
        defer { dispose(window) }
        XCTAssertFalse(visibleText(window).contains("you're offline"))
        network.online = false
        try await settle(window)
        XCTAssertTrue(visibleText(window).contains("you're offline"), visibleText(window))
    }

    // MARK: Helpers

    private func mount(_ model: NativeChatModel, size: CGSize, titled: Bool = false, notifier: ChatReplyNotifier? = nil,
                       network: ChatNetworkStatus? = nil) async throws -> OffscreenTestWindow {
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size),
                                         styleMask: titled ? [.titled, .closable] : [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let view = NativeChatView(model: model, embedded: true, previews: ChatArtifactPreviews(permitsLoading: false),
                                  notifier: notifier ?? ChatReplyNotifier(poster: RecordingPoster(), isAppActive: { true }),
                                  network: network ?? ChatNetworkStatus(monitor: false))
        let host = NSHostingView(rootView: view.defaultAppStorage(MemoryDefaults.suite("ChatPolishTests.view." + UUID().uuidString)!)
            .transaction { $0.disablesAnimations = true }.frame(maxWidth: .infinity, maxHeight: .infinity))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        window.orderFront(nil)
        try await settle(window); try await settle(window)
        return window
    }
    private func dispose(_ window: OffscreenTestWindow) { window.orderOut(nil); window.contentView = nil; window.close() }
    private func settle(_ window: NSWindow) async throws {
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        try await SafeSleep.sleep(.milliseconds(150))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    private func key(_ window: NSWindow, _ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func transcriptScroll(_ window: NSWindow) -> NSScrollView? {
        descendants(window.contentView!).compactMap { $0 as? NSScrollView }
            .max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }
    }
    private func distanceFromBottom(_ scroll: NSScrollView) -> CGFloat { ChatScrollObserver.Coordinator.distanceFromBottom(scroll) }
    private func scrollToTop(_ scroll: NSScrollView) {
        guard let document = scroll.documentView else { return }
        let maxOffset = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: document.isFlipped ? 0 : maxOffset))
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
                if object.accessibilityRole?() == .button { labels.append(object.accessibilityLabel?() ?? "") }
            }
            return labels
        }
    }
    private func press(_ text: String, in window: NSWindow) -> Bool {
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
}
