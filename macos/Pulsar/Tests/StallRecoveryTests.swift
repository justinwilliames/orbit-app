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
        StallRecovery(home: home, cli: try cli(home, runner: runner), timeout: 2, enabled: { enabled },
            table: { await table.snapshot() }, terminate: { await table.kill($0) })
    }
    private func row(_ evidence: SessionRecoveryEvidence, running: Bool = false) -> LiveSession {
        var row = LiveSession(id: id, cliSessionId: id, title: "Orchestrator", startedAt: now.addingTimeInterval(-2000), lastActivityAt: now.addingTimeInterval(-1000))
        row.state = .thinking
        row.recoveryEvidence = evidence; row.recoveryEvidence?.cwd = evidence.cwd ?? FileManager.default.temporaryDirectory.path; row.recoveryEvidence?.lastGrowthAt = evidence.lastGrowthAt ?? now.addingTimeInterval(-1000)
        row.isRunning = running; row.cliPID = 100
        return row
    }
    private func plan() -> SessionRecoveryEvidence {
        var e = SessionRecoveryEvidence(); e.unfinishedPlan = true; e.turnEnded = true; e.openTools = ["pending"]; return e
    }
    private func tick(_ engine: StallRecovery, rows: [LiveSession], at: Date, manual: String? = nil) async {
        if rows.allSatisfy({ !$0.isRunning }) {
            // Establish a stable process CPU sample before the idle interval.
            await engine.tick(sessions: rows, launched: [id], now: at.addingTimeInterval(-3))
            await engine.waitForRecoveries()
        }
        await engine.tick(sessions: rows, launched: [id], now: at, manualID: manual)
        await engine.waitForRecoveries()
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

    func testProviderWorkerCannotBeResumedAsClaudeSession() async throws {
        let home = try home(), runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        var worker = row(plan())
        worker.modelRoute = ModelRoute(provider: .codex, model: "gpt-6.1-sol", label: "Sol", effort: "medium", why: "precise coding")
        XCTAssertFalse(StallRecovery.canResume(worker, sessions: [worker], launched: [id], now: now))
        await tick(engine, rows: [worker], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards
        XCTAssertTrue(cards.isEmpty)
    }

    func testRecoveryRetainsOwningAccountAfterSelectionChanges() async throws {
        let home = try home(), runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        let accounts = ClaudeAccounts(home: home)
        let owner = try accounts.add("Work")
        let other = try accounts.add("Personal")
        try accounts.select(other)
        var session = row(plan()); session.account = owner.name
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 1)
        let environment = await runner.environments.first
        XCTAssertEqual(environment?["CLAUDE_CONFIG_DIR"], owner.configDirectory(home: home)?.path)
        XCTAssertNil(environment?["CLAUDECODE"])
    }

    func testUsageLimitResumesSameSessionAtResetPlusTwoMinutes() async throws {
        let home = try home(), runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        var e = SessionRecoveryEvidence()
        let reset = now.addingTimeInterval(30)
        e.observeOutput("You've hit your limit · resets " + ISO8601DateFormatter().string(from: reset), at: now)
        XCTAssertEqual(e.resetAt, reset)
        var session = row(e); session.recoveryEvidence?.permissionMode = "acceptEdits"
        await tick(engine, rows: [session], at: now)
        await tick(engine, rows: [session], at: reset.addingTimeInterval(119))
        await assertOnlyResumes(runner, count: 0)
        await tick(engine, rows: [session], at: reset.addingTimeInterval(120))
        await assertOnlyResumes(runner, count: 1)
        let args = await runner.calls[0]
        XCTAssertEqual(Array(args.suffix(2)), ["--permission-mode", "acceptEdits"])
        let log = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/actions.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("recovery_detected")); XCTAssertTrue(log.contains("recovery_intent")); XCTAssertTrue(log.contains("Resumed"))
    }
    func testLimitWithoutResetRequiresManualResume() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = SessionRecoveryEvidence(); e.observeOutput("Usage limit reached", at: now)
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 0)
        await tick(engine, rows: [row(e)], at: now, manual: id)
        await assertOnlyResumes(runner, count: 1)
    }
    func testResetClockUnderstandsTimezoneAndNoon() {
        let parsed = SessionRecoveryEvidence.resetTime("You've hit your limit · resets 12:30pm (UTC)", now: now)
        let date = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: parsed!)
        XCTAssertEqual(date.hour, 12); XCTAssertEqual(date.minute, 30)
    }
    func testEndedSessionNeverResumesAutomaticallyOrViaRecoveryClick() async throws {
        for enabled in [false, true] {
            let runner = RecoveryRunner(), table = RecoveryTable()
            await table.set([])
            let engine = try engine(home(), runner: runner, table: table, enabled: enabled)
            var e = plan(); e.exited = true; e.exitStatus = 139; e.exitAt = now.addingTimeInterval(-60)
            var session = row(e); session.cliPID = nil; session.state = .ended
            await tick(engine, rows: [session], at: now)
            await tick(engine, rows: [session], at: now, manual: id)
            await assertOnlyResumes(runner, count: 0)
            let cards = await engine.cards
            XCTAssertEqual(cards.count, 1); XCTAssertEqual(cards.first?.cause, .endedSession)
            XCTAssertEqual(cards.first?.detail, "Session ended; Resume?")
            XCTAssertEqual(cards.first?.canResume, false)
        }
    }
    func testFortyThousandMinuteIdleSessionIsNeverCandidateEvenIfMarkedRunning() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable()
        await table.set([])
        let engine = try engine(home(), runner: runner, table: table)
        var session = row(plan(), running: true)
        session.lastActivityAt = now.addingTimeInterval(-40_000 * 60)
        session.recoveryEvidence?.lastGrowthAt = session.lastActivityAt
        session.recoveryEvidence?.observeOutput("Usage limit reached", at: session.lastActivityAt)
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards, labels = await engine.labels
        XCTAssertTrue(cards.isEmpty); XCTAssertTrue(labels.isEmpty)
    }
    func testLimitMustBeRecentAndClosedLimitIsOnlyACard() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = SessionRecoveryEvidence()
        e.observeOutput("Usage limit reached", at: now.addingTimeInterval(-3601))
        await tick(engine, rows: [row(e)], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        var closed = row(e); closed.cliPID = nil; closed.state = .ended
        closed.recoveryEvidence?.observeOutput("Usage limit reached", at: now.addingTimeInterval(-60))
        await tick(engine, rows: [closed], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let card = await engine.cards.first
        XCTAssertEqual(card?.cause, .endedSession)
    }
    func testFinishedTurnWithLeftoverPlanIsNeverCandidateEvenWithLivePID() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = plan(); e.openTools = []
        await tick(engine, rows: [row(e)], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards
        XCTAssertTrue(cards.isEmpty)
    }
    func testIdleSessionWithLivePIDIsNotCandidate() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan()); session.state = .idle
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards
        XCTAssertTrue(cards.isEmpty)
    }
    func testRecoveryNeverInheritsAnUnrelatedWorkingDirectory() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan()); session.recoveryEvidence?.cwd = nil; session.cwd = nil
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let error = await engine.error
        XCTAssertTrue(error?.contains("working directory") == true)
    }
    func testEligibilityWindowIsConfigurableAndCappedAtSixtyMinutes() {
        var e = SessionRecoveryEvidence(); e.lastGrowthAt = now.addingTimeInterval(-1801)
        XCTAssertFalse(e.eligible(now: now, window: 1800, liveProcess: false))
        XCTAssertTrue(e.eligible(now: now, window: 3600, liveProcess: false))
        e.lastGrowthAt = now.addingTimeInterval(-3601)
        XCTAssertFalse(e.eligible(now: now, window: 100_000, liveProcess: false))
        XCTAssertTrue(e.eligible(now: now, window: 1800, liveProcess: true))
    }
    func testHungToolOnlyTerminatesDescendantsAndNeverOwningCLI() async throws {
        let table = RecoveryTable(), runner = RecoveryRunner(), engine = try engine(home(), runner: runner, table: table)
        await table.set([.init(pid: 100, parent: 1, identity: "root", cpu: 1), .init(pid: 101, parent: 100, identity: "swift-test", cpu: 1),
            .init(pid: 102, parent: 101, identity: "xctest", cpu: 1), .init(pid: 200, parent: 1, identity: "other", cpu: 0),
            .init(pid: 201, parent: 200, identity: "other-codex", cpu: 0)])
        var e = SessionRecoveryEvidence(); e.openTools = ["call"]
        let session = row(e, running: true)
        await tick(engine, rows: [session], at: now)
        await tick(engine, rows: [session], at: now.addingTimeInterval(3))
        let killed = await table.killed
        XCTAssertEqual(killed, [102, 101]); await assertOnlyResumes(runner, count: 1)
    }
    func testBusyButQuietChildCPUResetsHungTimer() async throws {
        let table = RecoveryTable(), runner = RecoveryRunner(), engine = try engine(home(), runner: runner, table: table)
        var e = SessionRecoveryEvidence(); e.openTools = ["call"]
        let session = row(e, running: true)
        for offset in [0.0, 3, 6, 9] {
            await table.set([.init(pid: 100, parent: 1, identity: "root", cpu: 0), .init(pid: 101, parent: 100, identity: "build", cpu: offset)])
            await tick(engine, rows: [session], at: now.addingTimeInterval(offset))
        }
        await assertOnlyResumes(runner, count: 0)
        let cards = await engine.cards; XCTAssertTrue(cards.isEmpty)
    }
    func testTranscriptGrowthIncludingUntimedWritesResetsTimer() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan())
        for offset in [0.0, 3, 6] {
            session.recoveryEvidence?.lastGrowthAt = now.addingTimeInterval(offset)
            await tick(engine, rows: [session], at: now.addingTimeInterval(offset))
        }
        await assertOnlyResumes(runner, count: 0)
    }
    func testPermissionPromptIsCardOnlyEvenForManualResume() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = plan(); e.hook("PermissionRequest", body: [:], at: now.addingTimeInterval(-100))
        await tick(engine, rows: [row(e)], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let card = await engine.cards.first
        XCTAssertEqual(card?.cause, .permission); XCTAssertEqual(card?.canResume, false)
    }
    func testBackgroundJobResumesOnlyAfterTurnEndedAndIdle() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = SessionRecoveryEvidence(); e.backgroundJobs = ["task-1"]
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 0)
        e.turnEnded = true
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 1)
        let card = await engine.cards.first; XCTAssertEqual(card?.cause, .backgroundJob)
    }
    func testActiveUnfinishedPlanWithPendingToolCanRecover() async throws {
        for overnight in [false, true] {
            let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
            var e = plan(); e.unfinishedPlan = !overnight; e.overnightPlan = overnight
            await tick(engine, rows: [row(e)], at: now)
            await assertOnlyResumes(runner, count: 1)
            let card = await engine.cards.first; XCTAssertEqual(card?.cause, .unfinishedPlan)
        }
    }
    func testCompletedPlanAndNormalIdleNeverResume() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = SessionRecoveryEvidence()
        e.observe(["type": "assistant", "message": ["content": "The usage limit detector is implemented; tests cover usage limit reached messages.", "stop_reason": "end_turn"]], at: now)
        XCTAssertNil(e.limitMessage)
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 0)
    }
    func testOffDetectsWithoutAutomaticActionAndManualClickResumes() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner, enabled: false)
        await tick(engine, rows: [row(plan())], at: now)
        await assertOnlyResumes(runner, count: 0)
        let card = await engine.cards.first; XCTAssertEqual(card?.canResume, true)
        await tick(engine, rows: [row(plan())], at: now, manual: id)
        await assertOnlyResumes(runner, count: 1)
    }
    func testCooldownAndThreeFailedResumesPersistAcrossRestart() async throws {
        let home = try home(), runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        await runner.configure(status: 1)
        let session = row(plan())
        await tick(engine, rows: [session], at: now)
        await tick(engine, rows: [session], at: now.addingTimeInterval(899))
        await assertOnlyResumes(runner, count: 1)
        let restarted = try self.engine(home, runner: runner)
        await tick(restarted, rows: [session], at: now.addingTimeInterval(900))
        await tick(restarted, rows: [session], at: now.addingTimeInterval(1800))
        await tick(restarted, rows: [session], at: now.addingTimeInterval(2700), manual: id)
        await assertOnlyResumes(runner, count: 3)
        let card = await restarted.cards.first
        XCTAssertEqual(card?.stuck, true); XCTAssertTrue(card?.detail.contains("Stuck") == true)
    }
    func testActiveDesktopGuardAlsoAppliesToPulsarLaunchedSession() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(plan()); session.id = "local_" + id; session.lastActivityAt = now
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        XCTAssertFalse(StallRecovery.canResume(session, sessions: [], launched: [], now: now))
        session.lastActivityAt = now.addingTimeInterval(-600)
        XCTAssertTrue(StallRecovery.canResume(session, sessions: [session], launched: [], now: now))
        session.id = "desktop-seat"; session.isHeadless = false; session.lastActivityAt = now
        XCTAssertFalse(StallRecovery.canResume(session, sessions: [session], launched: [id], now: now))
        session.isHeadless = true
        XCTAssertTrue(StallRecovery.canResume(session, sessions: [session], launched: [id], now: now))
        session.lastActivityAt = .distantPast
        XCTAssertFalse(StallRecovery.canResume(session, sessions: [session], launched: [], now: now))
    }
    func testUnsafePermissionModeNeverRunsOrKills() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable(), engine = try engine(home(), runner: runner, table: table)
        var e = plan(); e.permissionMode = "bypassPermissions"
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 0)
        let killed = await table.killed; XCTAssertTrue(killed.isEmpty)
    }
    func testTranscriptTracksToolsPlansBackgroundCompletionAndLimit() {
        var e = SessionRecoveryEvidence()
        e.observe(["type": "assistant", "message": ["content": [["type": "tool_use", "id": "bg", "name": "Bash", "input": ["run_in_background": true]]]]], at: now)
        XCTAssertEqual(e.openTools, ["bg"]); XCTAssertEqual(e.backgroundJobs, ["bg"])
        e.observe(["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "bg"]]], "toolUseResult": ["task_id": "task-1"]], at: now)
        XCTAssertTrue(e.openTools.isEmpty); XCTAssertEqual(e.backgroundJobs, ["task-1"])
        e.observe(["type": "user", "message": ["content": "<task-notification><task-id>task-1</task-id><status>completed</status></task-notification>"]], at: now)
        XCTAssertTrue(e.backgroundJobs.isEmpty)
        e.tool("update_plan", id: "plan", input: ["plan": [["status": "pending"]]])
        XCTAssertTrue(e.unfinishedPlan)
        e.tool("update_plan", id: "plan", input: ["plan": [["status": "completed"]]])
        XCTAssertFalse(e.unfinishedPlan)
        e.observe(["type": "result", "result": "You've hit your limit · resets 5pm (UTC)"], at: now)
        XCTAssertNotNil(e.resetAt); XCTAssertTrue(e.turnEnded)
    }
    func testLiveFeedKeepsRecoveryEvidencePastLiveWindowAndReadsCLIExit() async throws {
        let home = try home(), live = LiveSessions(home: home)
        let record = LaunchedSession(requestId: "fixture", sessionId: id, title: "Orchestrator", startedAt: now)
        await live.recordLaunched(record)
        await live.hook("PreToolUse", body: ["session_id": id, "tool_name": "Bash", "tool_use_id": "open"], now: now)
        await live.hook("SessionEnd", body: ["session_id": id], now: now)
        let log = home.appendingPathComponent(".claude/pulsar/session-requests/fixture.cli.log")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Usage limit reached; resets 5pm (UTC)".utf8).write(to: log)
        try JSONSerialization.data(withJSONObject: ["status": 1]).write(to: log.appendingPathExtension("exit.json"))
        await live.refresh(now: now.addingTimeInterval(1201))
        let session = await live.snapshot(now: now.addingTimeInterval(1201)).sessions.first { $0.id == id }
        XCTAssertEqual(session?.recoveryEvidence?.openTools, ["open"])
        XCTAssertEqual(session?.recoveryEvidence?.exited, true)
        XCTAssertEqual(session?.recoveryEvidence?.exitStatus, 1)
        XCTAssertNotNil(session?.recoveryEvidence?.limitMessage)
        await live.stop()
    }
    func testPIDReuseBeforeActionDefersWithoutKillingOrResuming() async throws {
        let table = RecoveryTable(), runner = RecoveryRunner(), engine = try engine(home(), runner: runner, table: table)
        let original = [RecoveryProcess(pid: 100, parent: 1, identity: "original", cpu: 1), .init(pid: 101, parent: 100, identity: "child", cpu: 0)]
        await table.set(original)
        await table.replaceOnRead(3, with: [.init(pid: 100, parent: 1, identity: "reused", cpu: 0), .init(pid: 101, parent: 100, identity: "unrelated", cpu: 0)])
        var e = SessionRecoveryEvidence(); e.openTools = ["call"]
        await tick(engine, rows: [row(e, running: true)], at: now)
        await tick(engine, rows: [row(e, running: true)], at: now.addingTimeInterval(3))
        await assertOnlyResumes(runner, count: 0)
        let killed = await table.killed; XCTAssertTrue(killed.isEmpty)
    }
    func testPermissionOrStopArrivingAfterDetectionDefersRecovery() async throws {
        for stopped in [false, true] {
            let home = try home(), runner = RecoveryRunner()
            var waiting = row(plan())
            waiting.recoveryEvidence?.permissionPending = !stopped
            waiting.recoveryEvidence?.intentionallyStopped = stopped
            let latest = [waiting]
            let engine = StallRecovery(home: home, cli: try cli(home, runner: runner), timeout: 2,
                latestSessions: { latest }, enabled: { true }, table: { [RecoveryProcess(pid: 100, parent: 1, identity: "fixture-cli", cpu: 0)] })
            await tick(engine, rows: [row(plan())], at: now)
            await assertOnlyResumes(runner, count: 0)
            let log = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/actions.log"), encoding: .utf8)
            XCTAssertTrue(log.contains("recovery_deferred"))
        }
    }
    func testExplicitWaitingStateWithoutTranscriptIsStillCardOnly() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var session = row(SessionRecoveryEvidence()); session.recoveryEvidence = nil; session.state = .waiting_on_user
        await tick(engine, rows: [session], at: now, manual: id)
        await assertOnlyResumes(runner, count: 0)
        let card = await engine.cards.first; XCTAssertEqual(card?.cause, .permission)
    }
    func testResumeOutputUsageLimitSurvivesRestartAndSchedulesReset() async throws {
        let home = try home(), runner = RecoveryRunner(), engine = try engine(home, runner: runner)
        let reset = now.addingTimeInterval(1000)
        await runner.configure(status: 1, output: "You've hit your limit · resets " + ISO8601DateFormatter().string(from: reset))
        await tick(engine, rows: [row(plan())], at: now)
        let restarted = try self.engine(home, runner: runner)
        await tick(restarted, rows: [row(plan())], at: reset.addingTimeInterval(119))
        await assertOnlyResumes(runner, count: 1)
        let card = await restarted.cards.first; XCTAssertEqual(card?.cause, .limit)
        await runner.configure(status: 0)
        await tick(restarted, rows: [row(plan())], at: reset.addingTimeInterval(120))
        await assertOnlyResumes(runner, count: 2)
    }
    func testGrantedPermissionClearsOnlyWithNewerToolResult() {
        var e = SessionRecoveryEvidence()
        e.hook("PermissionRequest", body: [:], at: now)
        let result: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "call"]]]]
        e.observe(result, at: now.addingTimeInterval(-1))
        XCTAssertTrue(e.permissionPending)
        e.observe(result, at: now.addingTimeInterval(1))
        XCTAssertFalse(e.permissionPending)
    }
    func testMissingProcessTelemetryCannotProveAHungTool() async throws {
        let runner = RecoveryRunner(), table = RecoveryTable()
        await table.set([])
        let engine = try engine(home(), runner: runner, table: table)
        var e = SessionRecoveryEvidence(); e.openTools = ["call"]
        await tick(engine, rows: [row(e, running: true)], at: now)
        await tick(engine, rows: [row(e, running: true)], at: now.addingTimeInterval(100))
        await assertOnlyResumes(runner, count: 0)
    }
    func testDeliberateStopNeverRecovers() async throws {
        let runner = RecoveryRunner(), engine = try engine(home(), runner: runner)
        var e = plan(); e.intentionallyStopped = true; e.exitStatus = 137
        await tick(engine, rows: [row(e)], at: now)
        await assertOnlyResumes(runner, count: 0)
    }
    func testRecoveryDefaultsOffInFreshPreferences() throws {
        let suite = "recovery-default-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(defaults.bool(forKey: StallRecovery.setting))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // Setup/install code may never opt the user into model turns.
        for path in ["scripts/install-hooks.sh", "scripts/install-pulsar-app.sh", "macos/Pulsar/Sources/Engine/ClaudeIntegrationInstaller.swift"] {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(text.contains(StallRecovery.setting))
        }
    }
}
