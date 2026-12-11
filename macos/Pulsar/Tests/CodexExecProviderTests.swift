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
        XCTAssertEqual(started, [.toolStarted(id: "item_1", summary: "Running /bin/zsh -lc 'ls -1 | head -3'")])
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
