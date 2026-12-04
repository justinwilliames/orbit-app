import XCTest
@testable import Pulsar

/// One source decides what waits on the user, for the Agents pane and for Missions.
final class UserWaitsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func session(_ id: String, title: String = "Sample seat", running: Bool, ago: TimeInterval = 3 * 86_400,
                         _ change: (inout LiveSession) -> Void = { _ in }) -> LiveSession {
        var row = LiveSession(id: id, title: title, startedAt: now.addingTimeInterval(-ago), lastActivityAt: now.addingTimeInterval(-ago))
        row.cliSessionId = "cli-" + id; row.isRunning = running; row.state = .waiting_on_user
        change(&row)
        return row
    }
    private func log(_ rows: [[String: Any]]) throws -> WorkLog {
        let stamp = ISO8601DateFormatter().string(from: now)
        return try WorkLog.decode(JSONSerialization.data(withJSONObject: ["version": 1, "curatedAt": stamp, "rows": rows]))
    }
    /// What each pane shows: the Agents row's state, and the titles Missions lists under Needs you.
    private func panes(_ log: WorkLog?, _ sessions: [LiveSession]) -> (agents: [String], missions: [String]) {
        let waits = UserWaits(log: log, sessions: sessions)
        let agents = sessions.filter { $0.activity(now: now).resolving(waitingOnYou: waits.contains($0)) == .waiting }.map(\.id)
        return (agents, waits.merged(into: log)?.rows(.needsYou, now: now).map(\.title) ?? [])
    }
    func testADeadSessionsNeedsInputIsNoWaitInEitherPane() throws {
        let dead = [session("local_seat", running: false) { $0.desktopNeedsUser = true; $0.desktopQuestion = true },
                    session("local_retired", title: "Retired seat", running: false) { $0.isRetired = true; $0.desktopNeedsUser = true; $0.desktopQuestion = true },
                    session("local_prompt", running: false) { $0.permissionRequested = true; $0.processGone = true },
                    session("local_ask", running: false) { $0.tool = "AskUserQuestion" }]
        for log in [nil, try log([["id": "a", "title": "Other work", "state": "working"]])] {
            let shown = panes(log, dead)
            XCTAssertEqual(shown.agents, []); XCTAssertEqual(shown.missions, [])
            XCTAssertEqual(UserWaits(log: log, sessions: dead).count, 0)
        }
        for row in dead {
            XCTAssertEqual(row.activity(now: now), .idle, row.id)
            XCTAssertFalse(row.isLive(at: now), "Not held in the Agents list: " + row.id)
        }
    }
    /// The desktop app's own records, as they are on disk after the session has gone.
    func testDeadRecordsReadFromDiskAreNotLiveAndDoNotWait() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("waits-" + UUID().uuidString).resolvingSymlinksInPath()
        let folder = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let ago = Int((Date().timeIntervalSince1970 - 3 * 86_400) * 1000)
        for (id, title, category) in [("local_one", "Sample seat", "blocked"), ("local_two", "Retired sample seat", "needs_input"), ("local_three", "Review", "review_ready")] {
            try JSONSerialization.data(withJSONObject: ["sessionId": id, "cliSessionId": UUID().uuidString.lowercased(), "title": title, "createdAt": ago, "lastActivityAt": ago,
                "isArchived": false, "postTurnSummary": ["status_category": category, "status_detail": "Waiting for an answer"]] as [String: Any]).write(to: folder.appendingPathComponent(id + ".json"))
        }
        let engine = LiveSessions(home: home)
        await engine.refresh()
        let snapshot = await engine.snapshot()
        await engine.stop()
        XCTAssertEqual(snapshot.sessions.filter { $0.id.hasPrefix("local_") }.count, 3, "All three were read")
        XCTAssertEqual(snapshot.live.map(\.id), [])
        XCTAssertEqual(snapshot.sessions.filter { $0.activity(now: Date()) == .waiting }.map(\.id), [])
        XCTAssertEqual(UserWaits(log: nil, sessions: snapshot.sessions).count, 0)
    }
    func testAPermissionHookWaitsWithoutAListedProcessUntilItIsKnownGone() {
        var row = session("local_hook", running: false, ago: 3600) { $0.permissionRequested = true }
        XCTAssertEqual(panes(nil, [row]).agents, ["local_hook"]); XCTAssertEqual(panes(nil, [row]).missions.count, 1)
        row.processGone = true
        XCTAssertEqual(panes(nil, [row]).agents, []); XCTAssertEqual(panes(nil, [row]).missions, [])
    }
    func testALiveSessionsOpenQuestionWaitsInBothPanes() throws {
        for change: (inout LiveSession) -> Void in [{ $0.permissionRequested = true }, { $0.tool = "AskUserQuestion" }, { $0.desktopQuestion = true }] {
            let row = session("local_live", title: "Sample export", running: true, ago: 5, change)
            for log in [nil, try log([])] {
                let shown = panes(log, [row])
                XCTAssertEqual(shown.agents, ["local_live"]); XCTAssertEqual(shown.missions, ["Sample export"])
            }
            let waits = UserWaits(log: nil, sessions: [row])
            XCTAssertEqual(waits.count, 1); XCTAssertEqual(waits.sessionIDs.count, 1)
            XCTAssertFalse(try XCTUnwrap(waits.rows.first?.needs).isEmpty)
        }
    }
    func testAFinishedTurnsSummaryInALiveSessionIsNoWait() throws {
        let row = session("local_live", running: true, ago: 5) { $0.desktopNeedsUser = true }
        XCTAssertEqual(panes(nil, [row]).agents, []); XCTAssertEqual(panes(nil, [row]).missions, [])
    }
    func testANeedsYouRowWaitsInBothPanes() throws {
        let rows: [(extra: [String: Any], change: (inout LiveSession) -> Void)] = [
            (["session": "local_work"], { _ in }), (["sessions": ["cli-local_work"]], { _ in }),
            ([:], { $0.title = "Sample palette" }), ([:], { $0.mission = "palette" })]
        for (extra, change) in rows {
            let row = session("local_work", title: "Anything", running: true, ago: 5) { $0.state = .thinking; change(&$0) }
            let log = try log([["id": "palette", "title": "Sample palette", "state": "needs_you", "needs": "Choose one."].merging(extra) { $1 }])
            let shown = panes(log, [row])
            XCTAssertEqual(shown.agents, ["local_work"]); XCTAssertEqual(shown.missions, ["Sample palette"])
            XCTAssertEqual(UserWaits(log: log, sessions: [row]).count, 1)
        }
    }
    func testOneWaitIsNeverCountedTwiceAndAnEmptyNeedsIsNoWait() throws {
        let asking = session("local_work", running: true, ago: 5) { $0.permissionRequested = true }
        let named: [String: Any] = ["id": "palette", "title": "Sample palette", "state": "needs_you", "needs": "Allow it.", "session": "local_work"]
        XCTAssertEqual(UserWaits(log: try log([named]), sessions: [asking]).rows.map(\.id), ["palette"])
        let empty = try log([named.merging(["needs": " "]) { $1 }])
        let quiet = session("local_work", running: true, ago: 5) { $0.state = .thinking }
        XCTAssertEqual(UserWaits(log: empty, sessions: [quiet]).count, 0)
        XCTAssertEqual(panes(empty, [quiet]).agents, [])
    }
    func testBothPanesReadTheOneSource() throws {
        var folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        folder.appendPathComponent("Sources/CommandCentre")
        for file in ["AgentBar.swift", "WorkLogView.swift", "LiveMapView.swift"] {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(text.contains("UserWaits("), file)
            XCTAssertFalse(text.contains("inbox.snapshot.waiting("), file)
        }
    }
}
