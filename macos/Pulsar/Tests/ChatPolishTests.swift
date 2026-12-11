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

// MARK: Tool cards

extension ChatPolishTests {
    private func toolUse(_ id: String, _ name: String, _ input: [String: Any], parent: String? = nil) -> [String: Any] {
        var object: [String: Any] = ["type": "assistant", "message": ["content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
        if let parent { object["parent_tool_use_id"] = parent }
        return object
    }
    private func toolResult(_ id: String, _ text: String, error: Bool = false, parent: String? = nil) -> [String: Any] {
        var object: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": id, "content": text, "is_error": error]]]]
        if let parent { object["parent_tool_use_id"] = parent }
        return object
    }

    func testToolCardWordsSayWhatEachToolDoes() {
        let cases: [(String, [String: Any], String, String)] = [
            ("Bash", ["command": "cd macos/Pulsar && bash scripts/build.sh --release"], "Running build.sh", "terminal"),
            ("Bash", ["command": "swift test --filter ChatPolishTests"], "Running swift test", "terminal"),
            ("Bash", ["command": "uv run scripts/esp_build.py spec.json"], "Running esp_build.py", "terminal"),
            ("Read", ["file_path": "/repo/Sources/LiveMap/AgentMapStore.swift"], "Reading AgentMapStore.swift", "doc.text"),
            ("Edit", ["file_path": "/repo/Sources/Chat/NativeChatModel.swift"], "Editing NativeChatModel.swift", "pencil"),
            ("Write", ["file_path": "/repo/notes.txt"], "Writing notes.txt", "square.and.pencil"),
            ("Grep", ["pattern": "foo"], "Searching for “foo”", "magnifyingglass"),
            ("Glob", ["pattern": "**/*.swift"], "Finding files matching **/*.swift", "folder"),
            ("WebFetch", ["url": "https://example.com/a"], "Reading example.com", "globe"),
            ("WebSearch", ["query": "swiftui timeline"], "Searching the web for “swiftui timeline”", "safari"),
            ("Task", ["prompt": "Look", "description": ""], "Starting a helper agent", "person.2"),
            ("mcp__server__do_thing", [:], "Using Server", "puzzlepiece.extension"),
            ("Mystery", [:], "Using Mystery", "wrench.and.screwdriver"),
        ]
        for (name, input, action, symbol) in cases {
            XCTAssertEqual(ChatToolActivity.describe(name: name, input: input), action, name)
            XCTAssertEqual(ChatToolActivity.symbol(for: name), symbol, name)
        }
        XCTAssertEqual(ChatToolActivity.target(name: "Read", input: ["file_path": "/repo/macos/Pulsar/Sources/Chat/ChatToolCard.swift"]), "…/Sources/Chat/ChatToolCard.swift")
        XCTAssertEqual(ChatToolActivity.target(name: "Bash", input: ["command": "make test\nmake lint"]), "make test", "Only the first line of a command")
        let masked = ChatToolActivity.target(name: "Bash", input: ["command": "API_KEY=fixture-secret curl -H 'Authorization: Bearer abc.def' https://user:pw@host/x --token t0k"]) ?? ""
        for secret in ["fixture-secret", "abc.def", "user:pw", "t0k"] { XCTAssertFalse(masked.contains(secret), masked) }
        XCTAssertTrue(masked.contains("curl"), masked)
        XCTAssertLessThanOrEqual(ChatToolActivity.target(name: "Bash", input: ["command": String(repeating: "x", count: 500)])?.count ?? 0, 160)
    }

    func testToolCardGoesFromRunningToDoneOrFailedWithItsDuration() throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        defer { ChatToolClock.now = { Date() } }
        let (model, _) = makeModel()
        model.draft = "Check it"; model.sendDraft()
        ChatToolClock.now = { start }
        model.receive(try lines([toolUse("r1", "Read", ["file_path": "/a/b/c/d.swift"]), toolUse("b1", "Bash", ["command": "swift test"])]))
        var read = ChatToolStep(entry: try XCTUnwrap(model.entries.first { $0.id == "r1" }))
        XCTAssertEqual(read.state, .running); XCTAssertNil(read.duration); XCTAssertEqual(read.stateLine, "Running")
        XCTAssertEqual(read.accessibilityLabel, "Reading d.swift, running")
        ChatToolClock.now = { start.addingTimeInterval(2.5) }
        model.receive(try lines([toolResult("r1", "line one\nline two")]))
        ChatToolClock.now = { start.addingTimeInterval(75) }
        model.receive(try lines([toolResult("b1", "error: 1 test failed", error: true)]))
        read = ChatToolStep(entry: try XCTUnwrap(model.entries.first { $0.id == "r1" }))
        XCTAssertEqual(read.state, .done); XCTAssertEqual(read.duration ?? 0, 2.5, accuracy: 0.001)
        XCTAssertEqual(read.stateLine, "Done · 2.5s"); XCTAssertEqual(read.output, "line one\nline two")
        XCTAssertEqual(read.accessibilityLabel, "Reading d.swift, done in 2.5 seconds")
        let bash = ChatToolStep(entry: try XCTUnwrap(model.entries.first { $0.id == "b1" }))
        XCTAssertEqual(bash.state, .failed); XCTAssertEqual(bash.stateLine, "Failed · 1m 15s")
        XCTAssertEqual(bash.accessibilityLabel, "Running swift test, failed after 1 minutes 15 seconds")
        XCTAssertEqual(model.entries.first { $0.id == "b1" }?.text, "Bash · failed", "Saved history keeps its wording")

        // A call that never reported back once the turn ended reads as stopped, not running.
        model.receive(try lines([toolUse("g1", "Grep", ["pattern": "x"])]))
        XCTAssertEqual(ChatToolStep(entry: try XCTUnwrap(model.entries.first { $0.id == "g1" }), active: false).state, .stopped)
        // A reopened conversation has no times: the state and output come from the saved row.
        let saved = ChatToolStep(entry: ChatEntry(id: "s", kind: .tool, text: "Read · done", detail: "{\"file_path\":\"/x/notes.md\"}\nhello"))
        XCTAssertEqual(saved.state, .done); XCTAssertEqual(saved.name, "Read"); XCTAssertEqual(saved.output, "hello")
        XCTAssertEqual(saved.action, "Reading notes.md")
    }

    func testSubAgentCardFollowsItsOwnToolCallsByParentToolUseID() throws {
        let (model, _) = makeModel()
        model.draft = "Check the map"; model.sendDraft()
        model.receive(try lines([toolUse("task", "Task", ["description": "Nova: check the map labels", "subagent_type": "general-purpose", "prompt": "Check labels"])]))
        func agent() throws -> ChatToolAgent {
            let call = try XCTUnwrap(model.entries.first { $0.id == "task" })
            return ChatToolAgent(call: ChatToolStep(entry: call), children: model.entries.filter { $0.parentToolUseID == "task" }, active: model.busy)
        }
        var helper = try agent()
        XCTAssertEqual(helper.category, "nova", "A brief that names its agent gets that face")
        XCTAssertEqual(helper.task, "Check the map labels"); XCTAssertEqual(helper.kind, "general-purpose")
        XCTAssertNotNil(SharedFaceImageCache.shared.image(named: DroneRegistry.speaker(for: helper.category).portraitAsset))
        XCTAssertNil(helper.current)

        model.receive(try lines([toolUse("g", "Grep", ["pattern": "portraitAsset"], parent: "task")]))
        helper = try agent()
        XCTAssertEqual(helper.current?.action, "Searching for “portraitAsset”"); XCTAssertEqual(helper.current?.state, .running)
        model.receive(try lines([toolResult("g", "LiveMapView.swift:79", parent: "task"),
                                 ["type": "assistant", "parent_tool_use_id": "task", "message": ["content": [["type": "text", "text": "Found it, reading on."]]]],
                                 toolUse("r", "Read", ["file_path": "/repo/Sources/CommandCentre/LiveMapView.swift"], parent: "task")]))
        helper = try agent()
        XCTAssertEqual(helper.current?.action, "Reading LiveMapView.swift", "The current step moves on as the agent's calls arrive")
        XCTAssertEqual(helper.steps.count, 2); XCTAssertEqual(helper.finishedCount, 1)
        XCTAssertFalse(model.entries.contains { $0.kind == .assistant && $0.text.contains("Found it") }, "The helper's own words are not the reply")
        XCTAssertEqual(model.entries.first { $0.id == "r" }?.parentToolUseID, "task")
        XCTAssertNil(model.entries.first { $0.id == "task" }?.parentToolUseID)

        model.receive(try lines([toolResult("r", "file text", parent: "task"), toolResult("task", "All labels match.")]))
        let call = ChatToolStep(entry: try XCTUnwrap(model.entries.first { $0.id == "task" }))
        XCTAssertEqual(call.state, .done); XCTAssertEqual(call.output, "All labels match.")
        XCTAssertEqual(try agent().finishedCount, 2)
    }

    func testToolOutputIsCappedWithShowMore() {
        let long = (1...40).map { "line \($0)" }.joined(separator: "\n")
        let collapsed = ChatToolStep.capped(long, showAll: false)
        XCTAssertTrue(collapsed.truncated)
        XCTAssertEqual(collapsed.text.split(separator: "\n").count, ChatToolStep.collapsedLines)
        XCTAssertTrue(collapsed.text.hasPrefix("line 1\n"))
        let tail = ChatToolStep.capped(long, showAll: false, tail: true)
        XCTAssertTrue(tail.text.hasSuffix("line 40"), "A failed step shows where it failed: the end")
        XCTAssertTrue(tail.text.hasPrefix("…\n"))
        XCTAssertEqual(ChatToolStep.capped(long, showAll: true).text, long)
        XCTAssertFalse(ChatToolStep.capped("short", showAll: false).truncated)
        let wide = String(repeating: "x", count: 5_000)
        XCTAssertEqual(ChatToolStep.capped(wide, showAll: false).text.count, ChatToolStep.collapsedCharacters)
        let huge = String(repeating: "y", count: 50_000)
        let all = ChatToolStep.capped(huge, showAll: true)
        XCTAssertTrue(all.truncated); XCTAssertLessThan(all.text.count, 20_010)
    }
}
