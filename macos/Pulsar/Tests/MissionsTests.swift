import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class MissionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_761_600)
    private func ask(_ id: String, _ title: String, status: String = "Queued", age: TimeInterval = 0, owner: String? = nil) -> MissionAsk {
        MissionAsk(id: id, title: title, createdAt: now.addingTimeInterval(-age), updatedAt: now.addingTimeInterval(-age), status: status, ownerID: owner)
    }
    private func board(_ asks: [MissionAsk], settings: MissionSettings = MissionSettings(), sessions: [LiveSession] = [], excluded: Set<String> = []) -> MissionBoard {
        MissionEngine.reconcile(MissionBoard(missions: MissionEngine.group(asks), settings: settings), live: LiveSessionsSnapshot(sessions: sessions), excludedIDs: excluded, now: now)
    }
    private func live(_ id: String, parent: String? = nil, title: String = "Build workspace", age: TimeInterval = 0) -> LiveSession {
        LiveSession(id: id, parentId: parent, title: title, state: .tool, status: "Building the archive", startedAt: now.addingTimeInterval(-500), lastActivityAt: now.addingTimeInterval(-age))
    }
    func testIncrementalReconciliationMatchesFullAcrossSessionAndTopologyChanges() {
        var source = MissionBoard(missions: (0..<8).map { index in
            let row = ask("ask-\(index)", "Task \(index)", owner: "worker-\(index)")
            return Mission(id: row.id, title: row.title, history: [row], column: .prioritised)
        })
        var rows = (0..<8).map { live("worker-\($0)", title: "Worker \($0)") }
        rows.append(live("child", parent: "worker-0"))
        var cache = MissionReconciler()
        var time = now
        var excluded = Set<String>()
        func check() {
            let snapshot = LiveSessionsSnapshot(sessions: rows)
            XCTAssertEqual(cache.reconcile(source, live: snapshot, excludedIDs: excluded, now: time),
                MissionEngine.reconcile(source, live: snapshot, excludedIDs: excluded, now: time))
        }
        check()
        let before = cache.reconciledMissions
        rows[0].status = "Reading an appended step"; rows[0].lastActivityAt = now.addingTimeInterval(1)
        time = now.addingTimeInterval(1); check()
        XCTAssertEqual(cache.reconciledMissions - before, 1, "One changed owner reconciles only its mission")
        let unchanged = cache.reconciledMissions
        time = now.addingTimeInterval(2); check()
        XCTAssertEqual(cache.reconciledMissions, unchanged, "Unchanged rows reuse their mission results")
        rows[8].parentId = "worker-1"; check()
        rows[1].account = "Secondary"; check()
        rows[2].isExcluded = true; check()
        rows[2].isExcluded = false; rows[2].title = "Renamed worker"; check()
        rows.removeLast(); check()
        rows.append(live("new-child", parent: "worker-3")); check()
        excluded = ["worker-4"]; check()
        source.missions[5].history[0].status = "Done"; check()
        time = now.addingTimeInterval(3600); check()
        time = now.addingTimeInterval(4 * 86400); check()
    }

    func testCardShowsOnlyLiveAgentsNeverEarlierOnes() {
        // The mission's own worker session plus its sub-agents: 2 live, 3 finished long ago.
        let rows = [ask("work", "Archive export: zip", owner: "worker")]
        let sessions = [live("worker", age: 30), live("worker/agent-a", parent: "worker", age: 60),
                        live("worker/agent-old1", parent: "worker", age: 3600),
                        live("worker/agent-old2", parent: "worker", age: 7200),
                        live("earlier-worker", age: 86400)]
        let card = board(rows + [ask("work-2", "Archive export: tidy", owner: "earlier-worker")], sessions: sessions)
            .missions.first { $0.title.lowercased().hasPrefix("archive export") }
        XCTAssertEqual(card?.liveSessions.map(\.id).sorted(), ["worker", "worker/agent-a"])
    }
    func testSeatOwnedMissionDoesNotBorrowTheSeatsAgents() {
        // The Orchestrator seat owns the ask as its router; its own agents work on other things.
        let rows = [ask("routed", "Partner reply: draft", status: "Waiting on you to send", owner: "seat")]
        let sessions = [live("seat", age: 5), live("seat/agent-x", parent: "seat", age: 5)]
        let card = board(rows, sessions: sessions, excluded: ["seat"]).missions.first
        XCTAssertEqual(card?.column, .waiting)
        XCTAssertEqual(card?.liveSessions.count, 0)
    }
    func testRunningTableDatesHeadersAndTimeline() throws {
        let text = """
        # Requests
        Non-table text
        | date | ask | owner | status |
        | --- | --- | --- | --- |
        | 1 Dec 12:5x | **Search ranking**: improve scores | [Ranking agent](claude://local_rank) | In progress |
        | 1 Dec 13:00 | Search ranking — tune weights | Ranking agent | Done, shipped |
        | not a date | Notebook export: add archive | Export agent | Queued |
        ## Timeline
        | 1 Dec 13:01 | Ignore this: history | Agent | Running |
        """
        let rows = MissionParser.markdown(text, fallbackDate: now)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].title, "Search ranking: improve scores")
        XCTAssertEqual(rows[0].ownerID, "local_rank")
        XCTAssertLessThan(rows[0].updatedAt, rows[1].updatedAt)
        XCTAssertEqual(rows[2].updatedAt, now)
        let missions = MissionEngine.group(rows)
        XCTAssertEqual(missions.count, 2)
        XCTAssertEqual(missions.first?.history.count, 2)
        XCTAssertEqual(missions.first?.latest.status, "Done, shipped")
    }
    func testSectionedTablesInferStates() {
        let text = """
        ## Done
        | Ask | Status |
        | :--- | ---: |
        | Search ranking: tune scores | Released to everyone |
        ## Installed, needs your test
        | Ask | Status |
        | Notebook export: add zip | Try exporting a notebook |
        ## In build
        | Ask | Status |
        | Theme palette: add tones | Updating colours |
        ## Queued
        | Ask | Status |
        | Calendar sync: add calendar | Next pass |
        ## Routed, awaiting a slot
        | Ask | Status |
        | Invoice preview: render totals | Sent to a worker |
        ## Still your call
        | Ask | Status |
        | Search filters: choose defaults | Pick the default filter |
        ## Decided against or deferred
        | Ask | Status |
        | Voice commands: add commands | Revisit later |
        ## Timeline
        | Ask | Status |
        | Ghost work: ignore | Done |
        """
        let rows = MissionParser.markdown(text, fallbackDate: now)
        XCTAssertEqual(rows.count, 7)
        let result = board(rows)
        XCTAssertEqual(result.cards(.waiting).count, 2)
        XCTAssertEqual(result.cards(.active).count, 1)
        XCTAssertEqual(result.cards(.prioritised).count, 2)
        XCTAssertEqual(result.cards(.done).count, 1)
        XCTAssertEqual(result.cards(.parked).count, 1)
    }
    func testTopicGroupingOwnerOverlapAndHistory() throws {
        let rows = [ask("one", "**Search Ranking**: adjust scores", age: 200),
                    ask("two", "search ranking — fix ties", status: "Running", age: 100),
                    ask("three", "Search ranking -> ship", status: "Done"),
                    ask("four", "Notebook archive export format preview", owner: "worker"),
                    ask("five", "Notebook archive export format settings", status: "Sent", owner: "worker"),
                    ask("six", "Calendar sync retry safety check", owner: "worker")]
        let missions = board(rows).missions
        XCTAssertEqual(missions.count, 3)
        let ranking = try XCTUnwrap(missions.first { $0.history.count == 3 })
        XCTAssertEqual(ranking.title.lowercased(), "search ranking")
        XCTAssertEqual(ranking.latest.id, "three")
        XCTAssertEqual(ranking.column, .done)
        XCTAssertEqual(ranking.history.map(\.id), ["one", "two", "three"])
        XCTAssertEqual(MissionEngine.topic("Please improve the calendar sync retry behaviour now"), "Please improve the calendar sync retry behaviour")
        XCTAssertEqual(MissionEngine.group([ask("a", "Photo thumbnail cache behaviour"), ask("b", "Photo thumbnail cache behaviour")]).count, 1)
    }
    func testColumnRulesPriorityAndLatestStatus() {
        var waiting = ask("waiting", "Palette review: colours", status: "Done"); waiting.question = "Approve the palette?"
        var top = ask("top", "Archive export: zip", age: 50); top.priority = 1
        var next = ask("next", "Calendar sync: retry"); next.priority = 2
        var latest = ask("latest", "Search ranking: tune"); latest.lastUpdate = "Waiting on you to choose the score"
        let result = board([waiting, top, next, latest,
            ask("running", "Invoice preview: totals", status: "In progress"),
            ask("built", "Theme gallery: tiles", status: "In build"),
            ask("sent", "Notebook import: format", status: "sent"),
            ask("done", "Profile badge: icon", status: "Landed with release")])
        XCTAssertEqual(result.cards(.waiting).count, 2)
        XCTAssertEqual(result.cards(.active).count, 2)
        XCTAssertEqual(result.cards(.done).count, 1)
        XCTAssertEqual(result.cards(.prioritised).map(\.latest.id), ["top", "next", "sent"])
        for status in ["waiting on the user", "Still your call", "your yes is needed", "Approve this", "Needs your test"] {
            XCTAssertEqual(board([ask("one", "Archive preview: render", status: status)]).missions.first?.column, .waiting)
        }
        XCTAssertFalse(MissionEngine.waiting("Routed, awaiting a slot"))
        XCTAssertEqual(board([ask("approved", "Notebook preview: review", status: "Done, approved and shipped")]).missions.first?.column, .done)
    }
    func testDoneAndParkedThresholdsAndArchive() {
        var settings = MissionSettings(); settings.doneHideHours = 2; settings.parkedDays = 2
        var done = ask("done", "Search ranking: release", status: "Done"); done.doneAt = now.addingTimeInterval(-7200)
        let result = board([done,
            ask("recent", "Notebook export: release", status: "Merged", age: 7199),
            ask("parked", "Calendar sync: retries", age: 2 * 86400),
            ask("fresh", "Invoice preview: tax", age: 2 * 86400 - 1),
            ask("waiting", "Palette review: colours", status: "Your call", age: 10 * 86400)], settings: settings)
        XCTAssertEqual(result.cards(.done).map(\.latest.id), ["recent"])
        XCTAssertEqual(Set(result.cards(.done, showDone: true).map(\.latest.id)), ["done", "recent"])
        XCTAssertEqual(result.cards(.parked).map(\.latest.id), ["parked"])
        XCTAssertEqual(result.cards(.waiting).map(\.latest.id), ["waiting"])
        XCTAssertEqual(result.cards(.prioritised).map(\.latest.id), ["fresh"])
        XCTAssertEqual(result.missions.count, 5)
    }
    func testFakeLivePromotesThenDemotesSameMission() {
        let rows = [ask("queued", "Notebook export: archive", status: "Routed, awaiting a slot", owner: "worker")]
        let idle = board(rows), running = board(rows, sessions: [live("local_worker", age: 599)])
        let stopped = board(rows, sessions: [live("local_worker", age: 600)])
        XCTAssertEqual(idle.missions.first?.column, .prioritised)
        XCTAssertEqual(running.missions.first?.column, .active)
        XCTAssertEqual(running.missions.first?.summary, "Building the archive")
        XCTAssertEqual(stopped.missions.first?.column, .prioritised)
        XCTAssertEqual(idle.missions.first?.id, running.missions.first?.id)
        XCTAssertEqual(stopped.missions.first?.history, idle.missions.first?.history)
        var ended = live("local_worker"); ended.state = .ended
        XCTAssertEqual(board(rows, sessions: [ended]).missions.first?.column, .prioritised)
        XCTAssertFalse(live("future", age: -1).isLive(at: now))
        XCTAssertTrue(live("rounded", age: -0.000001).isLive(at: now))
    }
    func testOwnerTitleAliasesAndNestedLiveCast() {
        var row = ask("work", "Search ranking: weights"); row.ownerTitle = "Ranking workspace"
        var owner = live("local_owner", title: "Ranking workspace", age: 700); owner.cliSessionId = "cli-owner"
        let child = live("local_owner/agent-review", parent: "local_owner")
        let grandchild = live("local_owner/agent-review/agent-check", parent: child.id)
        let result = board([row], sessions: [owner, child, grandchild, live("unrelated")])
        XCTAssertEqual(result.missions.first?.column, .active)
        XCTAssertEqual(Set(result.missions.first?.liveSessions.map(\.id) ?? []), [child.id, grandchild.id])
        row.ownerTitle = nil; row.sessions = ["cli-owner"]
        XCTAssertEqual(board([row], sessions: [owner, child]).missions.first?.column, .active)
    }
    func testCluttered45RowsKeepsEveryWaitingCardWithinBudget() {
        var rows: [MissionAsk] = []
        for index in 0..<45 {
            let status = index < 4 ? "Your call" : index < 7 ? "In build" : index < 22 ? "Queued" : index < 34 ? "Done" : "Sent"
            let age: TimeInterval = index >= 34 ? 4 * 86400 : index >= 28 ? 2 * 86400 : 0
            rows.append(ask("ask-\(index)", "Workspace project \(index): improve behaviour", status: status, age: age))
        }
        let result = board(rows)
        XCTAssertEqual(result.missions.count, 45)
        XCTAssertLessThanOrEqual(result.visible.count, 15)
        XCTAssertEqual(result.cards(.waiting).count, 4)
        XCTAssertEqual(result.cards(.active).count, 3)
        XCTAssertEqual(result.cards(.prioritised).count, 5)
        XCTAssertEqual(result.cards(.parked).count, 11)
        XCTAssertEqual(result.cards(.done, showDone: true).count, 12)
        var tiny = MissionSettings(); tiny.visibleCap = 1
        XCTAssertEqual(board(rows, settings: tiny).visible.count, 7)
    }
    func testScheduledRunsSeatTitlesAndTestsExcludedButSeatOwnedWorkKept() {
        var routine = ask("routine", "Calendar digest: summary", owner: "scheduled"); routine.excluded = true
        let rows = [routine, ask("seat", "🧠 Orchestrator"), ask("command", "Command Centre"),
            ask("test", "Test row: remove"), ask("fixture", "Fixture export: fake"),
            ask("retired", "Former seat work: plan", owner: "retired-seat"),
            ask("seat-owned", "Routed work: review", owner: "current-seat"),
            ask("scheduled-owned", "Calendar digest: run", owner: "routine-session"),
            ask("real", "Notebook export: archive")]
        var scheduled = live("routine-session"); scheduled.isExcluded = true
        var titleOnly = ask("title-only", "Calendar summary: digest")
        titleOnly.ownerTitle = scheduled.title
        let result = board(rows + [titleOnly], sessions: [scheduled], excluded: ["retired-seat", "current-seat"])
        // Seat-owned and retired-seat-owned rows are the user's work and stay (1 Dec: hiding them
        // emptied the real board); scheduled-run rows, seat titles, tests and fixtures leave.
        XCTAssertEqual(Set(result.missions.map(\.latest.id)), ["real", "retired", "seat-owned"])
        XCTAssertTrue(board([], sessions: [live("unlinked")]).visible.isEmpty)
    }
    func testJSONSchemaSourceOrderAndErrors() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent(".claude/pulsar"), handover = home.appendingPathComponent(".claude/handovers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: handover, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("asks-log.md"), alternate = handover.appendingPathComponent("asks-log.md"), json = folder.appendingPathComponent("asks.json")
        try "## Queued\n| Ask | Status |\n| Calendar sync: retry | Sent |".write(to: alternate, atomically: true, encoding: .utf8)
        let reader = MissionReader(home: home)
        XCTAssertEqual(reader.read(settings: MissionSettings(), now: now).missions.first?.title, "Calendar sync")
        try "| date | ask | owner | status |\n| today | Notebook export: zip | Export workspace | Queued |".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(reader.read(settings: MissionSettings(), now: now).missions.first?.title, "Notebook export")
        let payload = """
        {"version":1,"asks":[{"id":"ask-search","title":"Search ranking: tune","words":"Improve search scores","createdAt":"2026-12-01T00:00:00Z","updatedAt":"2026-12-01T01:00:00.000Z","status":"Queued","owner":{"sessionId":"owner","title":"Ranking workspace"},"sessions":["worker",{"sessionId":"reviewer"}],"section":"Product","lastUpdate":"Ready for review","needsUser":{"question":"Approve the ranking weights?","since":"2026-12-01T01:00:00Z"},"links":["https://example.com/review"],"doneAt":null,"priority":2}]}
        """
        try Data(payload.utf8).write(to: json)
        let source = reader.read(settings: MissionSettings(), now: now)
        XCTAssertNil(source.error)
        let row = try XCTUnwrap(source.missions.first?.latest)
        XCTAssertEqual(row.sessions, ["worker", "reviewer"])
        XCTAssertEqual(row.words, "Improve search scores")
        XCTAssertEqual(row.priority, 2)
        XCTAssertNotNil(row.needsSince)
        XCTAssertEqual(row.links, ["https://example.com/review"])
        XCTAssertEqual(board([row]).missions.first?.summary, "Approve the ranking weights?")
        XCTAssertEqual(board([row]).missions.first?.column, .waiting)
        try Data("invalid".utf8).write(to: json)
        XCTAssertNotNil(reader.read(settings: MissionSettings(), now: now).error)
        XCTAssertTrue(reader.read(settings: MissionSettings(), now: now).missions.isEmpty)
        try FileManager.default.removeItem(at: json)
        var settings = MissionSettings(); settings.asksLog = alternate.path
        XCTAssertEqual(reader.read(settings: settings, now: now).missions.first?.title, "Calendar sync")
    }
    func testSettingsAndWordBoundarySummary() {
        let suite = "missions-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(MissionSettings.load(defaults), MissionSettings())
        defaults.set(6, forKey: "missions.doneHideHours"); defaults.set(7, forKey: "missions.parkedDays")
        defaults.set(2, forKey: "missions.prioritisedCap"); defaults.set("~/work/asks.md", forKey: "missions.asksLog")
        let settings = MissionSettings.load(defaults)
        XCTAssertEqual(settings.doneHideHours, 6)
        XCTAssertEqual(settings.parkedDays, 7)
        XCTAssertEqual(settings.prioritisedCap, 2)
        XCTAssertEqual(settings.asksLog, "~/work/asks.md")
        XCTAssertEqual(Mission.trimmed("Choose the default export format", limit: 22), "Choose the default…")
    }
    @MainActor
    func testAppModelRefreshPreservesSourceOnFailureAndRecovers() throws {
        let store = AgentMapStore()
        var source = MissionBoard(missions: MissionEngine.group([ask("work", "Notebook export: archive", owner: "worker")]))
        store.applyMissionSource(source, live: LiveSessionsSnapshot(), now: now)
        XCTAssertEqual(store.missions.cards(.prioritised).count, 1)
        store.applyMissionSource(source, live: LiveSessionsSnapshot(sessions: [live("worker")]), now: now)
        XCTAssertEqual(store.missions.cards(.active).count, 1)
        source.error = "Asks source temporarily unavailable"
        source.missions = []
        store.applyMissionSource(source, live: LiveSessionsSnapshot(), now: now)
        XCTAssertNotNil(store.missions.error)
        XCTAssertEqual(store.missions.cards(.prioritised).count, 1)
        source.error = nil
        store.applyMissionSource(source, live: LiveSessionsSnapshot(), now: now)
        XCTAssertNil(store.missions.error)
        XCTAssertTrue(store.missions.missions.isEmpty)
    }

    @MainActor
    func testMissionBoardAndHistoryRenderAtCompactAndWideSizes() async throws {
        let store = AgentMapStore()
        let source = MissionBoard(missions: MissionEngine.group([
            ask("review", "Palette review: choose colours", status: "Needs your test"),
            ask("build", "Notebook export: archive", owner: "worker"),
            ask("queue", "Calendar sync: retry"),
            ask("done", "Search ranking: release", status: "Done")]))
        store.applyMissionSource(source, live: LiveSessionsSnapshot(sessions: [live("worker")]), now: now)
        let presentation = WorkloadPresentation()
        func capture<V: View>(_ view: V, width: CGFloat, name: String, dark: Bool = false) async throws {
            _ = NSApplication.shared
            let size = CGSize(width: width, height: 600)
            let window = OffscreenTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.close() }
            let host = NSHostingView(rootView: view.frame(width: width, height: 600).background(DesignTokens.surface))
            window.contentView = host
            window.orderFront(nil)
            try await SafeSleep.sleep(.milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.size, size)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThan(bitmap.pixelsWide, 0)
            if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
            }
        }
        for width: CGFloat in [640, 1200] {
            for dark in [false, true] {
                try await capture(ProgramsBoard(connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: true)), store: store, presentation: presentation)
                    .environment(\.colorScheme, dark ? .dark : .light), width: width,
                    name: "missions-\(Int(width))-\(dark ? "dark" : "light")", dark: dark)
            }
        }
        let mission = try XCTUnwrap(store.missions.cards(.waiting).first)
        try await capture(MissionInspector(mission: mission, presentation: presentation), width: 420, name: "missions-inspector")
    }

}

/// Opt-in, local only: reads this Mac's own asks source and prints the visible board.
final class LiveMissionsAudit: XCTestCase {
    func testPrintBoard() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_LIVE_MISSIONS_AUDIT"] == "1" else {
            throw XCTSkip("Set PULSAR_LIVE_MISSIONS_AUDIT=1 to audit this Mac's Missions board.")
        }
        let board = MissionEngine.reconcile(MissionReader().read(settings: MissionSettings()), live: LiveSessionsSnapshot())
        print("MAUDIT source:", board.source ?? "none", "error:", board.error ?? "none", "missions:", board.missions.count)
        for column in MissionColumn.allCases {
            let all = board.missions.filter { $0.column == column }.count
            print("MAUDIT \(column.rawValue): visible \(board.cards(column).count) of \(all)")
            for m in board.cards(column) { print("MAUDIT   -", m.title.prefix(40), "|", m.summary.prefix(60)) }
        }
    }
}
