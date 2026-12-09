import AppKit
import XCTest
@testable import Pulsar

/// Counts and keeps writes; no CLI is started.
@MainActor
private final class ActionsReplayTransport: ChatTransport {
    var writes: [Data] = []
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes.append(data) }
    func interrupt() throws {}
    func stop() { continuation?.finish() }
}

@MainActor
final class ChatMessageActionsTests: XCTestCase {
    private var home = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUp() async throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("chat-actions-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: home) }

    private func model() -> (NativeChatModel, ActionsReplayTransport) {
        let transport = ActionsReplayTransport()
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
                                    permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        return (model, transport)
    }
    private func turn(_ model: NativeChatModel, _ prompt: String, _ answer: String) throws {
        model.draft = prompt; model.sendDraft()
        var data = Data()
        for object: [String: Any] in [["type": "assistant", "message": ["content": [["type": "text", "text": answer]]]], ["type": "result", "is_error": false]] {
            data.append(try JSONSerialization.data(withJSONObject: object)); data.append(0x0a)
        }
        model.receive(data)
    }
    private func pasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("ChatMessageActionsTests." + UUID().uuidString)) }

    func testAvailabilityCopyEverywhereRetryOnlyOnLastFinishedReplyEditOnUser() throws {
        let (model, _) = model()
        try turn(model, "First question", "First **answer**")
        try turn(model, "Second question", "Second answer")
        XCTAssertFalse(model.busy)
        let users = model.entries.filter { $0.kind == .user }, replies = model.entries.filter { $0.kind == .assistant }
        XCTAssertEqual(users.count, 2); XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(ChatMessageActions.available(for: users[0], in: model.entries, busy: false), [.copy, .edit])
        XCTAssertEqual(ChatMessageActions.available(for: replies[0], in: model.entries, busy: false), [.copy])
        XCTAssertEqual(ChatMessageActions.available(for: replies[1], in: model.entries, busy: false), [.copy, .retry])
        XCTAssertEqual(ChatMessageActions.available(for: replies[1], in: model.entries, busy: true), [.copy], "no Retry while a reply streams")
        XCTAssertEqual(ChatMessageActions.available(for: users[1], in: model.entries, busy: true), [.copy], "no Edit while busy")
        XCTAssertEqual(ChatMessageActions.prompt(for: replies[1], in: model.entries)?.text, "Second question")
        XCTAssertEqual(ChatMessageActions.available(for: ChatEntry(kind: .notice, text: "Note"), in: model.entries, busy: false), [])
    }

    func testCopyPayloadIsTheMarkdownSourceForUserAndReply() throws {
        let (model, _) = model()
        let source = "## Plan\n\n- **Peas** first\n\n```sh\necho ok\n```"
        try turn(model, "Plan *please*", source)
        let board = pasteboard(); defer { board.releaseGlobally() }
        let reply = try XCTUnwrap(model.entries.last { $0.kind == .assistant })
        ChatMessageActions.perform(.copy, on: reply, model: model, pasteboard: board)
        XCTAssertEqual(board.string(forType: .string), source)
        let user = try XCTUnwrap(model.entries.first { $0.kind == .user })
        ChatMessageActions.perform(.copy, on: user, model: model, pasteboard: board)
        XCTAssertEqual(board.string(forType: .string), "Plan *please*")
    }

    func testRetryResendsThePromptThatProducedTheLastReply() throws {
        let (model, transport) = model()
        try turn(model, "Name three herbs", "Basil, mint, thyme")
        let writes = transport.writes.count
        let reply = try XCTUnwrap(model.entries.last { $0.kind == .assistant })
        ChatMessageActions.perform(.retry, on: reply, model: model, pasteboard: pasteboard())
        XCTAssertTrue(model.busy)
        XCTAssertEqual(transport.writes.count, writes + 1)
        let sent = try XCTUnwrap(String(data: try XCTUnwrap(transport.writes.last), encoding: .utf8))
        XCTAssertTrue(sent.contains("Name three herbs"), sent)
        XCTAssertEqual(model.entries.filter { $0.kind == .user }.map(\.text), ["Name three herbs", "Name three herbs"], "the resend shows as a new turn")
        XCTAssertEqual(model.entries.filter { $0.kind == .assistant }.map(\.text), ["Basil, mint, thyme"], "the earlier reply stays")
        // A second Retry while the first is running does nothing.
        model.resend(try XCTUnwrap(model.entries.first { $0.kind == .user }).id)
        XCTAssertEqual(transport.writes.count, writes + 1)
    }

    func testEditStagesTheMessageInTheComposerAndKeepsADraft() throws {
        let (model, transport) = model()
        try turn(model, "Write a haiku about rain", "Soft rain on the roof")
        let writes = transport.writes.count
        let user = try XCTUnwrap(model.entries.first { $0.kind == .user })
        ChatMessageActions.perform(.edit, on: user, model: model, pasteboard: pasteboard())
        XCTAssertEqual(model.draft, "Write a haiku about rain")
        XCTAssertTrue(model.status.contains("Earlier replies stay"), model.status)
        XCTAssertEqual(transport.writes.count, writes, "Edit sends nothing until the person presses Send")
        XCTAssertEqual(model.entries.count, 2, "history is unchanged")
        // A draft already in the composer is kept, with the edited text after it.
        model.draft = "Keep this"
        model.edit(user.id)
        XCTAssertEqual(model.draft, "Keep this\n\nWrite a haiku about rain")
    }
}
