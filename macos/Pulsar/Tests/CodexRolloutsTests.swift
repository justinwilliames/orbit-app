import XCTest
@testable import Pulsar

/// Rollout lines follow the shape codex-cli 0.174.0-alpha.17 writes: `session_meta`, then
/// `response_item` messages, where Codex's own context arrives as user messages first.
final class CodexRolloutsTests: XCTestCase {
    private var home: URL!
    private let fixed = ISO8601DateFormatter().date(from: "2026-12-11T02:00:00Z")!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: home) }

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func user(_ text: String) -> String {
        line(["type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]]])
    }
    @discardableResult
    private func rollout(_ id: String, daysAgo: Int = 0, lines: [String]) throws -> URL {
        let day = Calendar(identifier: .gregorian).date(byAdding: .day, value: -daysAgo, to: fixed)!
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
        let folder = home.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", parts.year!, parts.month!, parts.day!))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-2026-12-11T12-57-12-\(id).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        return file
    }
    private var meta: String {
        line(["type": "session_meta", "payload": ["id": "x", "cwd": "/Users/someone/code/app", "timestamp": "2026-12-11T01:57:12.056Z",
                                                  "base_instructions": String(repeating: "b", count: 20_000)]])
    }

    func testTitleSkipsCodexContextAndUsesWhatThePersonTyped() throws {
        let id = UUID().uuidString.lowercased()
        let file = try rollout(id, lines: [meta, user("<environment_context>\n  <cwd>/x</cwd>\n</environment_context>"),
                                           user("# AGENTS.md instructions for /x\n..."), user("Fix the flaky login test in the auth module please")])
        let date = Date(timeIntervalSince1970: 1_765_418_400)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let reader = CodexRollouts(codexHome: home, now: { self.fixed })
        let summary = try XCTUnwrap(reader.summary(thread: id.uppercased()))
        XCTAssertEqual(summary.title, "Fix the flaky login test in")
        XCTAssertEqual(summary.cwd, "/Users/someone/code/app")
        XCTAssertNotNil(summary.startedAt)
        XCTAssertEqual(summary.lastActivityAt, date)
    }

    func testCodexThreadNameWinsOverTheFirstMessage() throws {
        let id = UUID().uuidString.lowercased()
        try rollout(id, lines: [meta, user("Do the thing")])
        try Data((line(["id": id, "thread_name": "Old name", "updated_at": "x"]) + "\n"
                  + line(["id": id, "thread_name": "Release checklist", "updated_at": "y"]) + "\n").utf8)
            .write(to: home.appendingPathComponent("session_index.jsonl"))
        XCTAssertEqual(CodexRollouts(codexHome: home, now: { self.fixed }).summary(thread: id)?.title, "Release checklist")
    }

    func testReadsStopAtTheByteCap() throws {
        let id = UUID().uuidString.lowercased()
        try rollout(id, lines: [meta, user("Message after a large head")])
        let capped = CodexRollouts(codexHome: home, headBytes: 4_096, now: { self.fixed }).summary(thread: id)
        XCTAssertNotNil(capped, "The row still exists")
        XCTAssertNil(capped?.title, "A message past the cap is never read")
        XCTAssertNil(capped?.cwd, "A line cut by the cap is ignored, not half-parsed")
    }

    func testOnlyRecentDaysAreSearched() throws {
        let old = UUID().uuidString.lowercased(), recent = UUID().uuidString.lowercased()
        try rollout(old, daysAgo: 9, lines: [meta, user("Old work")])
        try rollout(recent, daysAgo: 6, lines: [meta, user("Recent work")])
        let reader = CodexRollouts(codexHome: home, days: 7, now: { self.fixed })
        XCTAssertNil(reader.summary(thread: old))
        XCTAssertEqual(reader.summary(thread: recent)?.title, "Recent work")
    }

    func testGrowingRolloutUpdatesActivityWithoutLosingTheTitle() throws {
        let id = UUID().uuidString.lowercased()
        let file = try rollout(id, lines: [meta, user("Start the migration")])
        let reader = CodexRollouts(codexHome: home, now: { self.fixed })
        XCTAssertEqual(reader.summary(thread: id)?.title, "Start the migration")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data((user("Second message") + "\n").utf8)); try handle.close()
        let later = Date(timeIntervalSince1970: 1_765_500_000)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: file.path)
        let summary = reader.summary(thread: id)
        XCTAssertEqual(summary?.title, "Start the migration")
        XCTAssertEqual(summary?.lastActivityAt, later)
    }

    func testCodexHomeComesFromTheEnvironmentWhenAbsolute() {
        let home = URL(fileURLWithPath: "/Users/a")
        XCTAssertEqual(CodexRollouts.defaultHome(environment: ["CODEX_HOME": "/opt/codex"], home: home).path, "/opt/codex")
        XCTAssertEqual(CodexRollouts.defaultHome(environment: ["CODEX_HOME": "relative"], home: home).path, "/Users/a/.codex")
    }

    /// Opt-in: reads the newest real rollout on this Mac. Set PULSAR_LIVE_CODEX=1.
    func testLiveNewestRolloutHasMetaAndNoContextTitle() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PULSAR_LIVE_CODEX"] == "1", "Live read is opt-in")
        let reader = CodexRollouts()
        let sessions = reader.root.appendingPathComponent("sessions")
        let files = FileManager.default.enumerator(at: sessions, includingPropertiesForKeys: [.contentModificationDateKey])
        var newest: (URL, Date)?
        while let file = files?.nextObject() as? URL {
            guard CodexCLI.threadID(rolloutPath: file.path) != nil,
                  let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            if date > (newest?.1 ?? .distantPast) { newest = (file, date) }
        }
        let (file, date) = try XCTUnwrap(newest, "No rollout on this Mac")
        let summary = try XCTUnwrap(reader.summary(thread: CodexCLI.threadID(rolloutPath: file.path)!))
        XCTAssertEqual(summary.lastActivityAt, date)
        XCTAssertNotNil(summary.cwd)
        XCTAssertFalse(summary.title?.hasPrefix("<") ?? false)
        XCTAssertLessThanOrEqual(summary.title?.count ?? 0, 80)
    }

    /// Opt-in: PULSAR_CODEX_THREAD and PULSAR_CODEX_TITLE name a real thread and the title a
    /// person expects (for example from jq over the same rollout).
    func testLiveNamedThreadTitle() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_LIVE_CODEX"] == "1", let thread = env["PULSAR_CODEX_THREAD"], let title = env["PULSAR_CODEX_TITLE"] else {
            throw XCTSkip("Live read is opt-in")
        }
        XCTAssertEqual(CodexRollouts().summary(thread: thread)?.title, title)
    }
}
