import XCTest
@testable import Pulsar

private actor RecoveryRunner: ClaudeCLIRunning {
    var calls: [[String]] = []
    var environments: [[String: String]] = []
    var starts = 0
    var status: Int32 = 0
    var output = ""
    func configure(status: Int32, output: String = "") { self.status = status; self.output = output }
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
        calls.append(arguments); environments.append(environment)
        return ClaudeCLIOutput(status: status, output: output)
    }
    func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
        starts += 1
        return ClaudeCLIOutput(status: 127, output: "Recovery must never start a new session")
    }
}
private actor RecoveryTable {
    var rows = [RecoveryProcess(pid: 100, parent: 1, identity: "fixture-cli", cpu: 0)]
    var killed: [Int] = []
    var snapshots = 0
    var replacement: [RecoveryProcess]?
    var replaceAt = Int.max
    func replaceOnRead(_ number: Int, with rows: [RecoveryProcess]) { replaceAt = number; replacement = rows }
    func set(_ rows: [RecoveryProcess]) { self.rows = rows }
    func snapshot() -> [RecoveryProcess] { snapshots += 1; return snapshots >= replaceAt ? replacement ?? rows : rows }
    func kill(_ row: RecoveryProcess) -> Bool { killed.append(row.pid); return true }
}

final class StallRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let id = "11111111-2222-4333-8444-555555555555"
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func cli(_ home: URL, runner: any ClaudeCLIRunning) throws -> ClaudeCLI {
        let binary = home.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: binary.deletingLastPathComponent().path), runner: runner)
    }
    private func engine(_ home: URL, runner: RecoveryRunner, table: RecoveryTable = RecoveryTable(), enabled: Bool = true) throws -> StallRecovery {
        StallRecovery(home: home, cli: try cli(home, runner: runner), timeout: 600, enabled: { enabled },
            table: { await table.snapshot() }, owners: { [] }, terminate: { await table.kill($0) })
    }
    private func row(_ evidence: SessionRecoveryEvidence, running: Bool = false) -> LiveSession {
        var row = LiveSession(id: id, cliSessionId: id, title: "Fixture session", startedAt: now.addingTimeInterval(-2000), lastActivityAt: now.addingTimeInterval(-1000))
        row.state = .thinking
        row.recoveryEvidence = evidence; row.recoveryEvidence?.cwd = evidence.cwd ?? FileManager.default.temporaryDirectory.path; row.recoveryEvidence?.lastGrowthAt = evidence.lastGrowthAt ?? now.addingTimeInterval(-1000)
        row.isRunning = running; row.cliPID = 100
        return row
    }
    private func plan() -> SessionRecoveryEvidence {
        var e = SessionRecoveryEvidence(); e.unfinishedPlan = true; e.openTools = ["pending"]; e.transcriptTools = ["pending"]; return e
    }
    private func tick(_ engine: StallRecovery, rows: [LiveSession], at: Date, manual: String? = nil) async {
        await engine.tick(sessions: rows, launched: [id], now: at, manualID: manual)
        await engine.waitForRecoveries()
    }
    func testUnchangedRecoveryTickDoesNotReadProcessesOrRewriteState() async throws {
        let home = try home(), runner = RecoveryRunner(), table = RecoveryTable()
        let engine = try engine(home, runner: runner, table: table)
        await engine.tick(sessions: [], launched: [], now: now)
        let state = home.appendingPathComponent(".claude/pulsar/recovery.json")
        let before = try Data(contentsOf: state)
        // Set a distinctive date so even a same-content atomic replacement is detected.
        let stamp = Date(timeIntervalSince1970: 1000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: state.path)
        await engine.tick(sessions: [], launched: [], now: now.addingTimeInterval(10))
        let reads = await table.snapshots
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(try Data(contentsOf: state), before)
        let modified = try FileManager.default.attributesOfItem(atPath: state.path)[.modificationDate] as? Date
        XCTAssertEqual(modified, stamp)
    }
    private func assertOnlyResumes(_ runner: RecoveryRunner, count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let calls = await runner.calls, starts = await runner.starts
        XCTAssertEqual(calls.count, count, file: file, line: line); XCTAssertEqual(starts, 0, file: file, line: line)
        for args in calls {
            XCTAssertEqual(Array(args.prefix(4)), ["--resume", id, "-p", StallRecovery.nudge], file: file, line: line)
            for forbidden in ["--session-id", "--dangerously-skip-permissions", "bypassPermissions", "--desktop"] {
                XCTAssertFalse(args.contains(forbidden), file: file, line: line)
            }
        }
    }

    private func dead(_ age: TimeInterval = 60) -> LiveSession {
        var session = row(plan())
        session.cliPID = nil; session.isHeadless = true; session.state = .ended
        session.recoveryEvidence?.processDiedAt = now.addingTimeInterval(-age)
        session.recoveryEvidence?.exited = true
        return session
    }
    func testOnlyWitnessedRecentMidTurnDeathResumes() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable()
        await table.set([])
        let engine = try engine(home(), runner: runner, table: table)
        await tick(engine, rows: [dead()], at: now)
        await assertOnlyResumes(runner, count: 1)
    }
    func testAbsentProcessAndNonzeroExitAloneNeverResume() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable()
        await table.set([])
        let engine = try engine(home(), runner: runner, table: table)
        var session = dead(); session.recoveryEvidence?.processDiedAt = nil
        session.recoveryEvidence?.exitStatus = 139
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
    }
    func testDeathOlderThanHourAndFutureDeathNeverResume() async throws {
        for age in [3601.0, -1.0] {
            let runner = RecoveryRunner(), table = RecoveryTable()
            await table.set([])
            let engine = try engine(home(), runner: runner, table: table)
            await tick(engine, rows: [dead(age)], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
        }
    }
    func testCleanFinalAlwaysWinsOverPlansJobsLimitsExitAndLoops() async throws {
        for live in [false, true] {
            let runner = RecoveryRunner(), table = RecoveryTable()
            if !live { await table.set([]) }
            let engine = try engine(home(), runner: runner, table: table)
            var session = live ? row(plan(), running: true) : dead()
            session.recoveryEvidence?.turnEnded = true; session.recoveryEvidence?.openTools = []; session.recoveryEvidence?.transcriptTools = []
            session.recoveryEvidence?.backgroundJobs = ["job"]; session.recoveryEvidence?.permissionPending = true
            session.recoveryEvidence?.exitStatus = 139; session.recoveryEvidence?.observeOutput("Usage limit reached", at: now)
            await tick(engine, rows: [session], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
            let cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
        }
    }
    func testPendingToolWithoutWriteTenMinutesIsCardOnly() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan(), running: true)
        session.recoveryEvidence?.lastGrowthAt = now.addingTimeInterval(-599)
        await tick(engine, rows: [session], at: now)
        var cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
        session.recoveryEvidence?.lastGrowthAt = now.addingTimeInterval(-600)
        await tick(engine, rows: [session], at: now, manual: id)
        cards = await engine.cards; XCTAssertEqual(cards.first?.cause, .hungTool)
        XCTAssertEqual(cards.first?.canResume, false)
        await assertOnlyResumes(runner, count: 0)
    }
    func testPermissionRequiresTranscriptToolAwaitingPermissionAndIsCardOnly() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan(), running: true)
        session.recoveryEvidence?.lastGrowthAt = now.addingTimeInterval(-30)
        session.state = .waiting_on_user; session.recoveryEvidence?.permissionPending = true
        session.recoveryEvidence?.transcriptTools = nil
        await tick(engine, rows: [session], at: now)
        var cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
        session.recoveryEvidence?.transcriptTools = ["pending"]
        await tick(engine, rows: [session], at: now, manual: id)
        cards = await engine.cards; XCTAssertEqual(cards.first?.cause, .permission)
        XCTAssertEqual(cards.first?.canResume, false)
        await assertOnlyResumes(runner, count: 0)
    }
    func testWaitingStateWithoutPendingToolIsNeverPermission() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(SessionRecoveryEvidence(), running: true); session.state = .waiting_on_user
        await tick(engine, rows: [session], at: now, manual: id)
        let cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
        await assertOnlyResumes(runner, count: 0)
    }
    func testProtectedSeatsRemoteControlAndRecentUserNeverResumeEvenManual() async throws {
        for variant in 0..<7 {
            let home = try home(), runner = RecoveryRunner(), table = RecoveryTable()
            await table.set([])
            let engine = try engine(home, runner: runner, table: table)
            var session = dead()
            switch variant {
            case 0, 1:
                let key = variant == 0 ? "chiefOfStaffSessionId" : "commandCentreSessionId"
                let config = home.appendingPathComponent(".claude/command-centre.json")
                try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: [key: "local_" + id]).write(to: config)
            case 2, 3: session.recoverySeat = variant == 2 ? "orchestrator" : "command-centre"
            case 4: session.remoteControl = true
            case 5: session.recoveryEvidence?.lastUserTurnAt = now.addingTimeInterval(-1799)
            default: session.recoveryEvidence?.lastUserTurnAt = now.addingTimeInterval(1)
            }
            await tick(engine, rows: [session], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
            let cards = await engine.cards; XCTAssertEqual(cards.first?.canResume, false)
        }
    }
    func testRecentUserOnAliasProtectsOwner() {
        let session = dead()
        var alias = session; alias.id = "local_fixture"; alias.remoteControl = true
        XCTAssertFalse(StallRecovery.canResume(session, sessions: [session, alias], launched: [id], now: now))
        alias.remoteControl = false; alias.recoveryEvidence?.lastUserTurnAt = now.addingTimeInterval(-60)
        XCTAssertFalse(StallRecovery.canResume(session, sessions: [session, alias], launched: [id], now: now))
        alias.recoveryEvidence?.lastUserTurnAt = now.addingTimeInterval(-1800)
        XCTAssertTrue(StallRecovery.canResume(session, sessions: [session, alias], launched: [id], now: now))
    }
    func testResumeHourlyBudgetPersistsAcrossRestartAndFailure() async throws {
        let home = try home(), runner = RecoveryRunner(), table = RecoveryTable()
        await table.set([]); await runner.configure(status: 1)
        let first = try engine(home, runner: runner, table: table)
        await tick(first, rows: [dead()], at: now)
        let second = try engine(home, runner: runner, table: table)
        var newDeath = dead(); newDeath.recoveryEvidence?.processDiedAt = now.addingTimeInterval(3590)
        await tick(second, rows: [newDeath], at: now.addingTimeInterval(3599), manual: id)
        await assertOnlyResumes(runner, count: 1)
        await tick(second, rows: [newDeath], at: now.addingTimeInterval(3600), manual: id)
        await assertOnlyResumes(runner, count: 2)
    }
    func testOffDetectsAndExplicitClickResumesOnlyRecentDeath() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable(); await table.set([])
        let engine = try engine(home(), runner: runner, table: table, enabled: false)
        await tick(engine, rows: [dead()], at: now)
        await assertOnlyResumes(runner, count: 0)
        await tick(engine, rows: [dead()], at: now, manual: id)
        await assertOnlyResumes(runner, count: 1)
    }
    func testNoLiveSessionIsResumedOrKilledForLimitPlanOrBackgroundJob() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable()
        let engine = try engine(home(), runner: runner, table: table)
        var evidence = plan(); evidence.backgroundJobs = ["job"]; evidence.observeOutput("Usage limit reached", at: now)
        await tick(engine, rows: [row(evidence, running: true)], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let killed = await table.killed; XCTAssertTrue(killed.isEmpty)
    }
    func testProviderArchiveExclusionStopAndUnsafeModesNeverResume() async throws {
        for variant in 0..<5 {
            let runner = RecoveryRunner(), table = RecoveryTable(); await table.set([])
            let engine = try engine(home(), runner: runner, table: table)
            var session = dead()
            if variant == 0 { session.modelRoute = ModelRoute(provider: .codex, model: "fixture", label: "Fixture", effort: "medium", why: "fixture") }
            if variant == 1 { session.isArchived = true }
            if variant == 2 { session.isExcluded = true }
            if variant == 3 { session.recoveryEvidence?.intentionallyStopped = true }
            if variant == 4 { session.recoveryEvidence?.permissionMode = "bypassPermissions" }
            await tick(engine, rows: [session], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
        }
    }
    func testRecoveryRetainsOwningAccountAndPermissionMode() async throws {
        let home = try home(), runner = RecoveryRunner(), table = RecoveryTable(); await table.set([])
        let engine = try engine(home, runner: runner, table: table)
        let accounts = ClaudeAccounts(home: home), owner = try accounts.add("Work"), other = try accounts.add("Personal")
        try accounts.select(other)
        var session = dead(); session.account = owner.name; session.recoveryEvidence?.permissionMode = "acceptEdits"
        await tick(engine, rows: [session], at: now)
        await assertOnlyResumes(runner, count: 1)
        let environment = await runner.environments.first, args = await runner.calls.first
        XCTAssertEqual(environment?["CLAUDE_CONFIG_DIR"], owner.configDirectory(home: home)?.path)
        XCTAssertEqual(Array(args!.suffix(2)), ["--permission-mode", "acceptEdits"])
    }
    func testFinalAssistantAndWrapUpAreIdleButPendingToolPreventsCleanEnd() {
        for message: [String: Any] in [["content": "Completed.", "stop_reason": "end_turn"], ["content": "Completed."]] {
            var evidence = SessionRecoveryEvidence()
            evidence.observe(["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: now), "message": message], at: now)
            XCTAssertTrue(evidence.cleanlyEnded)
            evidence.openTools = ["pending"]; evidence.transcriptTools = ["pending"]
            XCTAssertFalse(evidence.cleanlyEnded)
        }
        var evidence = SessionRecoveryEvidence()
        evidence.observe(["type": "result", "timestamp": ISO8601DateFormatter().string(from: now), "result": "Completed."], at: now)
        XCTAssertNil(evidence.lastGrowthAt)
        XCTAssertFalse(evidence.cleanlyEnded)
    }
    func testUserTurnsExcludeToolResultsAndNonConversationLedger() {
        var evidence = SessionRecoveryEvidence()
        evidence.observe(["type": "user", "timestamp": ISO8601DateFormatter().string(from: now), "message": ["content": "Continue the task."]], at: now)
        XCTAssertEqual(evidence.lastUserTurnAt, now)
        evidence.observe(["type": "user", "timestamp": ISO8601DateFormatter().string(from: now), "message": ["content": [["type": "tool_result", "tool_use_id": "fixture", "content": "result"]]]], at: now.addingTimeInterval(1))
        evidence.observe(["type": "artifact-autoreact-ledger", "message": ["role": "user", "content": "metadata"]], at: now.addingTimeInterval(2))
        XCTAssertEqual(evidence.lastUserTurnAt, now)
        XCTAssertEqual(evidence.lastGrowthAt, now.addingTimeInterval(1))
    }
    func testProcessParsingCapturesSeatAndRemoteControl() throws {
        let process = try XCTUnwrap(SessionProcess.parse(pid: 100, arguments: ["claude", "--resume", id, "--remote-control"], environment: ["PULSAR_SEAT": "orchestrator"]))
        XCTAssertEqual(process.seat, "orchestrator"); XCTAssertTrue(process.remoteControl)
    }
    func testRecoveryDefaultsOffInFreshPreferences() throws {
        let suite = "fixture-" + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: StallRecovery.setting))
    }
    func testEligibilityWindowCappedAtHour() {
        XCTAssertEqual(SessionRecoveryEvidence.boundedWindow(7200), 3600)
        XCTAssertEqual(SessionRecoveryEvidence.boundedWindow(.infinity), 3600)
    }
    @MainActor
    func testLatestConversationControlsPendingAndAgesDespiteFreshLedgerWrites() async throws {
        for pending in [false, true] {
            let home = try home(), feedNow = Date()
            let old = feedNow.addingTimeInterval(-601)
            let stamp = ISO8601DateFormatter().string(from: old)
            let file = home.appendingPathComponent(".claude/projects/fixture/" + id + ".jsonl")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var records: [[String: Any]] = [
                ["type": "agent-name", "agentName": "Fixture session"],
                ["type": "assistant", "timestamp": stamp, "message": ["content": [
                    ["type": "tool_use", "id": "fixture-call", "name": "Bash", "input": ["command": "echo ready"]]]]]
            ]
            if !pending {
                records += [
                    ["type": "user", "timestamp": stamp, "message": ["content": [
                        ["type": "tool_result", "tool_use_id": "fixture-call", "content": "ready"]]]],
                    ["type": "assistant", "timestamp": stamp, "message": ["content": "Completed the task."]]
                ]
            }
            func append(_ entries: [[String: Any]]) throws {
                if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
                let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                try handle.seekToEnd()
                for entry in entries {
                    var data = try JSONSerialization.data(withJSONObject: entry); data.append(10)
                    try handle.write(contentsOf: data)
                }
                try FileManager.default.setAttributes([.modificationDate: feedNow], ofItemAtPath: file.path)
            }
            var ledger: [[String: Any]] = (0..<4).map { _ in
                ["type": "artifact-autoreact-ledger", "padding": String(repeating: "x", count: 20_000)]
            }
            ledger += [
                ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "untimed", "name": "Bash"]]]],
                ["type": "system", "timestamp": ISO8601DateFormatter().string(from: feedNow), "message": ["role": "assistant", "content": "Metadata"]]
            ]
            try append(records + ledger)
            let process = SessionProcess(pid: 100, kind: .claude, sessionID: id, headless: true)
            let live = LiveSessions(home: home, minRefreshInterval: 0, processProvider: { [process] })
            let runner = RecoveryRunner(), table = RecoveryTable()
            let engine = try engine(home, runner: runner, table: table)
            let permissions = PermissionCenter(home: home)
            for pass in 0..<2 {
                if pass == 1 { try append(ledger) }
                await live.refresh(now: feedNow)
                let snapshot = await live.snapshot(now: feedNow)
                let session = try XCTUnwrap(snapshot.sessions.first { $0.cliSessionId == id })
                let evidence = try XCTUnwrap(session.recoveryEvidence)
                XCTAssertEqual(evidence.pendingTranscriptTools, pending ? ["fixture-call"] : [])
                XCTAssertEqual(evidence.lastGrowthAt?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 1)
                XCTAssertEqual(RecentTranscripts.lastActivity(in: file)?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 1)
                let index = SessionFileIndex(root: home.appendingPathComponent(".claude/projects"), kind: .transcripts)
                XCTAssertTrue(RecentTranscripts.activeCliIDs(candidates: [id], now: feedNow, index: index).isEmpty)
                XCTAssertFalse(evidence.realPermissionPrompt)
                permissions.observe(snapshot)
                XCTAssertTrue(permissions.pending.isEmpty)
                await engine.tick(sessions: snapshot.sessions, launched: [id], now: feedNow, manualID: id)
                await engine.waitForRecoveries()
                let cards = await engine.cards
                XCTAssertEqual(cards.map(\.cause), pending ? [.hungTool] : [])
                XCTAssertTrue(cards.allSatisfy { !$0.canResume && !$0.canStop })
                await assertOnlyResumes(runner, count: 0)
                if !pending {
                    XCTAssertTrue(evidence.cleanlyEnded); XCTAssertEqual(session.state, .idle)
                    XCTAssertNil(session.pendingToolCall)
                }
            }
            let kills = await table.killed; XCTAssertTrue(kills.isEmpty)
            await live.stop()
            // With no live owner, fresh file dates cannot bring the old session back.
            let dormant = LiveSessions(home: home, minRefreshInterval: 0, processProvider: { [] })
            await dormant.refresh(now: feedNow)
            let dormantSnapshot = await dormant.snapshot(now: feedNow)
            XCTAssertTrue(dormantSnapshot.live.isEmpty)
            await dormant.stop()
        }
    }

    func testOnlyTimedUserAndAssistantEntriesCanReplacePendingState() {
        var evidence = SessionRecoveryEvidence()
        let stamp = ISO8601DateFormatter().string(from: now)
        let tool: [String: Any] = ["content": [["type": "tool_use", "id": "current", "name": "Bash"]]]
        evidence.observe(["type": "assistant", "timestamp": stamp, "message": tool], at: now)
        for type in ["artifact-autoreact-ledger", "system", "result", "session_end"] {
            evidence.observe(["type": type, "timestamp": stamp, "message": ["role": "assistant", "content": "Completed."]], at: now.addingTimeInterval(1))
        }
        evidence.observe(["type": "assistant", "message": ["content": "Completed."]], at: now.addingTimeInterval(2))
        XCTAssertEqual(evidence.pendingTranscriptTools, ["current"])
        XCTAssertEqual(evidence.lastGrowthAt, now)
        XCTAssertEqual(evidence.loop?.lastObservedAt, now)
        evidence.hook("PostToolUse", body: ["tool_use_id": "current"], at: now.addingTimeInterval(2))
        XCTAssertEqual(evidence.pendingTranscriptTools, ["current"], "Hooks cannot resolve a transcript call")
        // Even an unmatched historical call cannot survive a later conversation entry.
        evidence.observe(["type": "assistant", "timestamp": stamp, "message": ["content": "Completed."]], at: now.addingTimeInterval(3))
        XCTAssertTrue(evidence.pendingTranscriptTools.isEmpty)
        XCTAssertTrue(evidence.cleanlyEnded)
        evidence.observe(["type": "assistant", "message": tool], at: now.addingTimeInterval(4))
        XCTAssertTrue(evidence.pendingTranscriptTools.isEmpty)
        XCTAssertTrue(evidence.cleanlyEnded)
    }

    func testLiveFeedIgnoresFreshMtimeAndUntimedLedgerAfterFourteenHourFinal() async throws {
        let home = try home(), feedNow = Date(), old = Date().addingTimeInterval(-14 * 3600)
        let process = SessionProcess(pid: 100, kind: .claude, sessionID: id, headless: true)
        let live = LiveSessions(home: home, minRefreshInterval: 0, processProvider: { [process] })
        let file = home.appendingPathComponent(".claude/projects/fixture/" + id + ".jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let records: [[String: Any]] = [
            ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: old), "message": ["content": "Completed.", "stop_reason": "end_turn"]],
            ["type": "artifact-autoreact-ledger", "padding": String(repeating: "x", count: 70_000), "message": ["role": "assistant", "content": [["type": "tool_use", "id": "metadata", "name": "Bash"]]]],
            ["type": "artifact-autoreact-ledger", "timestamp": ISO8601DateFormatter().string(from: feedNow)]
        ]
        var data = Data()
        for record in records { data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10) }
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: feedNow], ofItemAtPath: file.path)
        await live.refresh(now: feedNow)
        let snapshot = await live.snapshot(now: feedNow)
        let session = try XCTUnwrap(snapshot.sessions.first { $0.cliSessionId == id })
        XCTAssertEqual(session.recoveryEvidence?.lastGrowthAt?.timeIntervalSince1970 ?? 0, old.timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(session.recoveryEvidence?.cleanlyEnded == true)
        XCTAssertEqual(session.state, .idle)
        let runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        await engine.tick(sessions: snapshot.sessions, launched: [id], now: feedNow, manualID: id)
        await engine.waitForRecoveries()
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
        await live.stop()
    }
    func testSanitisedActionsReplayNeverActsOnDormantSessionsOrEitherSeat() async throws {
        struct Replay: Decodable {
            struct Event: Decodable {
                var seconds: Double; var session: String; var event: String; var cause: String
                var noProgress: Bool; var scopeDrift: Bool; var monitoring: Bool; var signals: [String]
            }
            var schema: Int; var sourceEvents: Int; var dormant: [String]; var seat: String; var events: [Event]
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/recovery-actions-sanitised.json")
        let data = try Data(contentsOf: file), fixture = try JSONDecoder().decode(Replay.self, from: data)
        XCTAssertEqual(fixture.schema, 1); XCTAssertEqual(fixture.events.count, 1368)
        XCTAssertEqual(fixture.events.count, fixture.sourceEvents); XCTAssertEqual(fixture.dormant.count, 3)
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in ["/", "://", "actions.log", "permission-feed.jsonl", "api.github.com"] { XCTAssertFalse(text.contains(forbidden)) }
        // The log records detector output, not transcripts. Finished/dormant state comes
        // from the incident report; loop/monitoring flags are projected to generic inputs.
        for seatKey in ["chiefOfStaffSessionId", "commandCentreSessionId"] {
            let home = try home(), runner = RecoveryRunner(), table = RecoveryTable()
            let engine = try engine(home, runner: runner, table: table)
            let config = home.appendingPathComponent(".claude/command-centre.json")
            try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: [seatKey: fixture.seat]).write(to: config)
            var dormantSeen = Set<String>(), seatSeen = 0
            for event in fixture.events {
                let at = now.addingTimeInterval(event.seconds)
                var evidence = SessionRecoveryEvidence()
                evidence.lastGrowthAt = fixture.dormant.contains(event.session) ? at.addingTimeInterval(-14 * 3600) : nil
                evidence.turnEnded = fixture.dormant.contains(event.session)
                evidence.unfinishedPlan = true; evidence.backgroundJobs = ["generic-job"]
                // Stale detector labels must not fabricate permission/tool state.
                evidence.permissionPending = event.cause == RecoveryCause.permission.rawValue
                var replayLoop = SessionLoopEvidence()
                replayLoop.lastObservedAt = at; replayLoop.lastProgressAt = at.addingTimeInterval(-1000)
                replayLoop.events = (0..<8).map { .init(at: at.addingTimeInterval(Double($0 - 10)), text: "generic event", tokens: event.noProgress ? 3000 : 0) }
                replayLoop.observations = (0..<5).map { .init(at: at.addingTimeInterval(Double($0 - 10)), identity: "generic call",
                    failure: event.signals.contains("repeatedFailure") ? "generic error" : nil,
                    test: event.signals.contains("failingTest") ? "generic test" : nil,
                    read: event.signals.contains("repeatedRead") ? "generic read" : nil,
                    poll: event.signals.contains("polling"), paths: [], tool: "Read") }
                if fixture.dormant.contains(event.session) || event.session == fixture.seat { evidence.loop = replayLoop }
                var session = LiveSession(id: event.session, cliSessionId: event.session, title: "Replay session",
                    startedAt: at.addingTimeInterval(-15 * 3600), lastActivityAt: at, isRunning: true, isHeadless: true, cliPID: 100, recoveryEvidence: evidence)
                session.state = .waiting_on_user
                if event.session == fixture.seat {
                    seatSeen += 1
                    session.recoveryEvidence?.turnEnded = false
                    session.recoveryEvidence?.lastGrowthAt = at.addingTimeInterval(-700)
                    session.recoveryEvidence?.openTools = ["generic-pending"]
                    if event.monitoring {
                        var loop = SessionLoopEvidence()
                        loop.observations = (0..<3).map { .init(at: at.addingTimeInterval(Double($0 - 10)), identity: "monitor", poll: false, paths: [], tool: "Read") }
                        loop.lastObservedAt = at
                        session.recoveryEvidence?.loop = loop
                    }
                } else if fixture.dormant.contains(event.session) { dormantSeen.insert(event.session) }
                await engine.tick(sessions: [session], launched: [event.session], now: at, manualID: event.session)
                await engine.waitForRecoveries()
            }
            XCTAssertEqual(dormantSeen, Set(fixture.dormant)); XCTAssertGreaterThan(seatSeen, 0)
            let calls = await runner.calls, starts = await runner.starts, killed = await table.killed
            XCTAssertTrue(calls.isEmpty); XCTAssertEqual(starts, 0); XCTAssertTrue(killed.isEmpty)
        }
    }
    func testProcessDiscoveryWitnessesMidTurnDeathButNeverCleanExit() async throws {
        actor Processes {
            var rows: [SessionProcess]
            init(_ rows: [SessionProcess]) { self.rows = rows }
            func snapshot() -> [SessionProcess] { rows }
            func clear() { rows = [] }
        }
        for clean in [false, true] {
            let home = try home(), at = Date()
            let processes = Processes([SessionProcess(pid: 100, kind: .claude, sessionID: id, headless: true)])
            let live = LiveSessions(home: home, minRefreshInterval: 0, processProvider: { await processes.snapshot() })
            let file = home.appendingPathComponent(".claude/projects/fixture/" + id + ".jsonl")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let message: [String: Any] = clean ? ["content": "Completed.", "stop_reason": "end_turn"]
                : ["content": [["type": "tool_use", "id": "pending", "name": "Bash", "input": ["command": "fixture-tool"]]]]
            var data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: at.addingTimeInterval(-2000)), "message": message])
            data.append(10); try data.write(to: file)
            await live.refresh(now: at)
            await processes.clear()
            await live.refresh(now: at.addingTimeInterval(1))
            let session = await live.snapshot(now: at.addingTimeInterval(1)).sessions.first { $0.cliSessionId == id }
            let evidence = try XCTUnwrap(session?.recoveryEvidence)
            XCTAssertEqual(evidence.processDiedAt, clean ? nil : at.addingTimeInterval(1))
            XCTAssertEqual(evidence.cleanlyEnded, clean)
            await live.stop()
        }
    }
    func testReplacementOwnerAndUnavailableTelemetryNeverResume() async throws {
        for available in [false, true] {
            let home = try home(), runner = RecoveryRunner()
            let engine = StallRecovery(home: home, cli: try cli(home, runner: runner), enabled: { true }, table: { [] },
                owners: { available ? [SessionProcess(pid: 200, kind: .claude, sessionID: self.id, headless: true)] : nil })
            await tick(engine, rows: [dead()], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
        }
    }
    func testProtectedUserTurnOrCleanCompletionArrivingDuringRecoveryDefers() async throws {
        for variant in 0..<3 {
            let home = try home(), runner = RecoveryRunner(), original = dead()
            var changed = original
            if variant == 0 { changed.recoveryEvidence?.lastUserTurnAt = now }
            if variant == 1 { changed.recoveryEvidence?.turnEnded = true; changed.recoveryEvidence?.openTools = []; changed.recoveryEvidence?.transcriptTools = [] }
            if variant == 2 { changed.remoteControl = true }
            let final = changed
            let engine = StallRecovery(home: home, cli: try cli(home, runner: runner), latestSessions: { [final] }, enabled: { true }, table: { [] }, owners: { [] })
            await tick(engine, rows: [original], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
        }
    }
    func testColdTranscriptRetainsRecentUserOutsideBoundedTail() async throws {
        let home = try home(), at = Date()
        let process = SessionProcess(pid: 100, kind: .claude, sessionID: id, headless: true)
        let live = LiveSessions(home: home, minRefreshInterval: 0, processProvider: { [process] })
        let file = home.appendingPathComponent(".claude/projects/fixture/" + id + ".jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        let records: [[String: Any]] = [
            ["type": "user", "timestamp": ISO8601DateFormatter().string(from: at.addingTimeInterval(-60)), "message": ["content": "Investigate the task."]],
            ["type": "artifact-autoreact-ledger", "padding": String(repeating: "x", count: 70_000)],
            ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: at), "message": ["content": [["type": "tool_use", "id": "pending", "name": "Bash", "input": ["command": "fixture-command"]]]]]
        ]
        for record in records { data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10) }
        try data.write(to: file)
        await live.refresh(now: at)
        let snapshot = await live.snapshot(now: at)
        let session = try XCTUnwrap(snapshot.sessions.first { $0.cliSessionId == id })
        XCTAssertEqual(session.recoveryEvidence?.lastUserTurnAt?.timeIntervalSince1970 ?? 0, at.addingTimeInterval(-60).timeIntervalSince1970, accuracy: 1)
        XCTAssertTrue(StallRecovery.protected(session, sessions: snapshot.sessions, now: at, home: home))
        await live.stop()
    }
}
