import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// A fake CLI: records every start and write, never starts a process.
@MainActor
private final class ComposerFakeTransport: ChatTransport {
    var starts: [[String]] = []
    var writes: [[String: Any]] = []
    var interrupts = 0
    var stops = 0
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        starts.append(arguments)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]) }
    func interrupt() throws { interrupts += 1 }
    func stop() { stops += 1; continuation?.finish() }
}

@MainActor
private enum ComposerFixture {
    static func home(_ test: XCTestCase) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chat-composer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    static func model(_ transport: ComposerFakeTransport, home: URL) -> NativeChatModel {
        NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                        permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
    }
    static func png() -> Data {
        let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
        return rep.representation(using: .png, properties: [:])!
    }
    static func key(_ code: UInt16, shift: Bool = false) -> NSEvent {
        let text = code == 53 ? "\u{1b}" : "\r"
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0,
                                windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                                isARepeat: false, keyCode: code)!
    }
    static func text(_ wire: [String: Any]) -> String {
        let content = (wire["message"] as? [String: Any])?["content"]
        if let text = content as? String { return text }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    static let done: [String: Any] = ["type": "result", "is_error": false]
    static func line(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) + Data([0x0a]) }
}

@MainActor
final class ChatComposerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ChatComposerDrafts.defaults = UserDefaults(suiteName: "chat-composer-tests-" + UUID().uuidString)!
    }

    // MARK: Item 1, growth and keys

    func testHeightGrowsFromOneLineToFortyPercentThenScrolls() {
        XCTAssertEqual(ChatComposerTextView.clampedHeight(content: 10, available: 700), ChatComposerTextView.minHeight)
        XCTAssertEqual(ChatComposerTextView.clampedHeight(content: 120, available: 700), 120)
        XCTAssertEqual(ChatComposerTextView.clampedHeight(content: 1_000, available: 700), 280, "40% of 700")
        XCTAssertEqual(ChatComposerTextView.clampedHeight(content: 1_000, available: 40), ChatComposerTextView.minHeight, "never below one line")

        let view = ChatComposerTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        view.font = .systemFont(ofSize: 13); view.textContainerInset = ChatComposerTextView.inset
        view.textContainer?.widthTracksTextView = true
        view.availableHeight = 500
        view.string = ""
        XCTAssertEqual(view.fittingHeight, ChatComposerTextView.minHeight, "empty is one line")
        view.string = "One line"
        XCTAssertEqual(view.fittingHeight, ChatComposerTextView.minHeight)
        view.string = (1...4).map { "Line \($0)" }.joined(separator: "\n")
        let four = view.fittingHeight
        XCTAssertGreaterThan(four, ChatComposerTextView.minHeight + 40, "four lines grow the box")
        view.string = (1...60).map { "Line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(view.fittingHeight, 200, "60 lines stop at 40% of 500 and scroll")
    }

    func testReturnSendsShiftReturnAddsALineEscInterrupts() {
        let view = ChatComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 34))
        var sends = 0, interrupts = 0
        view.send = { sends += 1 }; view.interrupt = { interrupts += 1 }
        view.string = "Hello"; view.setSelectedRange(NSRange(location: 5, length: 0))
        view.keyDown(with: ComposerFixture.key(36))
        XCTAssertEqual(sends, 1); XCTAssertEqual(view.string, "Hello")
        view.keyDown(with: ComposerFixture.key(36, shift: true))
        XCTAssertEqual(sends, 1, "Shift-Return never sends"); XCTAssertEqual(view.string, "Hello\n")
        view.keyDown(with: ComposerFixture.key(76))
        XCTAssertEqual(sends, 2, "keypad Enter sends too")
        view.keyDown(with: ComposerFixture.key(53))
        XCTAssertEqual(interrupts, 1)

        // An open menu takes Return and Esc first.
        var menu: [ChatComposerMenuKey] = []
        view.menuKey = { menu.append($0); return true }
        view.keyDown(with: ComposerFixture.key(36)); view.keyDown(with: ComposerFixture.key(53))
        XCTAssertEqual(menu, [.choose, .close]); XCTAssertEqual(sends, 2); XCTAssertEqual(interrupts, 1)
        XCTAssertNil(ChatComposerTextView.menuKeyFor(36, flags: .shift), "Shift-Return stays a new line with the menu open")
        XCTAssertEqual(ChatComposerTextView.menuKeyFor(126, flags: []), .up)
        XCTAssertEqual(ChatComposerTextView.menuKeyFor(125, flags: []), .down)
    }

    // MARK: Item 2, Send and Stop

    func testHintSaysWhatKeysDoAndCountsTheQueue() {
        XCTAssertEqual(ChatComposerBar.hint(busy: false, queued: 0, hasContent: false, status: "Ready", failed: false),
                       "Return to send · Shift-Return for a new line · / for commands")
        XCTAssertEqual(ChatComposerBar.hint(busy: true, queued: 2, hasContent: true, status: "Working", failed: false),
                       "Replying · Esc or Stop to end it · Return to queue · 2 queued")
        XCTAssertEqual(ChatComposerBar.hint(busy: false, queued: 0, hasContent: false, status: "Ready", failed: false, optionsPending: true),
                       "Model or effort changed · applies from your next message")
    }

    func testSendBecomesStopWhileReplyingAndBackAfter() async throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        let (window, host) = try await mountBar(model)
        defer { window.orderOut(nil); window.close() }
        var labels = accessibleLabels(host)
        XCTAssertTrue(labels.contains("Send message"), labels.joined(separator: ", "))
        XCTAssertFalse(labels.contains("Stop reply"))
        XCTAssertFalse(labels.contains("Interrupt"), "no duplicate Interrupt button in the composer")

        model.draft = "First question"; model.sendDraft()
        XCTAssertTrue(model.busy)
        try await settle(host)
        labels = accessibleLabels(host)
        XCTAssertTrue(labels.contains("Stop reply"), labels.joined(separator: ", "))
        XCTAssertFalse(labels.contains("Send message"))

        model.draft = "Second question"; model.sendDraft()
        XCTAssertEqual(model.queued, ["Second question"], "typing while busy queues")
        XCTAssertEqual(transport.writes.count, 1)

        model.receive(try ComposerFixture.line(ComposerFixture.done))
        try await settle(host)
        XCTAssertEqual(transport.writes.count, 2, "the queued message goes when the reply ends")
        model.receive(try ComposerFixture.line(ComposerFixture.done))
        try await settle(host)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(accessibleLabels(host).contains("Send message"))
    }

    // MARK: Item 3, model and effort

    func testClaudeCodeCapabilitiesOfferTheCLIAliasesAndEfforts() {
        let caps = ChatProviderCapabilities.claudeCodeCLI
        XCTAssertEqual(caps.models.map(\.id), ["opus", "sonnet", "haiku"])
        XCTAssertEqual(caps.efforts, ["low", "medium", "high", "xhigh", "max"])
        XCTAssertTrue(caps.acceptsImages); XCTAssertTrue(caps.acceptsFiles)
        XCTAssertEqual(ChatModelPickerText.button(ChatLaunchOptions(), caps), "Default model")
        XCTAssertEqual(ChatModelPickerText.button(ChatLaunchOptions(model: "sonnet", effort: "xhigh"), caps), "Sonnet · Extra high")
        // Another provider's ids show as given; nothing in the picker knows which provider it is.
        let other = ChatProviderCapabilities(models: [ChatModelOption(id: "model-a", label: "Model A")])
        XCTAssertEqual(ChatModelPickerText.button(ChatLaunchOptions(model: "model-a", effort: "high"), other), "Model A")
    }

    func testPickerWritesLaunchOptionsAndTheNextSendRestartsWithThemResumingTheSession() async throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        model.chooseModel("sonnet"); model.chooseEffort("high")
        XCTAssertEqual(model.launchOptions.model, "sonnet"); XCTAssertEqual(model.launchOptions.effort, "high")
        XCTAssertFalse(model.launchOptionsPending, "nothing running yet")
        model.draft = "Hello"; model.sendDraft()
        XCTAssertEqual(transport.starts.count, 1)
        XCTAssertTrue(flag("--model", "sonnet", in: transport.starts[0]), transport.starts[0].joined(separator: " "))
        XCTAssertTrue(flag("--effort", "high", in: transport.starts[0]))
        transport.continuation?.yield(.session("fixture-session"))
        try await SafeSleep.sleep(.milliseconds(50))
        model.receive(try ComposerFixture.line(ComposerFixture.done))
        XCTAssertFalse(model.busy)

        // Same options: the running process is reused.
        model.draft = "Again"; model.sendDraft()
        XCTAssertEqual(transport.starts.count, 1)
        model.receive(try ComposerFixture.line(ComposerFixture.done))

        model.chooseModel("opus")
        XCTAssertTrue(model.launchOptionsPending)
        model.draft = "Now with the other model"; model.sendDraft()
        XCTAssertEqual(transport.stops, 1, "the old process stops")
        XCTAssertEqual(transport.starts.count, 2, "and a new one starts with the new flags")
        XCTAssertTrue(flag("--model", "opus", in: transport.starts[1]), transport.starts[1].joined(separator: " "))
        XCTAssertTrue(flag("--resume", "fixture-session", in: transport.starts[1]), "the conversation continues")
        XCTAssertFalse(model.launchOptionsPending)
        XCTAssertEqual(ComposerFixture.text(transport.writes.last ?? [:]), "Now with the other model")
    }

    // MARK: Item 4, files

    func testFilesAreCopiedIntoTheChatFolderAndSentAsAPath() async throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        let csv = home.appendingPathComponent("Quarter numbers.csv"); try Data("region,total\nnorth,12\n".utf8).write(to: csv)
        let png = home.appendingPathComponent("shot.dat"); try ComposerFixture.png().write(to: png)
        let folder = home.appendingPathComponent("a folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        model.attachFiles([csv, png, folder])
        XCTAssertEqual(model.pendingFiles.map(\.name), ["Quarter numbers.csv"])
        XCTAssertEqual(model.pendingImages.count, 1, "an image goes the image route, whatever its name")
        XCTAssertEqual(model.attachmentNotice, "a folder is a folder. Attach the files inside it instead.")
        XCTAssertEqual(model.pendingFiles.first?.detail, "CSV · 22 bytes")
        model.attachFiles([csv])
        XCTAssertEqual(model.pendingFiles.count, 1, "the same file twice is one chip")

        model.draft = "Compare these"; model.sendDraft()
        XCTAssertTrue(model.pendingFiles.isEmpty); XCTAssertTrue(model.pendingImages.isEmpty)
        let sent = ComposerFixture.text(try XCTUnwrap(transport.writes.last))
        let lines = sent.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Compare these")
        let attachments = model.attachmentsFolder
        let saved = try FileManager.default.contentsOfDirectory(at: attachments, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        let copy = try XCTUnwrap(saved.first)
        XCTAssertTrue(copy.lastPathComponent.hasSuffix("-Quarter-numbers.csv"), copy.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: csv))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: attachments.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(lines.last, "[Attached file: Quarter numbers.csv, 22 bytes. Read it at \(attachments.appendingPathComponent(copy.lastPathComponent).path)]")
        XCTAssertTrue(attachments.path.hasPrefix(home.path), "the copy stays in the chat's own folder")
    }

    func testFileLimitsAreSaidPlainly() throws {
        let home = try ComposerFixture.home(self)
        let model = ComposerFixture.model(ComposerFakeTransport(), home: home)
        let big = home.appendingPathComponent("huge.log")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big); try handle.truncate(atOffset: UInt64(ChatAttachFiles.maxBytes + 1)); try handle.close()
        model.attachFiles([big])
        XCTAssertTrue(model.pendingFiles.isEmpty)
        XCTAssertEqual(model.attachmentNotice, "huge.log is larger than \(ChatAttachFiles.maxBytesLabel), the limit for a file in this chat.")

        let files = try (0...ChatAttachFiles.maxFiles).map { index -> URL in
            let url = home.appendingPathComponent("note-\(index).txt"); try Data("note \(index)".utf8).write(to: url); return url
        }
        model.attachFiles(files)
        XCTAssertEqual(model.pendingFiles.count, ChatAttachFiles.maxFiles)
        XCTAssertEqual(model.attachmentNotice, "At most \(ChatAttachFiles.maxFiles) files per message. Send these, then attach the rest.")
        model.removeFile(model.pendingFiles[0].id)
        XCTAssertEqual(model.pendingFiles.count, ChatAttachFiles.maxFiles - 1); XCTAssertNil(model.attachmentNotice)

        let noFiles = ComposerFixture.model(ComposerFakeTransport(), home: home)
        noFiles.capabilities = ChatProviderCapabilities(imageTypes: ChatImageAttach.accepted)
        noFiles.attachFiles([files[0]])
        XCTAssertTrue(noFiles.pendingFiles.isEmpty)
        XCTAssertEqual(noFiles.attachmentNotice, "This chat can’t take files.")
        XCTAssertFalse(ChatAttachFiles.safeName("../../etc/passwd").contains("/"), "no path separators survive")
        XCTAssertFalse(ChatAttachFiles.safeName("../x").hasPrefix("."), "no leading dot")
        XCTAssertEqual(ChatAttachFiles.safeName(""), "file")
        XCTAssertLessThanOrEqual(ChatAttachFiles.safeName(String(repeating: "a", count: 300) + ".xlsx").count, 80)
        XCTAssertTrue(ChatAttachFiles.safeName(String(repeating: "a", count: 300) + ".xlsx").hasSuffix(".xlsx"))
    }

    // MARK: Item 5, slash commands

    func testSlashMenuFiltersAndHidesWhatTheProviderCannotDo() {
        let caps = ChatProviderCapabilities.claudeCodeCLI
        XCTAssertEqual(ChatSlashCommand.matches("/", in: caps).map(\.name), ["/new", "/model", "/effort", "/clear", "/help"])
        XCTAssertEqual(ChatSlashCommand.matches("/m", in: caps).map(\.name), ["/model"])
        XCTAssertEqual(ChatSlashCommand.matches("/E", in: caps).map(\.name), ["/effort"])
        XCTAssertEqual(ChatSlashCommand.matches("/zzz", in: caps).map(\.name), [])
        XCTAssertTrue(ChatSlashCommand.matches("/usr/local is full", in: caps).isEmpty, "a path is ordinary text")
        XCTAssertTrue(ChatSlashCommand.matches("/new please", in: caps).isEmpty)
        XCTAssertTrue(ChatSlashCommand.matches("hello /new", in: caps).isEmpty)
        let plain = ChatProviderCapabilities()
        XCTAssertEqual(ChatSlashCommand.matches("/", in: plain).map(\.name), ["/new", "/clear", "/help"])
    }

    func testSlashCommandsActOnTheModelAndNeverSendText() async throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        model.draft = "/clear"; ChatComposerBar.perform(.clear, on: model)
        XCTAssertEqual(model.draft, "")
        model.draft = "Hi"; model.sendDraft(); model.receive(try ComposerFixture.line(ComposerFixture.done))
        XCTAssertFalse(model.entries.isEmpty)
        model.draft = "/new"; ChatComposerBar.perform(.newConversation, on: model)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertEqual(transport.writes.count, 1, "commands are done by the app, never sent")

        // Typed in the real view: "/m" + Return opens the picker, Esc closes it.
        let (window, host) = try await mountBar(model)
        defer { window.orderOut(nil); window.close() }
        model.draft = "/m"
        try await settle(host)
        XCTAssertTrue(accessibleLabels(host).contains("Commands"))
        let text = try XCTUnwrap(descendants(host).compactMap { $0 as? ChatComposerTextView }.first)
        text.keyDown(with: ComposerFixture.key(36))
        try await settle(host)
        let open = accessibleLabels(host)
        XCTAssertEqual(model.draft, "")
        XCTAssertTrue(open.contains("Effort: High"), open.joined(separator: ", "))
        text.keyDown(with: ComposerFixture.key(53))
        try await settle(host)
        XCTAssertFalse(accessibleLabels(host).contains("Effort: High"))
        XCTAssertEqual(transport.interrupts, 0, "Esc closed the panel, it did not interrupt")
    }

    // MARK: Item 6, drafts

    func testDraftsAreSavedAndRestored() {
        XCTAssertNil(ChatComposerDrafts.restore())
        ChatComposerDrafts.save("Half a thought")
        XCTAssertEqual(ChatComposerDrafts.restore(), "Half a thought")
        ChatComposerDrafts.save(String(repeating: "x", count: ChatComposerDrafts.maxCharacters + 10))
        XCTAssertEqual(ChatComposerDrafts.restore()?.count, ChatComposerDrafts.maxCharacters)
        ChatComposerDrafts.save("")
        XCTAssertNil(ChatComposerDrafts.restore())
        // A test model never writes the shared draft.
        let model = NativeChatModel(transport: ComposerFakeTransport(), resolve: { nil })
        model.draft = "Not saved"
        XCTAssertNil(ChatComposerDrafts.restore())
    }

    // MARK: Item 7, accessibility

    func testEveryControlHasALabel() async throws {
        let home = try ComposerFixture.home(self)
        let model = ComposerFixture.model(ComposerFakeTransport(), home: home)
        let csv = home.appendingPathComponent("notes.csv"); try Data("a,b".utf8).write(to: csv)
        model.attachFiles([csv])
        let (window, host) = try await mountBar(model)
        defer { window.orderOut(nil); window.close() }
        let labels = accessibleLabels(host)
        for label in ["Message", "Attach files", "Model and effort", "Send message", "Remove notes.csv", "1 file attached"] {
            XCTAssertTrue(labels.contains(label), "\(label) missing from \(labels)")
        }
        XCTAssertTrue(labels.contains { $0.hasPrefix("notes.csv, CSV") }, labels.joined(separator: ", "))
    }

    // MARK: Helpers

    private func flag(_ name: String, _ value: String, in args: [String]) -> Bool {
        guard let index = args.firstIndex(of: name), index + 1 < args.count else { return false }
        return args[index + 1] == value
    }

    private func mountBar(_ model: NativeChatModel) async throws -> (OffscreenTestWindow, NSView) {
        _ = NSApplication.shared
        // SwiftUI builds its accessibility tree only for an assistive client.
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        addTeardownBlock { @MainActor in NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 520), styleMask: [.borderless],
                                         backing: .buffered, defer: false)
        let host = NSHostingView(rootView: VStack { Spacer(); ChatComposerBar(model: model, visible: true, closeLink: {}, pickImages: {}) }
            .transaction { $0.disablesAnimations = true }
            .frame(width: 600, height: 520).background(DesignTokens.surface))
        window.contentView = host
        window.orderFront(nil)
        try await settle(host)
        return (window, host)
    }
    private func settle(_ host: NSView) async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(50))
        }
    }
    private func accessible(_ value: AnyObject, depth: Int = 0) -> [AnyObject] {
        guard depth < 40 else { return [] }
        return [value] + (value.accessibilityChildren?() ?? []).flatMap { accessible($0 as AnyObject, depth: depth + 1) }
    }
    private func accessibleLabels(_ host: NSView) -> [String] {
        accessible(host).compactMap { $0.accessibilityLabel?() }.filter { !$0.isEmpty }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}

// MARK: AskUserQuestion

extension ChatComposerTests {
    private func askLines() throws -> [Data] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/ask-user-question.jsonl")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { Data(($0 + "\n").utf8) }
    }

    func testQuestionSetParsesTheToolInputAndEncodesAnswersTheWayTheCLIReadsThem() throws {
        let input: [String: Any] = ["questions": [["question": "Pick one?", "header": "One", "multiSelect": false,
                                                   "options": [["label": "A", "description": "First"], ["label": "B", "description": ""]]]]]
        let set = try XCTUnwrap(ChatQuestionSet(input: input, toolUseID: "t1"))
        XCTAssertEqual(set.questions.map(\.question), ["Pick one?"])
        XCTAssertEqual(set.questions[0].options.map(\.label), ["A", "B"])
        XCTAssertEqual(set.questions[0].options[0].detail, "First")
        // Multi-select labels are joined with ", " (the CLI schema: "multi-select answers are comma-separated").
        XCTAssertEqual(ChatQuestionSet.answer(selected: ["AU", "NZ"], typed: ""), "AU, NZ")
        XCTAssertEqual(ChatQuestionSet.answer(selected: ["A"], typed: "  Something else "), "Something else", "typed text wins")
        XCTAssertEqual(ChatQuestionSet.answer(selected: [], typed: " "), "")
        let updated = set.updatedInput(["Pick one?": "A"])
        XCTAssertEqual(updated["answers"] as? [String: String], ["Pick one?": "A"])
        XCTAssertEqual((updated["questions"] as? [[String: Any]])?.count, 1, "the questions go back unchanged")
        XCTAssertNil(ChatQuestionSet(input: ["questions": []]))
        XCTAssertNil(ChatQuestionSet(input: "not a dictionary"))
    }

    func testAStdioQuestionIsAnsweredInChatWithAnswersInUpdatedInputAndNoPermissionCard() throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), permissions = PermissionCenter(home: home)
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home), permissions: permissions,
                                    resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "Draft the launch email"; model.sendDraft()
        for line in try askLines() { model.receive(line) }
        let question = try XCTUnwrap(model.question)
        XCTAssertEqual(question.toolUseID, "toolu_ask_1")
        XCTAssertEqual(question.route, .control(requestID: "req_ask_1"))
        XCTAssertEqual(question.questions.map(\.header), ["Plan", "Markets"])
        XCTAssertTrue(question.questions[1].multiSelect)
        XCTAssertTrue(permissions.pending.isEmpty, "the question is the card; no Allow/Deny card")
        XCTAssertTrue(model.questionAnswerable)

        model.answerQuestion(["Which plan should the email feature?": "Complete"])
        XCTAssertNotNil(model.question, "every question needs an answer")
        let writes = transport.writes.count
        model.answerQuestion(["Which plan should the email feature?": "Complete", "Which markets should it go to?": "AU, NZ"])
        XCTAssertNil(model.question)
        XCTAssertEqual(transport.writes.count, writes + 1)
        let reply = try XCTUnwrap(transport.writes.last)
        XCTAssertEqual(reply["type"] as? String, "control_response")
        let response = try XCTUnwrap(reply["response"] as? [String: Any])
        XCTAssertEqual(response["subtype"] as? String, "success")
        XCTAssertEqual(response["request_id"] as? String, "req_ask_1")
        let decision = try XCTUnwrap(response["response"] as? [String: Any])
        XCTAssertEqual(decision["behavior"] as? String, "allow")
        let updated = try XCTUnwrap(decision["updatedInput"] as? [String: Any])
        XCTAssertEqual(updated["answers"] as? [String: String],
                       ["Which plan should the email feature?": "Complete", "Which markets should it go to?": "AU, NZ"])
        XCTAssertEqual((updated["questions"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(model.entries.last?.kind, .notice)
        XCTAssertEqual(model.entries.last?.text, "You answered: Complete · AU, NZ")
    }

    func testACancelledOrFinishedQuestionLeavesTheCard() throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        model.draft = "Go"; model.sendDraft()
        for line in try askLines() { model.receive(line) }
        XCTAssertNotNil(model.question)
        model.receive(try ComposerFixture.line(["type": "control_cancel_request", "request_id": "req_ask_1"]))
        XCTAssertNil(model.question, "the CLI withdrew the request")

        for line in try askLines().dropFirst() { model.receive(line) }
        XCTAssertNotNil(model.question)
        model.receive(try ComposerFixture.line(["type": "user", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "toolu_ask_1", "content": "User has answered your questions"]]]]))
        XCTAssertNil(model.question, "answered elsewhere: the tool result closes the card")

        for line in try askLines().dropFirst() { model.receive(line) }
        model.newConversation()
        XCTAssertNil(model.question)
    }

    func testTheHelperRouteDeclinesTheCallAndSendsTheAnswersAsTheNextMessage() async throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), permissions = PermissionCenter(home: home)
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home), permissions: permissions,
                                    resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.draft = "Draft the launch email"; model.sendDraft()
        // The default route: the tool call reaches the chat, the permission request goes to the helper.
        for line in try askLines().prefix(2) { model.receive(line) }
        let question = try XCTUnwrap(model.question)
        XCTAssertEqual(question.route, .pending)
        XCTAssertTrue(model.questionAnswerable)
        let body = try JSONSerialization.data(withJSONObject: ["session": "ask-session", "name": "Pulsar", "cwd": home.path,
                                                               "tool_name": "AskUserQuestion", "input": ["questions": []]])
        let helper = Task { await permissions.request(body) }
        for _ in 0..<200 where permissions.pending.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(permissions.pending.count, 1)

        model.answerQuestion(["Which plan should the email feature?": "Essentials", "Which markets should it go to?": "UK"])
        let decision = try JSONSerialization.jsonObject(with: await helper.value) as? [String: Any]
        XCTAssertEqual(decision?["behavior"] as? String, "deny", "the helper can only allow or deny; the answer goes as a message")
        XCTAssertTrue(permissions.pending.isEmpty)
        XCTAssertEqual(model.queued, ["Which plan should the email feature?\nEssentials\n\nWhich markets should it go to?\nUK"])
        XCTAssertNil(model.question)
    }
}
