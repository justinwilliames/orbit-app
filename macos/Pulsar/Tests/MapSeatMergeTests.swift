import XCTest
@testable import Pulsar

/// 11 Dec 2026: after a seat rotation the old seat merges into the new one on the live map.
/// One Pulsar node, the old seat's running work under it, no second badge or status line.
@MainActor
final class MapSeatMergeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ id: String, parent: String? = nil, started: TimeInterval = -900) -> LiveSession {
        var row = LiveSession(id: id, parentId: parent, title: "Sample", startedAt: now.addingTimeInterval(started), lastActivityAt: now)
        row.state = .tool; row.isRunning = true; row.live = true; row.processBusy = true
        return row
    }

    /// Old seat retired by a rotation, still running two pieces of work; new seat registered.
    private func rotated() -> [LiveSession] {
        var old = session("local_old", started: -86_400)
        old.title = "Orchestrator"; old.isRetired = true; old.seatSuccessor = "local_new"
        old.state = .waiting_on_user; old.desktopQuestion = true; old.status = "Waiting on you: approve the deploy"
        var new = session("local_new", started: -600)
        new.title = "Pulsar"; new.recoverySeat = OrchestratorSeat.marker
        var agent = session("local_old/agent-build", parent: "local_old"); agent.isRunning = false
        let child = session("local_child", parent: "local_old")
        return [agent, child, old, new]
    }

    private func map(_ rows: [LiveSession], registered: String?) -> [LiveSession] {
        let flow = RoutingFlowSnapshot(team: registered.map { SessionSource(id: $0, title: "Pulsar") })
        return LiveMapGraph.rows(flow: flow, live: LiveSessionsSnapshot(sessions: rows), missions: .init(), at: now)
    }

    func testOldSeatMergesIntoNewSeatAndKeepsItsWork() {
        let rows = map(rotated(), registered: "local_new")
        let flow = RoutingFlowSnapshot(team: SessionSource(id: "local_new", title: "Pulsar"))
        XCTAssertFalse(rows.contains { $0.id == "local_old" }, "The old seat has no node of its own")
        XCTAssertEqual(rows.filter { LiveMapGraph.isOrchestratorSeat($0, flow: flow) }.map(\.id), ["local_new"], "One Pulsar node")
        XCTAssertEqual(rows.first { $0.id == "local_old/agent-build" }?.parentId, "local_new", "Its agent hangs from the new seat")
        XCTAssertEqual(rows.first { $0.id == "local_child" }?.parentId, "local_new", "Its child session hangs from the new seat")
        XCTAssertFalse(rows.contains { $0.status.contains("approve the deploy") }, "The old seat's ask and status line are gone")
        XCTAssertEqual(rows.first?.id, "local_new", "The hub leads, its adopted work after it")
        XCTAssertEqual(rows.first?.status.hasPrefix("Waiting on"), true, "The hub's line counts the work it adopted")
        // The stacked map hangs both from Pulsar's own job, not a second Pulsar.
        let jobs = StackedMapLayout.jobs(rows, isSeat: { LiveMapGraph.isOrchestratorSeat($0, flow: flow) })
        XCTAssertFalse(jobs.contains { $0.id == "local_old" || $0.id == "local_new" }, "No job box for either seat")
        XCTAssertFalse(rows.contains(where: \.hasOpenQuestion), "No ask is left on the map: the old seat owned the only one")
    }

    func testNewSeatParentedUnderOldSeatStillBecomesTheHub() {
        var rows = rotated()
        rows[3].parentId = "local_old"; rows[3].recoverySeat = nil
        let merged = map(rows, registered: "local_new")
        let hub = merged.first { $0.id == "local_new" }
        XCTAssertNil(hub?.parentId)
        XCTAssertEqual(hub?.isOrchestratorSeat, true)
        XCTAssertFalse(merged.contains { $0.id == "local_old" })
    }

    func testArchivedNewSeatFallsBackToTheMostRecentLiveSeat() {
        var rows = rotated()
        rows[3].isArchived = true
        var older = session("local_older", started: -172_800)
        older.isRetired = true; older.seatSuccessor = "local_old"
        rows.append(older)
        let merged = map(rows, registered: "local_new")
        let seats = merged.filter(\.isOrchestratorSeat).map(\.id)
        XCTAssertEqual(seats, ["local_old"], "The newest live seat is the hub")
        XCTAssertFalse(merged.contains { $0.id == "local_new" || $0.id == "local_older" })
        XCTAssertEqual(merged.first { $0.id == "local_old/agent-build" }?.parentId, "local_old")
        XCTAssertNil(merged.first { $0.id == "local_old" }?.parentId)
    }

    func testDeadNewSeatFallsBackToTheOldSeat() {
        var rows = rotated()
        rows[3].isRunning = false; rows[3].processGone = true
        let merged = map(rows, registered: "local_new")
        XCTAssertEqual(merged.filter(\.isOrchestratorSeat).map(\.id), ["local_old"])
        XCTAssertFalse(merged.contains { $0.id == "local_new" })
    }

    func testOneSeatWithoutARotationIsUnchanged() {
        var seat = session("local_seat"); seat.recoverySeat = OrchestratorSeat.marker
        let rows = [seat, session("local_seat/agent-a", parent: "local_seat"), session("local_other")]
        let snapshot = LiveSessionsSnapshot(sessions: rows)
        XCTAssertEqual(LiveMapGraph.mergeRotatedSeats(snapshot.breakdown.rows, registered: "local_seat"), snapshot.breakdown.rows)
        // A session retired for another reason (no rotation record) is not a seat.
        var retired = session("local_retired"); retired.isRetired = true
        let plain = LiveSessionsSnapshot(sessions: rows + [retired]).breakdown.rows
        XCTAssertEqual(LiveMapGraph.mergeRotatedSeats(plain, registered: "local_seat"), plain)
    }

    func testConfigRetiredSeatsMarkTheOldSeatRow() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("seat-merge-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func write(_ value: Any, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: value).write(to: url)
        }
        let stamp = Date()
        try write(["chiefOfStaffSessionId": "local_new", "retiredSessionIds": ["local_old", "local_other"],
                   "retiredSeats": [["id": "local_old", "retiredAt": "2026-12-11T04:00:00Z", "successor": "local_new"]]],
                  to: home.appendingPathComponent(".claude/command-centre.json"))
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/org")
        for id in ["old", "new", "other"] {
            try write(["sessionId": "local_" + id, "cliSessionId": "cli-" + id, "title": "Fixture " + id,
                       "lastActivityAt": stamp.addingTimeInterval(-60).timeIntervalSince1970 * 1000],
                      to: desktop.appendingPathComponent("local_\(id).json"))
        }
        let config = CommandCentreConfig.load(from: home.appendingPathComponent(".claude/command-centre.json")).0
        XCTAssertEqual(config.retiredSeats, ["local_old": "local_new"])
        let engine = LiveSessions(home: home)
        await engine.refresh(now: stamp)
        let sessions = await engine.snapshot(now: stamp).sessions
        XCTAssertEqual(sessions.first { $0.id == "local_old" }?.seatSuccessor, "local_new")
        XCTAssertNil(sessions.first { $0.id == "local_new" }?.seatSuccessor, "The registered seat is never a retired one")
        XCTAssertNil(sessions.first { $0.id == "local_other" }?.seatSuccessor, "Retired without a rotation record: not a seat")
    }
}
