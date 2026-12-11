import XCTest
@testable import Pulsar

/// Fixtures are unedited `codex exec --json` stdout from codex-cli 0.174.0-alpha.17.
@MainActor
final class CodexExecProviderTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name).jsonl"))
    }
    private func events(_ name: String) throws -> [ChatProviderEvent] {
        var decoder = ChatJSONLines(), mapper = CodexExecMapper()
        return try decoder.append(fixture(name)).flatMap { mapper.map($0) }
    }

    func testFirstTurnArgumentsKeepThePromptPositional() {
        let args = CodexExecProvider.arguments(prompt: "-rm everything", thread: nil, model: nil, effort: nil,
                                               sandbox: .readOnly, images: ["/tmp/a.png"])
        XCTAssertEqual(Array(args.prefix(2)), ["exec", "--json"])
        XCTAssertFalse(args.contains("resume"))
        XCTAssertTrue(args.contains("sandbox_mode=\"read-only\""))
        XCTAssertTrue(args.contains("approval_policy=\"never\""))
        XCTAssertEqual(args[args.firstIndex(of: "-i")! + 1], "/tmp/a.png")
        XCTAssertEqual(Array(args.suffix(2)), ["--", "-rm everything"], "A dash-led prompt stays a prompt")
    }

    func testLaterTurnsResumeTheThread() {
        let args = CodexExecProvider.arguments(prompt: "next", thread: "t-1", model: "gpt-x", effort: "high",
                                               sandbox: .workspaceWrite, images: [])
        XCTAssertEqual(Array(args.prefix(2)), ["exec", "resume"])
        XCTAssertEqual(Array(args.suffix(3)), ["--", "t-1", "next"])
        XCTAssertEqual(args[args.firstIndex(of: "-m")! + 1], "gpt-x")
        XCTAssertTrue(args.contains("model_reasoning_effort=\"high\""))
        XCTAssertTrue(args.contains("sandbox_mode=\"workspace-write\""))
        XCTAssertFalse(args.contains("--sandbox"), "exec resume has no --sandbox flag")
    }

    func testResumeStateKeepsCodexKeysInsideTheProvider() {
        XCTAssertEqual(CodexExecProvider.resumeState(thread: "t-1"), ["codex.thread": "t-1"])
        XCTAssertEqual(CodexExecProvider.resumeState(thread: ""), [:])
        XCTAssertNil(CodexExecProvider.thread(from: ["codex.thread": ""]))
        XCTAssertNil(CodexExecProvider.thread(from: ["claude.session": "s"]), "Claude state never resumes Codex")
    }

    func testRealReplyMapsToThreadTextAndFinish() throws {
        let events = try events("codex-exec-ready")
        XCTAssertEqual(events.first, .resumeState(["codex.thread": "01a262d1-3e13-7b41-bcbe-65bc007fba5f"]))
        let text = events.compactMap { if case .textDelta(let t) = $0 { t } else { nil } }.joined()
        XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), "READY")
        XCTAssertEqual(events.last, .turnFinished)
    }

    func testRealCommandMapsToToolStartAndFinishOnce() throws {
        let events = try events("codex-exec-command")
        let started = events.filter { if case .toolStarted = $0 { true } else { false } }
        let finished = events.compactMap { if case .toolFinished(let id, let detail) = $0 { (id, detail) } else { nil } }
        XCTAssertEqual(started, [.toolStarted(id: "item_1", summary: "Bash: /bin/zsh -lc 'ls -1 | head -3'")])
        XCTAssertEqual(finished.map(\.0), ["item_1"])
        XCTAssertTrue(finished[0].1.contains("run1.jsonl"))
        XCTAssertEqual(events.last, .turnFinished)
    }

    func testRealFailureIsOneSafeLineAndWarningsAreDropped() throws {
        let events = try events("codex-exec-failed")
        XCTAssertFalse(events.contains { if case .textDelta(let t) = $0 { t.contains("metadata") } else { false } },
                       "An item of type error is a warning, not reply text")
        XCTAssertEqual(events.last, .failed("The 'no-such-model-xyz' model is not supported when using Codex with a ChatGPT account."))
        XCTAssertEqual(events.filter { if case .failed = $0 { true } else { false } }.count, 1)
    }

    private func mapped(_ lines: [[String: Any]]) throws -> [ChatProviderEvent] {
        var data = Data()
        for line in lines { data.append(try JSONSerialization.data(withJSONObject: line)); data.append(10) }
        var decoder = ChatJSONLines(), mapper = CodexExecMapper()
        return try decoder.append(data).flatMap { mapper.map($0) }
    }

    /// Tool cards read "<Tool>: <what>" and need to know when a tool failed.
    func testToolCardsGetToolNamedSummariesAndAFailedCase() throws {
        let events = try mapped([
            ["type": "item.started", "item": ["id": "c1", "type": "command_execution", "command": "false\nsecond line", "status": "in_progress"]],
            ["type": "item.completed", "item": ["id": "c1", "type": "command_execution", "command": "false", "aggregated_output": "boom",
                                                "exit_code": 2, "status": "failed"]],
            ["type": "item.completed", "item": ["id": "f1", "type": "file_change", "status": "completed",
                                                "changes": [["path": "/tmp/a.swift", "kind": "update"], ["path": "/tmp/b.swift", "kind": "add"]]]],
            ["type": "item.completed", "item": ["id": "m1", "type": "mcp_tool_call", "server": "docs", "tool": "search", "status": "failed",
                                                "error": ["message": "server down"]]],
            ["type": "item.completed", "item": ["id": "w1", "type": "web_search", "query": "swift actors"]],
            ["type": "turn.completed", "usage": [:]],
        ])
        XCTAssertEqual(events, [
            .toolStarted(id: "c1", summary: "Bash: false second line"),
            .toolFailed(id: "c1", detail: "exit 2\nboom"),
            .toolStarted(id: "f1", summary: "Edit: /tmp/a.swift, /tmp/b.swift"),
            .toolFinished(id: "f1", detail: ""),
            .toolStarted(id: "m1", summary: "MCP: docs.search"),
            .toolFailed(id: "m1", detail: "server down"),
            .toolStarted(id: "w1", summary: "WebSearch: swift actors"),
            .toolFinished(id: "w1", detail: ""),
            .turnFinished,
        ])
    }

    /// The chat treats a clean finish after Stop as "stopped" and then sends its queue.
    func testInterruptEndsTheTurnCleanlyWithNoFailure() async throws {
        let held = HeldCodexProcess()
        let provider = CodexExecProvider(process: held, resolve: { URL(fileURLWithPath: "/usr/bin/true") })
        let stream = try provider.send(ChatOutgoingMessage(text: "long job"), resume: [:])
        var line = try JSONSerialization.data(withJSONObject: ["type": "item.started", "item":
            ["id": "c1", "type": "command_execution", "command": "sleep 60", "status": "in_progress"]]); line.append(10)
        held.continuation?.yield(.bytes(line))
        try provider.interrupt()
        XCTAssertTrue(held.interrupted)
        held.continuation?.yield(.failed("Error: interrupted"))
        held.continuation?.yield(.exited(130)); held.continuation?.finish()
        var seen: [ChatProviderEvent] = []
        for await event in stream { seen.append(event) }
        XCTAssertEqual(seen.suffix(2), [.toolFailed(id: "c1", detail: "Stopped"), .turnFinished],
                       "The running tool's card closes, then the turn finishes cleanly")
        XCTAssertFalse(seen.contains { if case .failed = $0 { true } else { false } })
    }

    func testImagesGoToCodexAsFilesBeforeThePrompt() async throws {
        let replay = ReplayCodexProcess(output: try fixture("codex-exec-ready"), exit: 0)
        let provider = CodexExecProvider(process: replay, resolve: { URL(fileURLWithPath: "/usr/bin/true") })
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let message = ChatOutgoingMessage(text: "What colour?", attachments: [
            ChatAttachment(id: "a", name: "red.png", mediaType: "image/png", data: png),
            ChatAttachment(id: "b", name: "notes.pdf", mediaType: "application/pdf", data: Data([1]))])
        for await _ in try provider.send(message, resume: [:]) {}
        let args = replay.arguments
        let paths = args.indices.filter { args[$0] == "-i" }.map { args[$0 + 1] }
        XCTAssertEqual(paths.count, 1, "Only image types are passed to Codex")
        XCTAssertTrue(paths[0].hasSuffix("image-0.png"))
        XCTAssertEqual(Array(args.suffix(2)), ["--", "What colour?"])
    }

    func testCapabilitiesHidePermissionAndBranchControls() {
        let provider = CodexExecProvider(resolve: { nil })
        XCTAssertEqual(provider.providerID, "codex-exec")
        XCTAssertTrue(provider.capabilities.canResume)
        XCTAssertFalse(provider.capabilities.canBranch)
        XCTAssertTrue(provider.capabilities.acceptsImages)
        XCTAssertFalse(provider.capabilities.acceptsFiles)
        XCTAssertThrowsError(try provider.send(ChatOutgoingMessage(text: "hi"), resume: [:])) {
            XCTAssertEqual(($0 as? ChatProviderError)?.message, "Install the Codex CLI, then run codex login.")
        }
    }

    func testProviderStreamsReplayedProcessOutputAndClosesOnExit() async throws {
        let replay = ReplayCodexProcess(output: try fixture("codex-exec-ready"), exit: 0)
        let provider = CodexExecProvider(process: replay, resolve: { URL(fileURLWithPath: "/usr/bin/true") })
        var seen: [ChatProviderEvent] = []
        for await event in try provider.send(ChatOutgoingMessage(text: "Reply with exactly: READY"), resume: ["codex.thread": "t-9"]) {
            seen.append(event)
        }
        XCTAssertEqual(replay.arguments.prefix(2), ["exec", "resume"])
        XCTAssertEqual(replay.arguments.suffix(2), ["t-9", "Reply with exactly: READY"])
        XCTAssertEqual(seen.last, .turnFinished)
        XCTAssertTrue(seen.contains(.resumeState(["codex.thread": "01a262d1-3e13-7b41-bcbe-65bc007fba5f"])))
    }

    func testNonZeroExitWithoutTurnEventsFailsWithTheStderrLine() async throws {
        let replay = ReplayCodexProcess(output: Data(), exit: 1,
            reason: "Error: thread/resume: thread/resume failed: no rollout found for thread id x (code -32600)")
        let provider = CodexExecProvider(process: replay, resolve: { URL(fileURLWithPath: "/usr/bin/true") })
        var seen: [ChatProviderEvent] = []
        for await event in try provider.send(ChatOutgoingMessage(text: "hi"), resume: ["codex.thread": "x"]) { seen.append(event) }
        XCTAssertEqual(seen, [.failed("Error: thread/resume: thread/resume failed: no rollout found for thread id x (code -32600)")])
    }

    func testStderrKeepsOnlyTheErrorLine() {
        let stderr = CodexStderr()
        stderr.append(Data("Reading additional input from stdin...\nWARNING: approvals\nError: boom\n- hint\n".utf8))
        XCTAssertEqual(stderr.reason, "Error: boom")
        let quiet = CodexStderr(); quiet.append(Data("WARNING: only a warning\n".utf8))
        XCTAssertNil(quiet.reason, "Warnings are not failure reasons")
    }

    /// Opt-in: runs the real CLI twice (new thread, then resume). Set PULSAR_LIVE_CODEX=1.
    func testLiveCodexExecAndResume() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PULSAR_LIVE_CODEX"] == "1", "Live Codex run is opt-in")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let provider = CodexExecProvider(cwd: folder)
        var state: [String: String] = [:], text = "", last: ChatProviderEvent?
        for await event in try provider.send(ChatOutgoingMessage(text: "Reply with exactly: READY"), resume: [:]) {
            if case .resumeState(let s) = event { state = s }
            if case .textDelta(let t) = event { text += t }
            last = event
        }
        XCTAssertEqual(last, .turnFinished)
        XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), "READY")
        let thread = try XCTUnwrap(CodexExecProvider.thread(from: state))
        text = ""; last = nil
        for await event in try provider.send(ChatOutgoingMessage(text: "Repeat your previous reply exactly, one word."), resume: state) {
            if case .resumeState(let s) = event { XCTAssertEqual(CodexExecProvider.thread(from: s), thread, "Resume keeps the thread") }
            if case .textDelta(let t) = event { text += t }
            last = event
        }
        XCTAssertEqual(last, .turnFinished)
        XCTAssertTrue(text.contains("READY"), "Resumed turn remembers the first: \(text)")
    }
}

@MainActor
private final class ReplayCodexProcess: CodexExecRunning {
    let output: Data, exit: Int32, reason: String?
    var arguments: [String] = []
    init(output: Data, exit: Int32, reason: String? = nil) { self.output = output; self.exit = exit; self.reason = reason }
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        self.arguments = arguments
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        if !output.isEmpty { continuation.yield(.bytes(output)) }
        if let reason { continuation.yield(.failed(reason)) }
        continuation.yield(.exited(exit)); continuation.finish()
        return stream
    }
    func interrupt() throws {}
    func stop() {}
}

private final class HeldCodexProcess: CodexExecRunning {
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    var interrupted = false
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func interrupt() throws { interrupted = true }
    func stop() {}
}
