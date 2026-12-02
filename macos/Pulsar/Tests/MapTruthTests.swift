import XCTest
@testable import Pulsar

final class MapTruthTests: XCTestCase {
    private let now = Date()
    private func session(_ id: String, busy: Bool?, shell: Bool = false, state: LiveSession.State = .idle) -> LiveSession {
        var row = LiveSession(id: id, title: "Fixture " + id, startedAt: now, lastActivityAt: now)
        row.isRunning = true; row.processBusy = busy; row.processHasShell = shell; row.state = state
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
    func testIdleProcessIsNotShownWhateverItsTranscriptSays() {
        var row = session("a", busy: false, state: .thinking)
        row.recoveryEvidence = SessionRecoveryEvidence(backgroundJobs: ["old"])
        row.lastTurnEndedAt = now
        XCTAssertEqual(ids([row]), [])
        XCTAssertEqual(ids([session("a", busy: false, shell: true)]), ["a"])
    }
    func testEndedAgentLeavesWhileItsParentLives() {
        var agent = LiveSession(id: "a/agent-1", title: "Agent", startedAt: now, lastActivityAt: now)
        agent.parentId = "a"; agent.state = .ended
        XCTAssertEqual(ids([session("a", busy: true), agent]), ["a"])
        agent.state = .tool
        XCTAssertEqual(ids([session("a", busy: false), agent]), ["a", "a/agent-1"], "A working agent keeps its idle owner")
    }
    func testBusyRoutineIsShownAndAnIdleOneIsNot() {
        var row = session("cron", busy: true); row.isExcluded = true
        XCTAssertEqual(ids([row]), ["cron"])
        row.processBusy = false
        XCTAssertEqual(ids([row]), [])
    }
    func testHistoryRowsNeverAppear() {
        let history = (0..<900).map { LiveSession(id: "old\($0)", title: "Old", startedAt: now, lastActivityAt: now) }
        XCTAssertEqual(ids([session("a", busy: true)] + history), ["a"])
    }
    /// Transcript records as the CLI writes them.
    func testAgentTranscriptEndings() async throws {
        let endings: [(String, [String: Any], Bool)] = [
            ("cancelled", ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]], false),
            ("structured", ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t", "content": "Structured output provided successfully"]]]], false),
            ("ended", ["type": "assistant", "message": ["role": "assistant", "stop_reason": "end_turn", "content": [["type": "text", "text": "Done"]]]], false),
            ("running", ["type": "assistant", "message": ["role": "assistant", "stop_reason": "tool_use", "content": [["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "sleep 900"]]]]], true)]
        for (name, last, expected) in endings {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            defer { try? FileManager.default.removeItem(at: root) }
            let id = UUID().uuidString, folder = root.appendingPathComponent(".claude/projects/fixture/\(id)/subagents")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let quiet = now.addingTimeInterval(-480)
            func line(_ raw: [String: Any], _ at: Date) throws -> Data {
                var raw = raw; raw["timestamp"] = ISO8601DateFormatter().string(from: at)
                return try JSONSerialization.data(withJSONObject: raw) + Data([10])
            }
            let start: [String: Any] = ["type": "user", "message": ["role": "user", "content": "Start"]]
            try (line(start, quiet)).write(to: root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl"))
            try (line(start, quiet) + line(last, quiet.addingTimeInterval(5))).write(to: folder.appendingPathComponent("agent-x1.jsonl"))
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
}
