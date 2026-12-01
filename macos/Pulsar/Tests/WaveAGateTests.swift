import XCTest
@testable import Pulsar

@MainActor
final class WaveAGateTests: XCTestCase {
    private func ask() -> InboxAsk {
        InboxAsk(id: "sample-ask", version: 1, mission: "Sample project", question: "Which palette?",
            kind: .decision, options: ["Ocean", "Forest"], target: .init(cli_session_id: "sample-cli"),
            waiting_on: "user", state: .open, updatedAt: "2026-12-01T08:00:00Z")
    }
    private func inbox(connected: Bool) throws -> AnswerInbox {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return AnswerInbox(outbox: InboxOutbox(home: home),
            connection: ClaudeConnection(status: ClaudeCLIStatus(loggedIn: connected)))
    }
    func testDisconnectPreservesLastReadableAskAndItsTimestamp() throws {
        let inbox = try inbox(connected: true), row = ask()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        inbox.apply(InboxSnapshot(asks: [row], updatedAt: date))
        inbox.connection.accept(ClaudeCLIStatus(loggedIn: false, verifiedAt: Date()))
        inbox.apply(InboxSnapshot())
        XCTAssertEqual(inbox.snapshot.asks, [row])
        XCTAssertEqual(inbox.lastUpdated, date)
        XCTAssertTrue(inbox.freshness?.hasPrefix("Disconnected · last updated ") == true)
        XCTAssertFalse(inbox.unavailable)
    }
    func testUnavailableWithoutCacheAndReadsPersistedAsksWhileDisconnected() throws {
        let inbox = try inbox(connected: false)
        XCTAssertTrue(inbox.unavailable)
        XCTAssertEqual(inbox.unavailableMessage, "Can't check what needs you while Claude Code is disconnected")
        inbox.apply(InboxSnapshot(asks: [ask()]))
        XCTAssertFalse(inbox.unavailable)
        XCTAssertNil(inbox.unavailableMessage)
        XCTAssertEqual(inbox.snapshot.asks.count, 1)
    }
    func testReadFailureRetainsCacheAndReconnectRefreshClearsStaleness() throws {
        let inbox = try inbox(connected: true), row = ask()
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        inbox.apply(InboxSnapshot(asks: [row]), now: time)
        inbox.apply(InboxSnapshot(error: "Source unavailable"))
        XCTAssertEqual(inbox.snapshot.asks, [row])
        XCTAssertEqual(inbox.lastUpdated, time)
        XCTAssertTrue(inbox.freshness?.hasPrefix("Stale data") == true)
        XCTAssertNotNil(inbox.snapshot.disabledReason(row))
        inbox.apply(InboxSnapshot(asks: [row]))
        XCTAssertNil(inbox.freshness)
        XCTAssertNil(inbox.snapshot.disabledReason(row))
    }
    func testDisconnectedAnswerNeverWritesOutbox() async throws {
        let inbox = try inbox(connected: false)
        let sent = await inbox.send(ask(), kind: .answer, answer: "Ocean")
        XCTAssertFalse(sent)
        XCTAssertTrue(inbox.actionError?.contains("Reconnect Claude Code") == true)
        let snapshot = await inbox.outbox.load()
        XCTAssertTrue(snapshot.answers.isEmpty)
    }
    func testStaleMapAndSidebarUseSameLastKnownStateAndTime() {
        let now = Date(), lastSeen = now.addingTimeInterval(-14 * 60)
        let row = LiveSession(id: "sample-session", title: "Sample project", state: .thinking,
            status: "Working", startedAt: lastSeen, lastActivityAt: lastSeen, isRunning: true, live: true)
        let store = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: [row], readerError: "Feed unavailable"))
        var source = SessionSource(id: row.id, title: row.title)
        source.isRunning = true; source.lastActivityAt = now // Older routing metadata must not override the retained feed.
        let sidebar = store.presentation(for: row, now: now, waitingOnYou: true)
        let map = store.presentation(for: source, now: now, waitingOnYou: true)
        XCTAssertEqual(sidebar.activity, .stale)
        XCTAssertEqual(map.activity, sidebar.activity)
        XCTAssertEqual(map.timeLabel(now: now), "last seen 14m ago")
        XCTAssertEqual(map.timeLabel(now: now), sidebar.timeLabel(now: now))
        XCTAssertEqual(SessionActivityPresentation(activity: .stale).timeLabel(now: now), "last seen time unknown")
        let connected = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: [row]))
        XCTAssertEqual(connected.presentation(for: row, now: now, waitingOnYou: true).activity, .waiting)
    }
    func testEmptyDisconnectedSnapshotRejectsContradictoryCopy() throws {
        let copy = "missions unavailable not connected disconnected check again can't check what needs you while claude code is disconnected"
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent(copy, surface: "missions-disconnected-empty"))
        for contradiction in ["nothing needs you", "remain available", "last updated"] {
            XCTAssertThrowsError(try UISnapshotHarness.validateExpectedContent(copy + " " + contradiction, surface: "missions-disconnected-empty"))
        }
    }
    func testGateValidationRejectsWrongDestinationAndMissingAnswerStates() throws {
        for surface in ["command-centre", "missions", "mission-detail", "orchestrator", "missions-delivered", "missions-refused-stale"] {
            XCTAssertThrowsError(try UISnapshotHarness.validateExpectedContent("missions not connected check again", surface: surface), surface)
        }
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("last successful update 10:00 orchestrator 8 sessions · 24 agents", surface: "command-centre"))
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("missions needs you · 0 delivered · the session has it which sample palette waiting on others · 1 done today · 0", surface: "missions-delivered"))
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("missions refused · the ask changed, review the new version needs you · 1 review post the revised sample update done today · 0 please review the updated spacing", surface: "missions-refused-stale"))
    }
}
