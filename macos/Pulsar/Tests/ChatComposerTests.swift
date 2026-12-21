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

// MARK: Claude Code's own slash commands

extension ChatComposerTests {
    func testSlashMenuOffersClaudeCodeCommandsAfterTheAppsOwn() {
        let caps = ChatProviderCapabilities.claudeCodeCLI
        let cli = ChatSlashCommand.cli(["compact", "context", "clear", "model", "caveman:caveman", "", "compact", "bad name"],
                                       skills: ["caveman:caveman"])
        XCTAssertEqual(cli.map(\.name), ["/compact", "/context", "/caveman:caveman"], "app-owned, blank, duplicate and spaced names are dropped")
        XCTAssertEqual(cli.map(\.action), [.cli, .cli, .cli])
        XCTAssertEqual(cli.last?.detail, "Skill")
        XCTAssertEqual(ChatSlashCommand.matches("/", in: caps, cli: cli).map(\.name),
                       ["/new", "/model", "/effort", "/clear", "/help", "/compact", "/context", "/caveman:caveman"])
        XCTAssertEqual(ChatSlashCommand.matches("/co", in: caps, cli: cli).map(\.name), ["/compact", "/context"])
        XCTAssertEqual(ChatSlashCommand.matches("/cav", in: caps, cli: cli).map(\.name), ["/caveman:caveman"], "a plugin skill matches on its own name")
        XCTAssertEqual(ChatSlashCommand.matches("/compact now", in: caps, cli: cli).map(\.name), [], "arguments close the menu")
        let many = ChatSlashCommand.cli((1...40).map { "skill-\($0)" })
        XCTAssertEqual(ChatSlashCommand.matches("/s", in: caps, cli: many).count, ChatSlashCommand.menuLimit)
    }

    func testInitReportsCommandsWithoutTerminalOnlyOnes() throws {
        let home = try ComposerFixture.home(self)
        let model = ComposerFixture.model(ComposerFakeTransport(), home: home)
        XCTAssertEqual(model.cliSlashCommands.map(\.name), ["/compact", "/context", "/usage", "/mcp"], "known commands before the CLI reports")
        model.receive(try ComposerFixture.line(["type": "system", "subtype": "init", "session_id": "s1",
                                               "slash_commands": ["compact", "doctor", "model", "review", "writing-craft"],
                                               "terminal_slash_commands": ["doctor"], "skills": ["writing-craft"]]))
        XCTAssertEqual(model.cliSlashCommands.map(\.name), ["/compact", "/review", "/writing-craft"])
        XCTAssertEqual(model.cliSlashCommands.map(\.detail), ["Summarise to free up context", "Review a pull request", "Skill"])
    }

    func testChoosingAClaudeCodeCommandFillsTheDraftThenSendsItAsTheMessage() throws {
        let home = try ComposerFixture.home(self)
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: home)
        let compact = try XCTUnwrap(model.cliSlashCommands.first { $0.name == "/compact" })
        model.draft = "/comp"
        ChatComposerBar.choose(compact, on: model)
        XCTAssertEqual(model.draft, "/compact ")
        XCTAssertTrue(transport.writes.isEmpty, "choosing only fills the draft")
        model.draft += "keep the decisions"
        model.sendDraft()
        XCTAssertEqual(transport.writes.count, 1)
        let message = try XCTUnwrap(transport.writes.first?["message"] as? [String: Any])
        let content = message["content"] as? String ?? (message["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        XCTAssertTrue(content.hasPrefix("/compact keep the decisions"), content)
    }

    func testTranscriptShowsALocalCommandAndItsOutputThenEndsTheTurn() throws {
        let home = try ComposerFixture.home(self)
        let model = ComposerFixture.model(ComposerFakeTransport(), home: home)
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "c0", "isMeta": true,
                                                         "message": ["role": "user", "content": "<local-command-caveat>Caveat</local-command-caveat>"]]))
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "c1", "message": ["role": "user", "content":
            "<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>sonnet</command-args>"]]))
        XCTAssertTrue(model.busy)
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "c2", "message": ["role": "user", "content":
            "<local-command-stdout>Set model to `sonnet`</local-command-stdout>"]]))
        XCTAssertEqual(model.entries.map(\.kind), [.user, .assistant])
        XCTAssertEqual(model.entries.map(\.text), ["/model sonnet", "Set model to `sonnet`"])
        XCTAssertFalse(model.busy, "a local command has no end_turn record; its output ends the turn")
        // Replays add nothing.
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "c2", "message": ["role": "user", "content":
            "<local-command-stdout>Set model to `sonnet`</local-command-stdout>"]]))
        XCTAssertEqual(model.entries.count, 2)
    }

    func testCompactionIsOneQuietLineAndTheSummaryIsHidden() throws {
        let home = try ComposerFixture.home(self)
        let model = ComposerFixture.model(ComposerFakeTransport(), home: home)
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "k1", "message": ["role": "user", "content":
            "<command-name>/compact</command-name>\n<command-message>compact</command-message>\n<command-args></command-args>"]]))
        XCTAssertTrue(model.busy)
        model.receiveTranscript(try ComposerFixture.line(["type": "system", "subtype": "compact_boundary", "uuid": "k2",
                                                         "content": "Conversation compacted", "compactMetadata": ["trigger": "manual"]]))
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "k3", "isCompactSummary": true,
                                                         "message": ["role": "user", "content": "This session is being continued from a previous conversation…"]]))
        XCTAssertEqual(model.entries.map(\.text), ["/compact", NativeChatModel.compactedNotice])
        XCTAssertEqual(model.entries.last?.kind, .notice)
        XCTAssertFalse(model.busy, "a manual compaction ends the turn")
        // An automatic compaction mid-turn leaves the turn running.
        model.receiveTranscript(try ComposerFixture.line(["type": "user", "uuid": "k4", "message": ["role": "user", "content": "Keep going"]]))
        model.receiveTranscript(try ComposerFixture.line(["type": "system", "subtype": "compact_boundary", "uuid": "k5", "compactMetadata": ["trigger": "auto"]]))
        XCTAssertTrue(model.busy)
        // The stream-json path shows the same line.
        let other = ComposerFixture.model(ComposerFakeTransport(), home: home)
        other.receive(try ComposerFixture.line(["type": "system", "subtype": "compact_boundary", "compact_metadata": ["trigger": "manual"]]))
        XCTAssertEqual(other.entries.map(\.text), [NativeChatModel.compactedNotice])
    }
}

// MARK: - Live Claude Code turns (never in CI)

/// Wraps a real transport and records every line written and every byte read, so a live
/// turn leaves a stream-json fixture behind. Runs only with PULSAR_LIVE_CLAUDE=1.
@MainActor
final class LiveRecordingTransport: ChatTransport {
    let inner: any ChatTransport
    private(set) var writes: [Data] = []
    private(set) var read = Data()
    init(_ inner: any ChatTransport) { self.inner = inner }
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let upstream = try inner.start(executable: executable, arguments: arguments, cwd: cwd)
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        Task { @MainActor [weak self] in
            for await event in upstream {
                if case .bytes(let data) = event { self?.read.append(data) }
                continuation.yield(event)
            }
            continuation.finish()
        }
        return stream
    }
    func write(_ data: Data) throws { writes.append(data); try inner.write(data) }
    func interrupt() throws { try inner.interrupt() }
    func stop() { inner.stop() }
    var lines: [[String: Any]] {
        String(decoding: read, as: UTF8.self).split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }
}

@MainActor
final class ChatLiveClaudeTests: XCTestCase {
    private var live: Bool { ProcessInfo.processInfo.environment["PULSAR_LIVE_CLAUDE"] == "1" }
    private var outDir: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["PULSAR_LIVE_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
    }
    private func liveModel() throws -> (NativeChatModel, LiveRecordingTransport) {
        try XCTSkipUnless(live, "set PULSAR_LIVE_CLAUDE=1 to run a real Claude Code turn")
        let work = outDir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("chat-live-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let transport = LiveRecordingTransport(ChatProcessTransport())
        let claude = ProcessInfo.processInfo.environment["PULSAR_LIVE_CLAUDE_PATH"] ?? "/Users/justinwilliames/.local/bin/claude"
        let model = NativeChatModel(transport: transport, cwd: work, accounts: ClaudeAccounts(home: state),
                                    permissions: PermissionCenter(home: state), conversations: ChatConversationStore(directory: state),
                                    resolve: { URL(fileURLWithPath: claude) })
        model.launchOptions.model = "haiku"; model.launchOptions.permissionRoute = .stdio
        return (model, transport)
    }
    private func waitIdle(_ model: NativeChatModel, seconds: Double) async throws {
        let end = Date().addingTimeInterval(seconds)
        while model.busy && Date() < end { try await SafeSleep.sleep(nanoseconds: 200_000_000) }
    }
    private func redSquare() throws -> ChatImage {
        let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        return try XCTUnwrap(ChatImageAttach.prepare(png))
    }

    /// Captures what the CLI emits after an interrupt control_request mid-tool, then sends the
    /// red square in the same process.
    func testLiveInterruptThenImage() async throws {
        let (model, transport) = try liveModel()
        defer { model.disconnect() }
        model.launchOptions.allowedTools = ["Bash(sleep:*)"]
        model.draft = "Run the shell command `sleep 20` with the Bash tool, then say done."
        model.sendDraft()
        let start = Date()
        while !transport.lines.contains(where: { ($0["type"] as? String) == "assistant" && "\($0)".contains("tool_use") }) && Date().timeIntervalSince(start) < 90 {
            try await SafeSleep.sleep(nanoseconds: 200_000_000)
        }
        try await SafeSleep.sleep(nanoseconds: 2_000_000_000)
        let beforeInterrupt = transport.read.count
        model.interrupt()
        try await waitIdle(model, seconds: 30)
        try await SafeSleep.sleep(nanoseconds: 3_000_000_000)
        try transport.read.write(to: outDir.appendingPathComponent("interrupt-stream.jsonl"))
        try transport.read.suffix(from: beforeInterrupt).write(to: outDir.appendingPathComponent("interrupt-after.jsonl"))
        print("LIVE interrupt status=\(model.status) failed=\(model.failedPrompt ?? "nil") session=\(model.sessionID ?? "nil")")

        let mark = transport.read.count
        model.attach([try redSquare()]); model.draft = "What colour is this image? One word."
        model.sendDraft()
        try await waitIdle(model, seconds: 120)
        try transport.read.suffix(from: mark).write(to: outDir.appendingPathComponent("image-stream.jsonl"))
        let reply = model.entries.last { $0.kind == .assistant }?.text ?? ""
        print("LIVE image reply=\(reply) status=\(model.status)")
    }

    /// One real turn: the red square goes through sendDraft to the real CLI.
    func testLiveImageTurn() async throws {
        let (model, transport) = try liveModel()
        defer { model.disconnect() }
        model.attach([try redSquare()]); model.draft = "What colour is this image? One word."
        model.sendDraft()
        try await waitIdle(model, seconds: 120)
        try transport.read.write(to: outDir.appendingPathComponent("image-only-stream.jsonl"))
        let reply = model.entries.last { $0.kind == .assistant }?.text ?? ""
        let cost = transport.lines.last { $0["type"] as? String == "result" }?["total_cost_usd"]
        print("LIVE image reply=\(reply) cost=\(cost ?? "nil") status=\(model.status)")
        XCTAssertTrue(reply.lowercased().contains("red"), reply)
    }
}

// MARK: - Images, queued messages and interrupt (chat-queue)

@MainActor
final class ChatQueueInterruptTests: XCTestCase {
    private var fixtureLines: [Data] {
        get throws {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/claude-interrupt-stream.jsonl")
            return try Data(contentsOf: url).split(separator: 0x0a).filter { !$0.isEmpty }.map { Data($0) + Data([0x0a]) }
        }
    }
    private func image() throws -> ChatImage { try XCTUnwrap(ChatImageAttach.prepare(ComposerFixture.png())) }
    private func imageData(_ wire: [String: Any]?) -> [String] {
        let blocks = (wire?["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        return blocks.compactMap { ($0["source"] as? [String: Any])?["data"] as? String }
    }
    private func emit(_ transport: ComposerFakeTransport, _ object: [String: Any]) async throws {
        transport.continuation?.yield(.bytes(try ComposerFixture.line(object)))
        try await SafeSleep.sleep(.milliseconds(40))
    }
    private func start(_ test: XCTestCase) throws -> (NativeChatModel, ComposerFakeTransport) {
        let transport = ComposerFakeTransport(), model = ComposerFixture.model(transport, home: try ComposerFixture.home(test))
        return (model, transport)
    }

    func testImageBytesReachTheWireOnFirstSendAndShowInTheBubble() throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        let picture = try image()
        model.attach([picture]); model.draft = "What colour is this?"
        model.sendDraft()
        XCTAssertEqual(transport.writes.count, 1)
        XCTAssertEqual(imageData(transport.writes.first), [picture.data.base64EncodedString()], "the image's own bytes go on the first send")
        XCTAssertEqual(ComposerFixture.text(transport.writes[0]), "What colour is this?")
        XCTAssertEqual(model.entries.last?.images.map(\.id), [picture.id], "the sent bubble shows the image")
        XCTAssertTrue(model.pendingImages.isEmpty)
    }

    func testRetryAfterAFailedWriteSendsTheImageAgain() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        let picture = try image()
        model.attach([picture]); model.draft = "Describe"; model.sendDraft()
        transport.continuation?.yield(.writeFailed)
        try await SafeSleep.sleep(.milliseconds(50))
        XCTAssertEqual(model.failedPrompt, "Describe")
        model.retry()
        XCTAssertEqual(transport.writes.count, 2)
        XCTAssertEqual(imageData(transport.writes.last), [picture.data.base64EncodedString()], "Retry keeps the image")
    }

    func testQueuedMessagesShowInTheThreadAndSendInOrderWithTheirImages() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        model.draft = "First"; model.sendDraft()
        try await emit(transport, ["type": "system", "subtype": "init", "session_id": "s-1"])
        let picture = try image()
        model.attach([picture]); model.draft = "Second, with a picture"; model.sendDraft()
        model.draft = "Third"; model.sendDraft()
        XCTAssertEqual(transport.writes.count, 1, "nothing more is written while the turn runs")
        XCTAssertEqual(model.queued, ["Second, with a picture", "Third"])
        let rows = model.entries.filter { $0.kind == .user }
        XCTAssertEqual(rows.map(\.text), ["First", "Second, with a picture", "Third"], "queued messages are in the thread at once")
        XCTAssertEqual(model.queuedEntryIDs, Array(rows.dropFirst().map(\.id)))
        XCTAssertEqual(rows[1].images.map(\.id), [picture.id])

        // The running turn's reply and tool rows go above the queued messages.
        try await emit(transport, ["type": "assistant", "message": ["content": [["type": "text", "text": "Working"],
            ["type": "tool_use", "id": "tool-1", "name": "Bash", "input": ["command": "ls"]]]]])
        XCTAssertEqual(Array(model.entries.suffix(2).map(\.id)), model.queuedEntryIDs, "queued rows stay last")
        XCTAssertEqual(model.entries.first { $0.kind == .assistant }?.text, "Working")

        try await emit(transport, ["type": "result", "is_error": false, "session_id": "s-1"])
        XCTAssertEqual(transport.writes.count, 2)
        XCTAssertEqual(ComposerFixture.text(transport.writes[1]), "Second, with a picture")
        XCTAssertEqual(imageData(transport.writes[1]), [picture.data.base64EncodedString()], "a queued image goes with its message")
        XCTAssertEqual(model.queuedEntryIDs, [rows[2].id], "the sent one is no longer queued")
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.count, 3, "sending reuses the row; no duplicate")

        try await emit(transport, ["type": "result", "is_error": false, "session_id": "s-1"])
        XCTAssertEqual(ComposerFixture.text(transport.writes[2]), "Third")
        XCTAssertTrue(model.queuedEntryIDs.isEmpty)
        try await emit(transport, ["type": "result", "is_error": false, "session_id": "s-1"])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(transport.starts.count, 1)
    }

    func testAQueuedMessageCanBeEditedOrRemovedBeforeItSends() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        model.draft = "Running"; model.sendDraft()
        let picture = try image()
        model.attach([picture]); model.draft = "Change me"; model.sendDraft()
        model.draft = "Drop me"; model.sendDraft()
        let ids = model.queuedEntryIDs
        XCTAssertEqual(ids.count, 2)

        model.removeQueued(ids[1])
        XCTAssertFalse(model.entries.contains { $0.id == ids[1] }, "removed from the thread")
        model.edit(ids[0]) // the message action routes a queued row to the composer
        XCTAssertEqual(model.draft, "Change me")
        XCTAssertEqual(model.pendingImages.map(\.id), [picture.id], "its image comes back too")
        XCTAssertNil(model.editingEntryID, "a queued message is not a sent one being branched")
        XCTAssertTrue(model.queuedEntryIDs.isEmpty); XCTAssertTrue(model.queued.isEmpty)
        XCTAssertFalse(model.entries.contains { $0.id == ids[0] })

        try await emit(transport, ["type": "result", "is_error": false])
        XCTAssertEqual(transport.writes.count, 1, "edited and removed messages are never sent")
    }

    /// The fixture is what Claude Code 2.1.334 wrote after an interrupt control_request
    /// during a Bash tool call: control_response, the stopped tool_result, the
    /// "[Request interrupted by user for tool use]" note and an error_during_execution result.
    func testInterruptIsACleanStopThatKeepsTheSessionAndSendsTheQueue() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        var finished: [Bool] = []
        model.onTurnFinished = { _, isError in finished.append(isError) }
        model.draft = "Run sleep 20"; model.sendDraft()
        try await emit(transport, ["type": "system", "subtype": "init", "session_id": "D289E840-5752-4E29-88AD-E86A1D2CC4C6"])
        let picture = try image()
        model.attach([picture]); model.draft = "Then this"; model.sendDraft()
        model.draft = "And this"; model.sendDraft()

        model.interrupt()
        XCTAssertEqual(transport.interrupts, 1)
        XCTAssertEqual(model.queued, ["Then this", "And this"], "interrupt keeps the queue")
        XCTAssertTrue(model.busy, "the turn ends when the CLI confirms the stop")

        for line in try fixtureLines { transport.continuation?.yield(.bytes(line)) }
        try await SafeSleep.sleep(.milliseconds(80))
        XCTAssertEqual(finished, [false], "a stopped turn is not an error")
        XCTAssertNil(model.failedPrompt, "no Retry: nothing failed")
        XCTAssertFalse(model.status.localizedCaseInsensitiveContains("error"), model.status)
        XCTAssertEqual(model.sessionID, "D289E840-5752-4E29-88AD-E86A1D2CC4C6", "the session is kept")
        XCTAssertFalse(model.entries.contains { $0.text.contains("[Request interrupted") }, "the CLI's note is not a bubble")
        XCTAssertEqual(transport.starts.count, 1, "the same process continues")
        XCTAssertEqual(transport.writes.count, 2)
        XCTAssertEqual(ComposerFixture.text(transport.writes[1]), "Then this")
        XCTAssertEqual(imageData(transport.writes[1]), [picture.data.base64EncodedString()])
        XCTAssertTrue(model.busy)

        try await emit(transport, ["type": "result", "is_error": false, "session_id": "D289E840-5752-4E29-88AD-E86A1D2CC4C6"])
        XCTAssertEqual(ComposerFixture.text(transport.writes[2]), "And this")
        try await emit(transport, ["type": "result", "is_error": false])
        XCTAssertEqual(finished, [false, false, false])
        XCTAssertEqual(model.status, "Ready")
    }

    func testInterruptThatEndsTheProcessResumesTheSessionForTheQueue() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        model.draft = "Long job"; model.sendDraft()
        try await emit(transport, ["type": "system", "subtype": "init", "session_id": "session-9"])
        model.draft = "Next"; model.sendDraft()
        model.interrupt()
        transport.continuation?.yield(.exited(130))
        try await SafeSleep.sleep(.milliseconds(80))
        XCTAssertNil(model.failedPrompt)
        XCTAssertEqual(model.sessionID, "session-9")
        XCTAssertEqual(transport.starts.count, 2, "the queue restarts the CLI")
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(args.firstIndex(of: "--resume").map { args[$0 + 1] }, "session-9", "and resumes the same session")
        XCTAssertEqual(ComposerFixture.text(try XCTUnwrap(transport.writes.last)), "Next")
    }

    func testAFailureReturnsQueuedMessagesToTheComposer() async throws {
        let (model, transport) = try start(self); defer { model.disconnect() }
        model.draft = "Running"; model.sendDraft()
        let picture = try image()
        model.attach([picture]); model.draft = "Keep me"; model.sendDraft()
        transport.continuation?.yield(.writeFailed)
        try await SafeSleep.sleep(.milliseconds(50))
        XCTAssertEqual(model.draft, "Keep me")
        XCTAssertEqual(model.pendingImages.map(\.id), [picture.id])
        XCTAssertTrue(model.queuedEntryIDs.isEmpty)
        XCTAssertFalse(model.entries.contains { $0.text == "Keep me" })
    }

    func testProviderMapsTheInterruptedResultAsFinished() throws {
        var mapper = ClaudeStreamMapper()
        mapper.beginTurn(); mapper.interrupted = true
        let result = try XCTUnwrap(try fixtureLines.compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }.last)
        XCTAssertEqual(result["subtype"] as? String, "error_during_execution")
        XCTAssertTrue(mapper.map(result).contains(.turnFinished))
        var plain = ClaudeStreamMapper(); plain.beginTurn()
        XCTAssertTrue(plain.map(result).contains(.failed("Claude ended the turn with an error.")), "an error without an interrupt is still a failure")
    }

    func testPhoneTransportSavesImagesAndNamesThemInThePastedText() throws {
        let folder = try ComposerFixture.home(self).appendingPathComponent("attachments", isDirectory: true)
        let picture = try image()
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: try ChatWire.user("What is it?", images: [picture])) as? [String: Any])
        let text = try ChatRemoteTransport.terminalText(wire["message"] as? [String: Any], attachments: folder)
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.last, "What is it?")
        let path = try XCTUnwrap(lines.first?.components(separatedBy: "Read it at ").last?.dropLast())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: String(path))), picture.data, "the terminal gets the image as a file")
        XCTAssertEqual(try ChatRemoteTransport.terminalText(["content": "plain"], attachments: folder), "plain")
        XCTAssertTrue(NativeChatModel.isInterruptMarker("[Request interrupted by user for tool use]"))
    }
}
