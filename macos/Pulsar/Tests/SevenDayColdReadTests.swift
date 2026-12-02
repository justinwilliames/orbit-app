import Foundation
import XCTest
@testable import Pulsar

/// 3,600 records in four account folders, 250 of them active this week, and a transcript per
/// session. Uses only seams that exist with and without the window, so the same file measures both.
/// PULSAR_WINDOW_RECORD_KB sets the record size (default 8).
final class SevenDayColdReadTests: XCTestCase {
    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0, running = true
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let now = ProcessMemory.physicalFootprint() ?? 0
                    lock.withLock { value = max(value, now) }
                    usleep(2_000)
                }
            }
        }
        func stop() -> UInt64 { lock.withLock { running = false; return value } }
    }
    private func measure<T>(_ name: String, _ body: () async -> T) async -> T {
        let before = ProcessMemory.physicalFootprint() ?? 0, peak = Peak()
        let start = ProcessInfo.processInfo.systemUptime
        let result = await body()
        let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
        usleep(5_000)
        let top = peak.stop()
        print("SEVEN DAY COLD: \(name) ms=\(Int(ms)) peak_added_kb=\((max(top, before) - before) / 1024) peak_kb=\(top / 1024)")
        return result
    }

    func testColdAndQuietCostOnALargeArchive() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let kilobytes = Int(ProcessInfo.processInfo.environment["PULSAR_WINDOW_RECORD_KB"] ?? "") ?? 8
        let padding = String(repeating: "sample text ", count: kilobytes * 1024 / 12)
        let now = Date(), projects = home.appendingPathComponent(".claude/projects/project")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let sessions = 900, recent = 250 / 4 + 1   // 62 sessions with four recent copies and one with two
        for scope in 0..<4 {
            let folder = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account\(scope)/org")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for id in 0..<sessions {
                let active = id < recent - 1 || (id == recent - 1 && scope < 2)
                let at = now.addingTimeInterval(active ? -86_400 : -Double(8 + id % 80) * 86_400)
                let raw = "{\"sessionId\":\"local_\(id)\",\"cliSessionId\":\"cli-\(id)\",\"title\":\"Sample work \(id)\",\"lastActivityAt\":\(Int(at.timeIntervalSince1970 * 1000)),\"notes\":\"\(padding)\"}"
                try Data(raw.utf8).write(to: folder.appendingPathComponent("local_\(id).json"))
            }
        }
        let dates = ISO8601DateFormatter()
        for id in 0..<sessions {
            let at = now.addingTimeInterval(id < recent ? -86_400 : -Double(8 + id % 80) * 86_400)
            let line = "{\"type\":\"assistant\",\"timestamp\":\"\(dates.string(from: at))\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"sample\"}]}}\n"
            let url = projects.appendingPathComponent("cli-\(id).jsonl")
            try Data(String(repeating: line, count: 200).utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: url.path)
        }

        let flow = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let rows = await measure("records_cold") { await flow.desktopRecords() }
        let parsed = await flow.cachedRecordCount
        let checks = await flow.recordFileChecks
        _ = await measure("records_quiet") { await flow.desktopRecords(trustEvents: true) }
        let quietChecks = await flow.recordFileChecks - checks

        let map = AgentMapReader(home: home)
        let board = await measure("missions_cold") { map.build() }
        _ = await measure("missions_quiet") { map.build() }

        let engine = LiveSessions(home: home, reader: RoutingFlowReader(home: home, minimumPollInterval: 0))
        await measure("engine_cold") { await engine.refresh(now: now) }
        let transcripts = await engine.transcriptFilesProcessed
        await measure("engine_quiet") { await engine.refresh(now: now) }
        let bytes = await engine.bytesRead
        print("SEVEN DAY COLD RESULT: record_kb=\(kilobytes) records_parsed=\(parsed) record_rows=\(rows.count) quiet_record_checks=\(quietChecks) missions_parsed=\(map.cachedRecordCount) missions_sessions=\(board.sessionFileCount) transcripts_processed=\(transcripts) transcript_bytes=\(bytes)")
        if ProcessInfo.processInfo.environment["PULSAR_WINDOW_BASELINE"] == nil {
            XCTAssertEqual(parsed, 250)
            XCTAssertEqual(rows.count, recent)
            XCTAssertEqual(map.cachedRecordCount, recent)
            XCTAssertEqual(transcripts, recent)
        }
        await engine.stop()
    }
}
