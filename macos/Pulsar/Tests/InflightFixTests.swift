import XCTest
@testable import Pulsar

final class InflightFixTests: XCTestCase {
    func testExistingWebCryptoKeyIsNeverRewritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("key")
        let original = Data((0..<16).map(UInt8.init))
        try original.write(to: url)
        let date = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date

        XCTAssertEqual(WebCryptoMasterKey.key(at: url), original)
        XCTAssertEqual(WebCryptoMasterKey.key(at: url), original)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, modified)
    }

    func testCommandCentreShowsOnlyCurrentActiveSessions() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ object: Any, to path: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        try write(["commandCentreSessionId": "local_seat", "chiefOfStaffSessionId": "local_team",
                   "retiredSessionIds": ["local_retired"]], to: ".claude/command-centre.json")
        let sessions: [[String: Any]] = [
            ["sessionId": "local_seat", "cliSessionId": "seat"],
            ["sessionId": "local_team"],
            ["sessionId": "local_build", "title": "Command Centre build", "isRunning": true],
            ["sessionId": "local_quiet", "isRunning": false],
            ["sessionId": "local_done", "postTurnSummary": ["status_category": "completed"]],
            ["sessionId": "local_retired", "isRunning": true],
            ["sessionId": "local_archived", "isRunning": true, "isArchived": true],
            ["sessionId": "local_tucked", "isRunning": true],
            ["sessionId": "local_superseded", "isRunning": true, "scheduledTaskId": "routine", "createdAt": 1],
            ["sessionId": "local_latest", "scheduledTaskId": "routine", "createdAt": 2],
            ["sessionId": "local_old", "isRunning": false]
        ]
        for session in sessions {
            try write(session, to: "Library/Application Support/Claude/claude-code-sessions/account/org/\(session["sessionId"]!).json")
        }
        let cleared = ["local_tucked": TuckAway.Record(clearedAt: 1, rule: "manual", by: "user", activityAtClear: 0, keep: false)]
        let clearedURL = home.appendingPathComponent("Library/Application Support/Pulsar/cleared.json")
        try FileManager.default.createDirectory(at: clearedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(cleared).write(to: clearedURL)
        let now = Date()
        let events: [(String, Date)] = [("old", now.addingTimeInterval(-601)), ("retired", now),
                                       ("archived", now), ("tucked", now), ("superseded", now)]
        let lines = try events.map { id, timestamp in
            let event: [String: Any] = ["uuid": id, "timestamp": ISO8601DateFormatter().string(from: timestamp),
                "message": ["role": "assistant", "content": [["type": "tool_use", "id": id,
                    "name": "SendMessage", "input": ["to": "local_" + id]]]]]
            return try JSONSerialization.data(withJSONObject: event)
        }
        let transcript = home.appendingPathComponent(".claude/projects/test/seat.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.reduce(into: Data()) { $0.append($1); $0.append(10) }.write(to: transcript)

        let snapshot = await RoutingFlowReader(home: home, minimumPollInterval: 0).read()
        XCTAssertEqual(snapshot.targets.map(\.id), ["local_build"])
        XCTAssertEqual(snapshot.targets.map(\.label), ["Command Centre build"])
        XCTAssertEqual(RoutingFlowSnapshot.fixedNodes + snapshot.targets.map(\.label),
                       ["Orchestrator", "Command Centre", "Command Centre build"])
        XCTAssertEqual(snapshot.status, "1 active")
        XCTAssertTrue(snapshot.hops.isEmpty)
        XCTAssertNil(snapshot.reason)
    }

    func testOwnActivityKeepsTargetForTenMinutes() {
        let now = Date()
        let source = SessionSource(id: "local_recent", title: "Recent", section: nil, lastActivityAt: now.addingTimeInterval(-599), status: "Idle")
        var snapshot = RoutingFlowSnapshot(sources: [source.id: source], hops: [
            RoutingHop(id: "recent", timestamp: now.addingTimeInterval(-599), kind: .incoming,
                       partyID: source.id, summary: ""),
            RoutingHop(id: "old", timestamp: now.addingTimeInterval(-600), kind: .out,
                       partyID: source.id, summary: "")
        ])
        snapshot.activeOnly(now: now)
        XCTAssertEqual(snapshot.hops.map(\.id), ["recent"])
        XCTAssertEqual(snapshot.targets.map(\.id), [source.id])
        snapshot.activeOnly(now: now.addingTimeInterval(1))
        XCTAssertTrue(snapshot.hops.isEmpty)
        XCTAssertTrue(CommandCentreSessionTopology(snapshot: snapshot, metadata: AgentMapSnapshot(), now: now.addingTimeInterval(1)).targets.isEmpty)
    }
}
