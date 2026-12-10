import XCTest
@testable import Pulsar

@MainActor
final class ChatProviderTests: XCTestCase {
    private var fixture: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/native-chat-stream.jsonl") }
    private func objects() throws -> [[String: Any]] {
        var decoder = ChatJSONLines()
        return try decoder.append(Data(contentsOf: fixture))
    }
    private func lines(_ objects: [[String: Any]]) throws -> Data {
        var data = Data()
        for object in objects { data.append(try JSONSerialization.data(withJSONObject: object)); data.append(0x0a) }
        return data
    }

    func testResumeAndForkArguments() {
        let cwd = URL(fileURLWithPath: "/tmp/fixture-chat")
        let fresh = ClaudeCodeProvider.arguments(resume: nil, session: "new-session", cwd: cwd, options: ChatLaunchOptions(permissionRoute: .stdio), resumeAt: "ignored")
        XCTAssertEqual(fresh[fresh.firstIndex(of: "--session-id")! + 1], "new-session")
        XCTAssertFalse(fresh.contains("--resume"))
        XCTAssertFalse(fresh.contains("--resume-session-at"), "No resume id, no cut point")

        let resume = ClaudeCodeProvider.arguments(resume: "session-a", session: "unused", cwd: cwd, options: ChatLaunchOptions(permissionRoute: .stdio))
        XCTAssertEqual(resume[resume.firstIndex(of: "--resume")! + 1], "session-a")
        XCTAssertFalse(resume.contains("--session-id"))
        XCTAssertFalse(resume.contains("--fork-session"))

        var options = ChatLaunchOptions(permissionRoute: .stdio); options.forkSession = true
        let fork = ClaudeCodeProvider.arguments(resume: "session-a", session: "unused", cwd: cwd, options: options, resumeAt: "assistant-1")
        XCTAssertEqual(fork[fork.firstIndex(of: "--resume")! + 1], "session-a")
        XCTAssertTrue(fork.contains("--fork-session"))
        XCTAssertEqual(fork[fork.firstIndex(of: "--resume-session-at")! + 1], "assistant-1")
    }

    func testResumeStateKeepsClaudeKeysInsideTheProvider() {
        let state = ClaudeResumeState(session: "s-1", account: "default", lastAssistant: "a-9", anchors: ["u-2": "a-1"])
        XCTAssertEqual(state.encoded, ["claude.session": "s-1", "claude.account": "default", "claude.lastAssistant": "a-9", "claude.anchor.u-2": "a-1"])
        XCTAssertEqual(ClaudeResumeState(state.encoded), state)
        XCTAssertNil(ClaudeCodeProvider.session(from: ["claude.session": ""]))
        XCTAssertEqual(ClaudeCodeProvider.resumeState(session: nil), [:])
    }

    func testHistoryAndStorageFilesNeverNameTheProvider() throws {
        let chat = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Chat")
        for file in ["ChatConversationStore.swift", "ChatHistory.swift", "ChatHistoryView.swift", "ChatProvider.swift"] {
            let source = try String(contentsOf: chat.appendingPathComponent(file), encoding: .utf8)
            let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            XCTAssertFalse(code.contains("ClaudeCodeProvider"), file)
            XCTAssertFalse(code.contains("claude."), file + " must not read provider state keys")
        }
    }

    func testStreamMapperTurnsTheFixtureIntoProviderEvents() throws {
        var mapper = ClaudeStreamMapper()
        let events = try objects().flatMap { mapper.map($0) }
        XCTAssertEqual(events.first, .resumeState(["claude.session": "00000000-0000-4000-8000-000000000001"]))
        let text = events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined()
        XCTAssertEqual(text, "**Hello** from the café.\n\n`Replay only` — no network.", "Deltas only: the full message that repeats them adds nothing")
        XCTAssertEqual(events.filter { if case .toolStarted = $0 { true } else { false } }.count, 2, "Read and the mission card, once each")
        XCTAssertTrue(events.contains(.toolStarted(id: "fixture-read", summary: "Reading a file")))
        XCTAssertTrue(events.contains { if case .toolFinished(let id, let detail) = $0 { id == "fixture-read" && detail.contains("Fixture artifact") } else { false } })
        XCTAssertEqual(events.filter { if case .permissionRequested = $0 { true } else { false } }.count, 3)
        XCTAssertEqual(events.last, .turnFinished)
        XCTAssertEqual(mapper.map(["type": "result", "is_error": false]), [], "A duplicate result is not a second finish")
        mapper.beginTurn()
        XCTAssertEqual(mapper.map(["type": "result", "is_error": true]), [.failed("Claude ended the turn with an error.")])
        // A full message with no deltas before it is the reply text.
        var plain = ClaudeStreamMapper()
        XCTAssertEqual(plain.map(["type": "assistant", "message": ["content": [["type": "text", "text": "Whole reply"]]]]), [.textDelta("Whole reply")])
    }

    func testProviderSendStartsResumesStreamsAndAnswersPermissions() async throws {
        let transport = HistoryReplayTransport()
        let provider = ClaudeCodeProvider(transport: transport, cwd: URL(fileURLWithPath: "/tmp/fixture-chat"), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        let chat: any ChatProvider = provider
        XCTAssertEqual(chat.providerID, "claude-code")
        XCTAssertTrue(chat.capabilities.canResume && chat.capabilities.canBranch && chat.capabilities.acceptsImages)
        let stream = try chat.send(ChatOutgoingMessage(text: "Hello"), resume: ["claude.session": "session-old"])
        let args = try XCTUnwrap(transport.starts.last)
        XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--resume")) + 1], "session-old")
        XCTAssertEqual((transport.writes.last?["message"] as? [String: Any])?["content"] as? String, "Hello")
        transport.continuation?.yield(.bytes(try lines([
            ["type": "control_request", "request_id": "perm-1", "request": ["subtype": "can_use_tool", "tool_name": "Read", "input": ["file_path": "notes.md"]]]])))
        var received: [ChatProviderEvent] = []
        for await event in stream {
            received.append(event)
            if case .permissionRequested(let id, _) = event {
                chat.answerPermission(id: id, allow: true)
                let response = (transport.writes.last?["response"] as? [String: Any])?["response"] as? [String: Any]
                XCTAssertEqual(response?["behavior"] as? String, "allow")
                XCTAssertEqual((response?["updatedInput"] as? [String: Any])?["file_path"] as? String, "notes.md")
                transport.continuation?.yield(.bytes(try lines([
                    ["type": "stream_event", "event": ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Hi"]]],
                    ["type": "result", "is_error": false, "session_id": "session-old"]])))
            }
        }
        XCTAssertEqual(received, [.permissionRequested(id: "perm-1", summary: "Reading notes.md"), .textDelta("Hi"),
                                  .resumeState(["claude.session": "session-old"]), .turnFinished])
        // The same session keeps the process; interrupt and stop reach the transport.
        _ = try chat.send(ChatOutgoingMessage(text: "Again"), resume: ["claude.session": "session-old"])
        XCTAssertEqual(transport.starts.count, 1)
        try chat.interrupt()
        XCTAssertTrue(transport.interrupted)
        chat.stop()
        XCTAssertNil(transport.continuation)
    }

    func testProviderReportsAnExitAsAFailureTheUserCanRead() async throws {
        let transport = HistoryReplayTransport()
        let provider = ClaudeCodeProvider(transport: transport, resolve: { URL(fileURLWithPath: "/fixture/claude") })
        let stream = try provider.send(ChatOutgoingMessage(text: "Hello"), resume: [:])
        XCTAssertTrue(try XCTUnwrap(transport.starts.last).contains("--session-id"))
        transport.continuation?.yield(.failed("Error: something went wrong"))
        transport.continuation?.yield(.exited(1))
        var received: [ChatProviderEvent] = []
        for await event in stream { received.append(event) }
        XCTAssertEqual(received, [.failed("Claude stopped: Error: something went wrong")])
        let missing = ClaudeCodeProvider(transport: HistoryReplayTransport(), resolve: { nil })
        XCTAssertThrowsError(try missing.send(ChatOutgoingMessage(text: "x"), resume: [:])) {
            XCTAssertEqual(($0 as? ChatProviderError)?.message, "Install Claude Code in Settings.")
        }
    }

    func testTheChatModelUsesTheProviderForCapabilitiesInterruptAndStop() throws {
        let transport = HistoryReplayTransport()
        let model = NativeChatModel(transport: transport, conversations: ChatConversationStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-provider-" + UUID().uuidString)), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        XCTAssertEqual(model.provider.providerID, "claude-code")
        XCTAssertEqual(model.capabilities, ClaudeCodeProvider(transport: transport).capabilities)
        model.draft = "Hello"; model.sendDraft()
        XCTAssertNotNil(transport.continuation)
        model.interrupt()
        XCTAssertTrue(transport.interrupted)
        model.disconnect()
        XCTAssertNil(transport.continuation, "Stop reaches the transport through the provider")
    }
}
