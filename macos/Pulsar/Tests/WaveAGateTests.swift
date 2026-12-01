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
        inbox.apply(InboxSnapshot(asks: [ask()]))
        XCTAssertFalse(inbox.unavailable)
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
    func testGateValidationRejectsWrongDestinationAndMissingAnswerStates() throws {
        for surface in ["command-centre", "missions", "mission-detail", "orchestrator", "missions-delivered", "missions-refused-stale"] {
            XCTAssertThrowsError(try UISnapshotHarness.validateExpectedContent("missions not connected check again", surface: surface), surface)
        }
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("session map orchestrator 8 sessions · 24 agents", surface: "command-centre"))
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("missions delivered which sample palette", surface: "missions-delivered"))
        XCTAssertNoThrow(try UISnapshotHarness.validateExpectedContent("missions stale ask changed", surface: "missions-refused-stale"))
    }
}
