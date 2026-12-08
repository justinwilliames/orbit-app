import XCTest
@testable import Pulsar

final class MapTruthTests: XCTestCase {
    private let now = Date()
    private func session(_ id: String, busy: Bool?, state: LiveSession.State = .idle) -> LiveSession {
        var row = LiveSession(id: id, title: "Fixture " + id, startedAt: now, lastActivityAt: now)
        row.live = true; row.isRunning = true; row.processBusy = busy; row.state = state
        return row
    }
    private func ids(_ rows: [LiveSession], seat: String? = nil) -> [String] {
        let flow = RoutingFlowSnapshot(team: seat.map { SessionSource(id: $0, title: "Seat") })
        return LiveMapGraph.rows(flow: flow, live: .init(presentationOf: .init(sessions: rows)), missions: .init(), at: now).map(\.id)
    }
    func testSessionMidTurnStaysHoweverLongItIsSilent() {
        var row = session("a", busy: true); row.lastActivityAt = now.addingTimeInterval(-3600)
        XCTAssertEqual(ids([row]), ["a"])
    }
    func testIdleProcessMatchesAgentsMembership() {
        var row = session("a", busy: false, state: .thinking)
        row.recoveryEvidence = SessionRecoveryEvidence(backgroundJobs: ["old"])
        row.lastTurnEndedAt = now
        XCTAssertEqual(ids([row]), ["a"])
    }
    func testEndedAgentLeavesWhileItsParentLives() {
        var agent = LiveSession(id: "a/agent-1", title: "Agent", startedAt: now, lastActivityAt: now)
        agent.parentId = "a"; agent.state = .ended
        XCTAssertEqual(ids([session("a", busy: true), agent]), ["a"])
        agent.state = .tool; agent.live = true
        XCTAssertEqual(ids([session("a", busy: false), agent]), ["a", "a/agent-1"], "A working agent keeps its idle owner")
    }
    func testExcludedRoutineMatchesAgentsMembership() {
        var row = session("cron", busy: true); row.isExcluded = true; row.live = false
        XCTAssertEqual(ids([row]), [])
        row.processBusy = false
        XCTAssertEqual(ids([row]), [])
    }
    func testIdleSeatHasItsOwnSessionNode() {
        XCTAssertEqual(ids([session("seat", busy: false)], seat: "seat"), ["seat"])
        XCTAssertEqual(ids([session("seat", busy: true)], seat: "seat"), ["seat"])
    }
    func testRegistryStartIsUTCAndCarriesBusy() throws {
        var reading = ProcessReading(pid: 42, parent: 1, name: "claude", identity: "x")
        reading.started = 1_796_073_530 // 30 Nov 2026 21:18:50 UTC
        let process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude"]))
        let raw: [String: Any] = ["pid": 42, "procStart": "Mon Nov 30 21:18:50 2026", "sessionId": "own", "status": "busy"]
        XCTAssertEqual(process.applyingRegistry(raw, processStart: ProcessTable.registryStart(reading)).busy, true)
        XCTAssertNil(process.applyingRegistry(raw, processStart: "Mon Nov 30 21:18:51 2026").busy, "A reused pid is not this process")
    }
    func testSilentAgentDimsButStaysWhileItsAgentsRowIsLive() {
        var agent = LiveSession(id: "a/agent-1", title: "Agent", startedAt: now, lastActivityAt: now)
        agent.parentId = "a"; agent.live = true; agent.state = .thinking
        let owner = session("a", busy: false)
        for (minutes, shown, label) in [(9.0, true, nil), (12, true, "Quiet 12 min"), (29, true, "Quiet 29 min"), (31, true, "Quiet 31 min")] as [(Double, Bool, String?)] {
            agent.lastActivityAt = now.addingTimeInterval(-minutes * 60 - 1)
            XCTAssertEqual(ids([owner, agent]).contains("a/agent-1"), shown, "\(minutes)")
            XCTAssertEqual(agent.quietLabel(now: now), label)
        }
        agent.state = .tool
        XCTAssertTrue(ids([owner, agent]).contains("a/agent-1"), "An open tool call is still running")
        XCTAssertNil(agent.quietLabel(now: now))
    }
    func testHistoryRowsNeverAppear() {
        let history = (0..<900).map { LiveSession(id: "old\($0)", title: "Old", startedAt: now, lastActivityAt: now) }
        XCTAssertEqual(ids([session("a", busy: true)] + history), ["a"])
    }
    /// Layers two and three sit under the agent that started them, and all are on the map.
    func testNestedAgentsKeepTheirStarter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString, folder = root.appendingPathComponent(".claude/projects/fixture/\(id)/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let call: [String: Any] = ["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t", "name": "Agent", "input": [:]]]]]
        let line = try JSONSerialization.data(withJSONObject: call) + Data([10])
        try line.write(to: root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl"))
        // Named so the starter is not read first.
        for (agent, starter, depth) in [("zed", nil, 1), ("mid", "zed", 2), ("abe", "mid", 3), ("lost", "gone", 2)] as [(String, String?, Int)] {
            try line.write(to: folder.appendingPathComponent("agent-\(agent).jsonl"))
            var meta: [String: Any] = ["agentType": "general-purpose", "description": "Fixture \(agent)", "spawnDepth": depth]
            meta["parentAgentId"] = starter
            try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("agent-\(agent).meta.json"))
        }
        var process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--desktop", "--resume", id]))
        process.busy = true
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refresh(); await engine.refresh()
        let rows = LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: await engine.snapshot()), missions: .init())
        func parent(_ agent: String) -> String? { rows.first { $0.id.hasSuffix("/agent-" + agent) }?.parentId.map { $0.components(separatedBy: "/").last! } }
        XCTAssertEqual(rows.filter(\.isAgent).count, 4)
        XCTAssertEqual(parent("mid"), "agent-zed"); XCTAssertEqual(parent("abe"), "agent-mid")
        XCTAssertFalse(parent("zed")?.hasPrefix("agent-") ?? true); XCTAssertFalse(parent("lost")?.hasPrefix("agent-") ?? true)
        await engine.stop()
    }
    /// Justin, 8 Dec 2026: the tasks panel showed Nova's background agents running while the map
    /// showed none. An agent inside one long command writes nothing for many minutes; until the
    /// harness marks its `.meta.json` finished it stays on the map, with its children under it.
    func testUnfinishedBackgroundAgentsStayThroughLongQuietCommands() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString, folder = root.appendingPathComponent(".claude/projects/fixture/\(id)/subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let quiet = Date().addingTimeInterval(-25 * 60), stamp = ISO8601DateFormatter().string(from: quiet)
        let call: [String: Any] = ["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t", "name": "Bash", "input": ["command": "swift test", "description": "Run the full suite"]]]]]
        let line = try JSONSerialization.data(withJSONObject: call) + Data([10])
        let session = root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl")
        try line.write(to: session)
        func write(_ agent: String, starter: String?, finished: Bool?, background: Bool) throws {
            let file = folder.appendingPathComponent("agent-\(agent).jsonl")
            try line.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: quiet], ofItemAtPath: file.path)
            var meta: [String: Any] = ["agentType": "general-purpose", "description": "Nova: fixture \(agent)", "requestShape": background ? "background" : "foreground"]
            meta["parentAgentId"] = starter; meta["finished"] = finished
            try JSONSerialization.data(withJSONObject: meta).write(to: folder.appendingPathComponent("agent-\(agent).meta.json"))
        }
        try write("lead", starter: nil, finished: nil, background: true)
        for n in 1...5 { try write("kid\(n)", starter: "lead", finished: nil, background: false) }
        try write("ci", starter: nil, finished: false, background: true)
        try write("done", starter: nil, finished: true, background: true)
        var process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--desktop", "--resume", id]))
        process.busy = true
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refresh(); await engine.refresh()
        let snapshot = await engine.snapshot()
        let rows = LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: snapshot), missions: .init())
        let agents = rows.filter(\.isAgent).map { $0.id.components(separatedBy: "/").last! }
        XCTAssertEqual(Set(agents), Set(["agent-lead", "agent-ci"] + (1...5).map { "agent-kid\($0)" }), "Every unfinished agent, none finished")
        for n in 1...5 { XCTAssertEqual(rows.first { $0.id.hasSuffix("/agent-kid\(n)") }?.parentId?.components(separatedBy: "/").last, "agent-lead") }
        let states = MapPresence.states(rows, now: Date())
        let lead = try XCTUnwrap(rows.first { $0.id.hasSuffix("/agent-lead") })
        XCTAssertEqual(states[lead.id], .waitingOnAgents(5))
        XCTAssertNil(lead.quietLabel(now: Date()), "Never \"Quiet 25 min\" while the harness says it runs")
        XCTAssertEqual(rows.filter { $0.isAgent && states[$0.id] == .working }.count, 6, "Five children and the CI agent")
        await engine.stop()
    }
    func testOpenAgentWindow() {
        let now = Date()
        var row = LiveSession(id: "s/agent-a", title: "Nova: CI", startedAt: now, lastActivityAt: now.addingTimeInterval(-25 * 60))
        row.parentId = "s"; row.state = .tool
        XCTAssertFalse(row.isLive(at: now), "Without the harness's word, 25 quiet minutes is gone")
        row.agentOpen = true
        XCTAssertTrue(row.isLive(at: now))
        XCTAssertEqual(MapPresence.ownState(row, now: now), .working)
        row.lastActivityAt = now.addingTimeInterval(-LiveSession.openAgentLimit - 1)
        XCTAssertFalse(row.isLive(at: now), "A process that died unmarked still leaves in the end")
        row.lastActivityAt = now; row.state = .ended
        XCTAssertFalse(row.isOpenAgent(at: now))
    }
    /// Transcript records as the CLI writes them.
    func testAgentTranscriptEndings() async throws {
        let endings: [(String, [String: Any], Bool)] = [
            ("cancelled", ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]], false),
            ("structured", ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "Structured output provided successfully"]]]], false),
            ("handback", ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "{\"success\":true}"]]]], false),
            ("failed handback", ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "is_error": true, "content": "Schema mismatch"]]]], true),
            ("woken", ["type": "user", "isMeta": true, "message": ["role": "user", "content": [["type": "text", "text": "The coordinator sent a message while you were working: again"]]]], true),
            // Justin, 8 Dec 2026: a finished or failed agent fades and goes; it is not left on the map.
            ("api error", ["type": "assistant", "isApiErrorMessage": true, "message": ["role": "assistant", "content": [["type": "text", "text": "API Error"]]]], false),
            ("ended", ["type": "assistant", "message": ["role": "assistant", "stop_reason": "end_turn", "content": [["type": "text", "text": "Done"]]]], false),
            ("running", ["type": "assistant", "message": ["role": "assistant", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "sleep 900"]]]]], true)]
        for (name, last, expected) in endings {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: root) }
            let id = UUID().uuidString, folder = root.appendingPathComponent(".claude/projects/fixture/\(id)/subagents")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let quiet = Date().addingTimeInterval(-480)
            func line(_ raw: [String: Any], _ at: Date) throws -> Data {
                var raw = raw; raw["timestamp"] = ISO8601DateFormatter().string(from: at)
                return try JSONSerialization.data(withJSONObject: raw) + Data([10])
            }
            let start: [String: Any] = ["type": "user", "message": ["role": "user", "content": "Start"]]
            try (line(start, quiet)).write(to: root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl"))
            let tool = name == "structured" ? "StructuredOutput" : name.hasSuffix("handback") ? "SubagentHandback" : "Read"
            let call: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t", "name": tool, "input": [:]]]]]
            let ended: [String: Any] = ["type": "assistant", "message": ["role": "assistant", "stop_reason": "end_turn", "content": [["type": "text", "text": "Done"]]]]
            let before = name == "woken" ? try line(ended, quiet.addingTimeInterval(3)) : Data()
            try (line(start, quiet) + line(call, quiet.addingTimeInterval(2)) + before + line(last, quiet.addingTimeInterval(5))).write(to: folder.appendingPathComponent("agent-x1.jsonl"))
            var process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--desktop", "--resume", id]))
            process.busy = false
            let engine = LiveSessions(home: root, processProvider: { [process] })
            await engine.refresh(); await engine.refresh()
            let live = await engine.snapshot()
            let rows = LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: live), missions: .init())
            XCTAssertEqual(rows.contains { $0.id.hasSuffix("/agent-x1") }, expected, name)
            await engine.stop()
        }
    }

    /// Record rewrites every 100 ms must not rebuild everything each time, and the last one must land.
    func testRecordRewritesArePacedAndNotLost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for path in [".claude/projects", ".claude/sessions", ".claude/pulsar/session-requests"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        func put(_ title: String) throws {
            try JSONSerialization.data(withJSONObject: ["sessionId": "local_a", "title": title]).write(to: folder.appendingPathComponent("local_a.json"))
        }
        try put("Fixture zero")
        let engine = LiveSessions(home: root, minRefreshInterval: 0.2, processProvider: { [] })
        await engine.start(pollProcesses: false)
        await engine.waitForFileEvents()
        try await SafeSleep.sleep(.milliseconds(1500))
        let before = await engine.metadataCycles
        for step in 0..<40 { try put("Fixture \(step)"); try await SafeSleep.sleep(.milliseconds(100)) }
        let during = await engine.metadataCycles - before
        XCTAssertLessThanOrEqual(during, 3, "Four seconds of rewrites")
        let deadline = Date().addingTimeInterval(8)
        var title: String?
        repeat {
            try await SafeSleep.sleep(.milliseconds(200))
            title = await engine.snapshot().sessions.first { $0.id == "local_a" }?.title
        } while title != "Fixture 39" && Date() < deadline
        XCTAssertEqual(title, "Fixture 39")
        await engine.stop()
    }
}
