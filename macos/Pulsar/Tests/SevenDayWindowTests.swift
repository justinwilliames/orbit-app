import Foundation
import XCTest
@testable import Pulsar

final class SevenDayWindowTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }
    private final class Processes: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [SessionProcess] = []
        var all: [SessionProcess] { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    }
    private struct Fixture {
        let home: URL
        let clock: Clock
        var recency: SessionRecency { SessionRecency(home: home, clock: { [clock] in clock.now }) }
        static let day: TimeInterval = 86_400
        var app: URL { home.appendingPathComponent("Library/Application Support/Claude") }
        func url(_ id: String, scope: String = "account/org") -> URL { app.appendingPathComponent("claude-code-sessions/\(scope)/local_\(id).json") }
        func transcriptURL(_ cli: String) -> URL { home.appendingPathComponent(".claude/projects/project/\(cli).jsonl") }
        func json(_ raw: Any, _ url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: raw).write(to: url, options: .atomic)
        }
        /// File dates are always fresh: only the record's own activity says how old it is.
        func record(_ id: String, daysOld: Double, scope: String = "account/org", extra: [String: Any] = [:]) throws {
            var raw: [String: Any] = ["sessionId": "local_" + id, "cliSessionId": "cli-" + id, "title": "Work on \(id)",
                "lastActivityAt": (clock.now.timeIntervalSince1970 - daysOld * Self.day) * 1000]
            raw.merge(extra) { $1 }
            try json(raw, url(id, scope: scope))
        }
        func transcript(_ cli: String, at: Date, modified: Date? = nil) throws {
            let url = transcriptURL(cli)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let line: [String: Any] = ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: at),
                "message": ["role": "assistant", "content": [["type": "text", "text": "Working"]]]]
            try (JSONSerialization.data(withJSONObject: line) + Data([10])).write(to: url)
            if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        }
        func flow(_ recency: SessionRecency) -> RoutingFlowReader { RoutingFlowReader(home: home, minimumPollInterval: 0, recency: recency) }
    }
    private func fixture() throws -> Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        // Whole seconds keep the exact seven-day comparison free of rounding.
        return Fixture(home: home, clock: Clock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))))
    }
    private func ids(_ snapshot: AgentMapSnapshot) -> Set<String> { Set((snapshot.requestNodes + snapshot.seatNodes).map(\.id)) }
    private func ids(_ engine: LiveSessions) async -> Set<String> { Set(await engine.snapshot().sessions.map(\.id)) }
    private func within(_ seconds: TimeInterval, _ body: () async -> Bool) async throws -> TimeInterval? {
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            if await body() { return ProcessInfo.processInfo.systemUptime - start }
            if ProcessInfo.processInfo.systemUptime - start > seconds { return nil }
            try await SafeSleep.sleep(.milliseconds(20))
        }
    }

    func testSixAndSevenDaysAreInAndEightDaysIsOutForEveryReader() async throws {
        let f = try fixture()
        for (id, days) in [("six", 6.0), ("seven", 7), ("eight", 8)] { try f.record(id, daysOld: days) }
        // One millisecond past seven days is out.
        try f.record("just_over", daysOld: 7 + 0.001 / Fixture.day)
        let expected: Set<String> = ["local_six", "local_seven"]
        let map = AgentMapReader(home: f.home, recency: f.recency)
        XCTAssertEqual(ids(map.build()), expected)
        XCTAssertEqual(map.lastReads.records, 2)
        let flow = f.flow(f.recency)
        let rows = await flow.desktopRecords()
        XCTAssertEqual(Set(rows.map(\.id)), expected)
        let flowReads = await flow.lastRecordReads
        XCTAssertEqual(flowReads.records, 2)
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.refresh()
        let live = await ids(engine)
        XCTAssertEqual(live, expected)
        let reads = await engine.lastReads
        XCTAssertEqual(reads.records, 2)
    }

    func testAWokenRecordOrTranscriptIsBackWithinTwoSeconds() async throws {
        let f = try fixture()
        try f.record("by_record", daysOld: 30); try f.record("by_transcript", daysOld: 30); try f.record("recent", daysOld: 1)
        try f.transcript("cli-by_transcript", at: f.clock.now - 30 * Fixture.day, modified: f.clock.now - 30 * Fixture.day)
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.start(pollProcesses: false)
        await engine.waitForFileEvents()
        var live = await ids(engine)
        XCTAssertEqual(live, ["local_recent"])
        try await SafeSleep.sleep(.milliseconds(1100))

        try f.record("by_record", daysOld: 0)
        let record = try await within(2) { await self.ids(engine).contains("local_by_record") }
        XCTAssertNotNil(record)
        // The desktop record still says 30 days old: the conversation itself is the evidence.
        try f.transcript("cli-by_transcript", at: Date())
        let transcript = try await within(2) { await self.ids(engine).contains("local_by_transcript") }
        XCTAssertNotNil(transcript)
        print("SEVEN DAY WAKE: record_s=\(record ?? -1) transcript_s=\(transcript ?? -1)")
        live = await ids(engine)
        XCTAssertFalse(live.contains("cli-by_transcript"), "the woken session keeps its desktop identity")
        await engine.stop()
    }

    func testTimeAloneAgesASessionOutOfEveryReader() async throws {
        let f = try fixture()
        try f.record("ageing", daysOld: 6.5, extra: ["postTurnSummary": ["status_category": "needs_input"]])
        try f.record("fresh", daysOld: 1)
        let recency = f.recency
        let map = AgentMapReader(home: f.home, recency: recency), flow = f.flow(recency)
        let engine = LiveSessions(home: f.home, reader: f.flow(recency))
        await engine.start(pollProcesses: false); await engine.waitForFileEvents()
        XCTAssertEqual(ids(map.build()), ["local_ageing", "local_fresh"])
        var rows = await flow.desktopRecords()
        XCTAssertEqual(rows.count, 2)
        var live = await ids(engine)
        XCTAssertEqual(live, ["local_ageing", "local_fresh"])

        f.clock.advance(0.5 * Fixture.day)
        XCTAssertEqual(ids(map.build()), ["local_ageing", "local_fresh"], "exactly seven days is still in")
        f.clock.advance(1)
        XCTAssertEqual(ids(map.build()), ["local_fresh"])
        XCTAssertEqual(map.lastReads, SessionReads.Count())
        rows = await flow.desktopRecords()
        XCTAssertEqual(rows.map(\.id), ["local_fresh"])
        // What the two-second process tick and the age deadline call. No file changed.
        await engine.recheckWindow()
        let gone = try await within(2) { await self.ids(engine) == ["local_fresh"] }
        XCTAssertNotNil(gone)
        live = await ids(engine)
        let reads = await engine.lastReads
        XCTAssertEqual(reads.records, 0, "ageing out reads nothing")
        await engine.stop()
    }

    func testEachExceptionStaysAtAnyAge() async throws {
        let f = try fixture()
        for id in ["chief", "centre", "pinned", "asked", "asked_by_cli", "done_ask", "info_ask", "others_ask", "unpinned", "plain"] { try f.record(id, daysOld: 90) }
        try f.json(["chiefOfStaffSessionId": "local_chief", "commandCentreSessionId": "centre"], f.home.appendingPathComponent(".claude/command-centre.json"))
        try f.json(["preferences": ["epitaxyPrefs": ["starred-local-code-sessions": ["local_pinned"],
            "dframe-local-slice": ["pinnedOrder": ["code:local_pinned", "code:local_unpinned"]]]]], f.app.appendingPathComponent("claude_desktop_config.json"))
        func ask(_ id: String, target: [String: String], state: String = "open", kind: String = "reply", on: String = "user") -> [String: Any] {
            ["id": id, "version": 1, "mission": "Sample", "question": "Which?", "kind": kind, "options": [], "target": target,
             "waiting_on": on, "state": state, "updatedAt": "2026-01-01T00:00:00Z"]
        }
        let asks = f.home.appendingPathComponent(".claude/pulsar/asks.json")
        try f.json(["schema": 2, "updatedAt": "2026-01-01T00:00:00Z", "asks": [
            ask("a", target: ["session_local_id": "local_asked"]), ask("b", target: ["cli_session_id": "cli-asked_by_cli"]),
            ask("c", target: ["session_local_id": "local_done_ask"], state: "done"),
            ask("d", target: ["session_local_id": "local_info_ask"], kind: "info"),
            ask("e", target: ["session_local_id": "local_others_ask"], on: "agent")]], asks)
        let kept: Set<String> = ["local_chief", "local_centre", "local_pinned", "local_asked", "local_asked_by_cli"]
        let recency = f.recency
        let map = AgentMapReader(home: f.home, recency: recency)
        XCTAssertEqual(ids(map.build()), kept)
        let flow = f.flow(recency)
        var rows = await flow.desktopRecords()
        XCTAssertEqual(Set(rows.map(\.id)), kept)

        // A running process, seen by its CLI id, joins and leaves without any file event.
        let processes = Processes()
        let engine = LiveSessions(home: f.home, reader: f.flow(recency), processProvider: { processes.all })
        processes.all = [SessionProcess(pid: 4242, kind: .claude, sessionID: "cli-plain", name: nil, headless: true, workerID: nil)]
        await engine.refresh()
        var live = await ids(engine)
        XCTAssertEqual(live, kept.union(["local_plain"]))
        XCTAssertEqual(ids(map.build()), kept.union(["local_plain"]))
        processes.all = []
        await engine.refresh(); await engine.refresh()
        live = await ids(engine)
        XCTAssertFalse(live.contains("local_plain"))

        // Answering the ask releases its session, and unpinning releases the pin.
        try f.json(["schema": 2, "updatedAt": "2026-01-01T00:00:00Z", "asks": []], asks)
        try f.json(["preferences": ["epitaxyPrefs": [:]]], f.app.appendingPathComponent("claude_desktop_config.json"))
        rows = await flow.desktopRecords()
        XCTAssertEqual(Set(rows.map(\.id)), ["local_chief", "local_centre"])
    }

    func testAnExceptionsOldTranscriptIsReadableAndAnOrdinaryOldOneIsNot() async throws {
        let f = try fixture()
        let old = f.clock.now - 90 * Fixture.day
        for id in ["chief", "plain"] { try f.record(id, daysOld: 90); try f.transcript("cli-" + id, at: old, modified: old) }
        try f.transcript("no-record", at: old, modified: old)
        try f.json(["chiefOfStaffSessionId": "local_chief"], f.home.appendingPathComponent(".claude/command-centre.json"))
        let flow = f.flow(f.recency)
        _ = await flow.windowVersion()
        let listed = await flow.transcriptURLs(cliIDs: ["cli-chief", "cli-plain", "no-record"])
        XCTAssertEqual(listed.map(\.lastPathComponent), ["cli-chief.jsonl"])
        // Asked for by name, an old transcript still opens.
        let asked = await flow.transcriptURLs(cliIDs: ["cli-plain"], anyAge: true)
        XCTAssertEqual(asked.map(\.lastPathComponent), ["cli-plain.jsonl"])
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.refresh()
        let text = try await engine.log(for: "cli-plain")
        XCTAssertTrue(text.contains("Working"))
    }

    /// The counterpart of SessionLoopRecoveryTests' seat case: no exception, so never inspected.
    func testATwentySevenDayOldTranscriptThatIsNoExceptionIsNotInspected() async throws {
        let f = try fixture(), old = f.clock.now - 27 * Fixture.day
        try f.record("historical", daysOld: 27)
        try f.transcript("cli-historical", at: old, modified: old)
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.refresh(now: f.clock.now)
        let reads = await engine.lastReads, processed = await engine.transcriptFilesProcessed, bytes = await engine.bytesRead
        XCTAssertEqual(reads, SessionReads.Count())
        XCTAssertEqual(processed, 0); XCTAssertEqual(bytes, 0)
        let rows = await engine.snapshot().sessions
        XCTAssertTrue(rows.isEmpty, "no row means no recovery evidence to act on")
    }

    func testOneMalformedAskDoesNotHideTheOthers() throws {
        let f = try fixture()
        for id in ["asked", "plain"] {
            try f.record(id, daysOld: 40, extra: ["postTurnSummary": ["status_category": "needs_input", "needs_action": "Which one?"]])
        }
        try f.json(["schema": 2, "updatedAt": "2026-01-01T00:00:00Z", "asks": ["junk", ["id": 5], ["id": "a", "version": 1, "mission": "Sample", "question": "Which?",
            "kind": "reply", "target": ["session_local_id": "local_asked"], "waiting_on": "user", "state": "open", "updatedAt": "2026-01-01T00:00:00Z"]]],
            f.home.appendingPathComponent(".claude/pulsar/asks.json"))
        XCTAssertEqual(Set(AgentMapReader(home: f.home, recency: f.recency).build().requests.map(\.session.id)), ["local_asked"])
    }
    func testOldRequestsStillShowForAnOpenAskAPinOrARunningProcessOnly() throws {
        let f = try fixture()
        for id in ["asked", "pinned", "running", "plain"] {
            try f.record(id, daysOld: 40, extra: ["postTurnSummary": ["status_category": "needs_input", "needs_action": "Which one?"]])
        }
        try f.json(["preferences": ["epitaxyPrefs": ["starred-local-code-sessions": ["local_pinned"]]]], f.app.appendingPathComponent("claude_desktop_config.json"))
        try f.json(["schema": 2, "updatedAt": "2026-01-01T00:00:00Z", "asks": [["id": "a", "version": 1, "mission": "Sample", "question": "Which?",
            "kind": "reply", "target": ["session_local_id": "local_asked"], "waiting_on": "user", "state": "open", "updatedAt": "2026-01-01T00:00:00Z"]]],
            f.home.appendingPathComponent(".claude/pulsar/asks.json"))
        let recency = f.recency
        recency.setRunning(["cli-running"], from: "process")
        let snapshot = AgentMapReader(home: f.home, recency: recency).build()
        XCTAssertEqual(Set(snapshot.requests.map(\.session.id)), ["local_asked", "local_pinned", "local_running"])
        XCTAssertEqual(snapshot.quietNeeds.count, 3)
    }

    func testARewrittenOldRecordOrTouchedOldTranscriptIsNotParsed() async throws {
        let f = try fixture()
        let old = f.clock.now - 30 * Fixture.day
        try f.record("old", daysOld: 30); try f.record("recent", daysOld: 1)
        try f.transcript("cli-old", at: old, modified: old)
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.start(pollProcesses: false); await engine.waitForFileEvents()
        let map = AgentMapReader(home: f.home, recency: f.recency)
        _ = map.build(); await map.waitForFileEvents()
        let cold = await engine.metadataCycles
        try f.record("old", daysOld: 30, extra: ["title": "Rewritten with no new activity", "isRunning": true])
        // A background rewrite touches the transcript too, and appends no conversation.
        let handle = try FileHandle(forWritingTo: f.transcriptURL("cli-old"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"type\":\"ai-title\",\"aiTitle\":\"Old work\"}\n".utf8)); try handle.close()
        try await SafeSleep.sleep(.milliseconds(1500))
        await engine.refreshAndWait()
        let after = await engine.metadataCycles
        XCTAssertGreaterThanOrEqual(after, cold)
        let reads = await engine.lastReads
        XCTAssertEqual(reads, SessionReads.Count())
        let live = await ids(engine)
        XCTAssertEqual(live, ["local_recent"])
        map.filesChanged([f.url("old").path, f.transcriptURL("cli-old").path])
        XCTAssertEqual(ids(map.build()), ["local_recent"])
        XCTAssertEqual(map.lastReads.records, 0)
        await engine.stop()
    }

    func testFourCopiesAreOneDecisionAndOnlyTheNewestIsParsed() async throws {
        let f = try fixture()
        let scopes = ["a/org", "b/org", "c/org", "d/org"]
        for (i, scope) in scopes.enumerated() {
            try f.record("mixed", daysOld: i == 2 ? 1 : 20, scope: scope)   // one fresh copy, three stale ones
            try f.record("old", daysOld: 20 + Double(i), scope: scope)
            try f.record("same", daysOld: 2, scope: scope)                  // in step: a tie keeps every copy
        }
        let flow = f.flow(f.recency)
        let rows = await flow.desktopRecords()
        XCTAssertEqual(rows.map(\.id), ["local_mixed", "local_same"])
        XCTAssertEqual(rows.first?.scope, "c/org")
        XCTAssertEqual(rows.last?.scope, "a/org")
        let reads = await flow.lastRecordReads
        XCTAssertEqual(reads.records, 5, "the fresh copy of one, four equal copies of the other, none of the old one")
        // The Missions reader sees one account folder: a stale copy there is still an active session.
        let map = AgentMapReader(home: f.home, recency: f.recency)
        XCTAssertEqual(ids(map.build()), ["local_mixed", "local_same"])
        XCTAssertEqual(map.lastReads.records, 2)
        // The newest copy moving to another folder moves the row.
        try f.record("mixed", daysOld: 0, scope: "d/org")
        await flow.waitForFileEvents()
        await flow.filesChanged([f.url("mixed", scope: "d/org").path])
        let moved = await flow.desktopRecords()
        XCTAssertEqual(moved.first?.scope, "d/org")
    }

    func testAQuietRefreshReadsNothingAndAWakeReadsOneRecord() async throws {
        let f = try fixture()
        for i in 0..<20 {
            try f.record("recent\(i)", daysOld: 1); try f.record("old\(i)", daysOld: 30)
            try f.transcript("cli-recent\(i)", at: f.clock.now - Fixture.day, modified: f.clock.now - Fixture.day)
            try f.transcript("cli-old\(i)", at: f.clock.now - 30 * Fixture.day, modified: f.clock.now - 30 * Fixture.day)
        }
        let engine = LiveSessions(home: f.home, reader: f.flow(f.recency))
        await engine.refresh()
        var reads = await engine.lastReads
        XCTAssertEqual(reads, SessionReads.Count(records: 20, transcripts: 20), "cold")
        await engine.start(pollProcesses: false); await engine.waitForFileEvents()
        await engine.refreshAndWait()
        reads = await engine.lastReads
        XCTAssertEqual(reads, SessionReads.Count(), "quiet")
        let map = AgentMapReader(home: f.home, recency: f.recency)
        _ = map.build()
        XCTAssertEqual(map.lastReads.records, 20)
        _ = map.build()
        XCTAssertEqual(map.lastReads.records, 0)
        try f.record("old3", daysOld: 0)
        map.filesChanged([f.url("old3").path])
        XCTAssertTrue(ids(map.build()).contains("local_old3"))
        XCTAssertEqual(map.lastReads.records, 1)
        await engine.stop()
    }

    func testThePeekIsBoundedAndReadsOnlyTopLevelFields() throws {
        let f = try fixture()
        let url = f.home.appendingPathComponent("local_peek.json")
        func peek(_ text: String) throws -> SessionRecordPeek { try Data(text.utf8).write(to: url); return try XCTUnwrap(SessionRecordPeek(path: url.path)) }
        var value = try peek(#"{"nested":{"lastActivityAt":1900000000000,"sessionId":"no"},"title":"say \"lastActivityAt\":1900000000000","list":[{"cliSessionId":"no"}],"sessionId" : "local_a","lastActivityAt" : 1800000000123.5 , "cliSessionId":"c"}"#)
        XCTAssertEqual(value.sessionID, "local_a"); XCTAssertEqual(value.cliID, "c")
        XCTAssertEqual(value.activity?.timeIntervalSince1970 ?? 0, 1_800_000_000.1235, accuracy: 0.001)
        // Past 64 KB, missing, null, or not in milliseconds: the file date decides instead.
        value = try peek("{\"sessionId\":\"local_a\",\"prompt\":\"" + String(repeating: "x", count: 70_000) + "\",\"lastActivityAt\":1800000000000}")
        XCTAssertNil(value.activity)
        for text in [#"{"sessionId":"local_a"}"#, #"{"lastActivityAt":null}"#, #"{"lastActivityAt":1800000000}"#, #"{"lastActivityAt":18"#, "[]", ""] {
            XCTAssertNil(try peek(text).activity)
        }
        // A half-written rewrite keeps the last known activity rather than the fresh file date.
        try f.record("old", daysOld: 30)
        let root = f.app.appendingPathComponent("claude-code-sessions")
        let index = SessionFileIndex(root: root, kind: .desktop, watches: false, recency: f.recency)
        XCTAssertTrue(index.files().isEmpty)
        try Data(#"{"sessionId":"local_old","#.utf8).write(to: f.url("old")); index.changed([f.url("old").resolvingSymlinksInPath().path])
        XCTAssertTrue(index.files().isEmpty)
    }
}
