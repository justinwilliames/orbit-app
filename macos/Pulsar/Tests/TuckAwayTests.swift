import XCTest
@testable import Pulsar

final class TuckAwayTests: XCTestCase {
    private let now: Double = 2_000_000_000_000

    private func finished(_ id: String = "local_old") -> TuckAway.Session {
        TuckAway.Session(id: id, state: .done, category: "completed", createdAt: 1,
                         activity: now - TuckAway.quietPeriod - 1)
    }

    func testQuietFinishedAndErrorStrictlyAfterThreeDays() {
        var session = finished()
        XCTAssertEqual(TuckAway.rule(for: session, among: [session], now: now), "A")
        session.category = "error"
        session.state = .idle
        XCTAssertEqual(TuckAway.rule(for: session, among: [session], now: now), "A")
        session.activity = now - TuckAway.quietPeriod
        XCTAssertNil(TuckAway.rule(for: session, among: [session], now: now))
    }

    func testContainersAreNeverClearable() {
        var session = finished()
        session.container = true
        session.routine = "routine"
        var newer = finished("local_new")
        newer.routine = "routine"
        newer.createdAt = 2
        XCTAssertNil(TuckAway.rule(for: session, among: [session, newer], now: now))
    }

    func testBlockedAndEveryInputSignalAreNeverClearable() {
        for category in ["blocked", "waiting", "needs_input", "review_ready", "needs_action"] {
            var session = finished()
            session.category = category
            session.routine = "routine"
            let newer = TuckAway.Session(id: "local_new", routine: "routine", createdAt: 2)
            XCTAssertNil(TuckAway.rule(for: session, among: [session, newer], now: now), category)
        }
        for state in [AgentNode.State.blocked, .waiting, .running, .stalled, .archived] {
            var session = finished()
            session.state = state
            XCTAssertNil(TuckAway.rule(for: session, among: [session], now: now))
        }
        var session = finished()
        session.needsUser = true
        XCTAssertNil(TuckAway.rule(for: session, among: [session], now: now))
    }

    func testOneOffNeverFoldsWithRoutine() {
        var old = finished()
        old.activity = now
        old.routine = "routine"
        var newer = finished("local_new")
        newer.routine = "routine"
        newer.createdAt = 2
        XCTAssertEqual(TuckAway.rule(for: old, among: [old, newer], now: now), "B")
        newer.activity = now
        XCTAssertNil(TuckAway.rule(for: newer, among: [old, newer], now: now))
        old.routine = nil
        XCTAssertNil(TuckAway.rule(for: old, among: [old, newer], now: now))
        old.routine = "different"
        XCTAssertNil(TuckAway.rule(for: old, among: [old, newer], now: now))
        old.routine = "routine"
        old.createdAt = newer.createdAt
        XCTAssertNil(TuckAway.rule(for: old, among: [old, newer], now: now))
    }

    func testComesBackOnActivityPRAndInput() {
        var session = finished()
        let record = TuckAway.Record(clearedAt: now, rule: "A", by: "automatic", activityAtClear: session.activity, keep: false)
        XCTAssertFalse(TuckAway.comesBack(session, record: record))
        session.activity += 1
        XCTAssertTrue(TuckAway.comesBack(session, record: record))
        session = finished()
        session.openPR = true
        XCTAssertTrue(TuckAway.comesBack(session, record: record))
        session.openPR = false
        session.category = "needs_input"
        XCTAssertTrue(TuckAway.comesBack(session, record: record))
        session = finished()
        session.container = true
        XCTAssertTrue(TuckAway.comesBack(session, record: record))
    }

    func testKeepAndOtherExemptionsWin() {
        let session = finished()
        let record = TuckAway.Record(clearedAt: 0, rule: "manual", by: "user", activityAtClear: session.activity, keep: true)
        XCTAssertNil(TuckAway.rule(for: session, among: [session], record: record, now: now))
        var routine = session
        routine.routine = "routine"
        routine.activity = now
        let newer = TuckAway.Session(id: "local_new", routine: "routine", createdAt: 2)
        XCTAssertNil(TuckAway.rule(for: routine, among: [routine, newer], record: record, now: now))
        for key in [\TuckAway.Session.archived, \.openPR, \.pendingProposal, \.autoArchiveExempt] {
            var exempt = session
            exempt[keyPath: key] = true
            XCTAssertNil(TuckAway.rule(for: exempt, among: [exempt], now: now))
        }
    }

    func testPulsarStoreRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Pulsar/cleared.json")
        let record = TuckAway.Record(clearedAt: now, rule: "B", by: "automatic", activityAtClear: 1, keep: false)
        try TuckAway.save(["local_test": record, "invalid": record], to: url)
        XCTAssertEqual(try TuckAway.load(from: url), ["local_test": record])
        var kept = record
        kept.keep = true
        try TuckAway.save(["local_test": kept], to: url)
        XCTAssertEqual(try TuckAway.load(from: url), ["local_test": kept])
        XCTAssertFalse(kept.tucked)
    }

    func testReaderProtectsAllContainerReferencesAndCollapsesBeforeCap() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = home.appendingPathComponent(".claude/command-centre.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"chiefOfStaffSessionId":"seat","commandCentreSessionId":"cli_router"}"#.utf8).write(to: config)
        let time = Date().timeIntervalSince1970 * 1000
        func write(_ id: String, extra: [String: Any] = [:], activity: Double? = nil) throws {
            var raw: [String: Any] = ["sessionId": id, "title": "Test", "lastActivityAt": activity ?? time - 1000,
                                      "createdAt": activity ?? time - 1000, "postTurnSummary": ["status_category": "completed"]]
            raw.merge(extra) { _, new in new }
            try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent(id + ".json"))
        }
        for id in ["local_parent", "local_previous", "local_root", "local_seat", "local_router"] {
            try write(id, activity: time - TuckAway.quietPeriod - 1)
        }
        try write("local_router", extra: ["cliSessionId": "cli_router"], activity: time - TuckAway.quietPeriod - 1)
        try write("local_child", extra: ["isArchived": true, "lineageDetached": true,
            "spawnedFrom": ["sessionId": "local_parent"], "previousSpawnedFrom": ["sessionId": "local_previous"],
            "startChain": ["firstSessionId": "local_root"]])
        for index in 0..<25 {
            try write("local_run\(index)", extra: ["scheduledTaskId": "routine"], activity: time - Double(index))
        }
        try write("local_oneoff", activity: time - 100_000)
        let snapshot = AgentMapReader(home: home).build()
        XCTAssertNil(snapshot.error)
        for id in ["local_parent", "local_previous", "local_root", "local_seat", "local_router"] {
            let session = try XCTUnwrap(snapshot.tuckSessions.first { $0.id == id })
            XCTAssertTrue(session.container, id)
            XCTAssertNil(TuckAway.rule(for: session, among: snapshot.tuckSessions, now: time))
        }
        XCTAssertTrue(snapshot.allNodes.contains { $0.id == "local_oneoff" })
        let routine = try XCTUnwrap(snapshot.allNodes.first { $0.scheduledTaskId == "routine" })
        XCTAssertEqual(routine.runCount, 25)
        XCTAssertEqual(routine.olderRuns.count, 24)
        XCTAssertTrue(snapshot.workloadNodes.contains { $0.id == "local_oneoff" })
    }

    func testRealSessionAuditReadOnly() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_TUCK_AUDIT"] == "1",
              ProcessInfo.processInfo.environment["CI"] == nil else {
            throw XCTSkip("Opt in locally with PULSAR_TUCK_AUDIT=1; reads sessions without saving.")
        }
        let snapshot = AgentMapReader().build()
        XCTAssertNil(snapshot.error)
        let records = try TuckAway.load()
        let now = Date().timeIntervalSince1970 * 1000
        let candidates = snapshot.tuckSessions.compactMap { session -> (TuckAway.Session, String)? in
            TuckAway.rule(for: session, among: snapshot.tuckSessions, record: records[session.id], now: now).map { (session, $0) }
        }
        let containers = candidates.filter { $0.0.container }.count
        print("TUCK_AUDIT sessions=\(snapshot.tuckSessions.count) A=\(candidates.filter { $0.1 == "A" }.count) B=\(candidates.filter { $0.1 == "B" }.count) total=\(candidates.count) containers=\(containers)")
        XCTAssertEqual(containers, 0)
    }
}
