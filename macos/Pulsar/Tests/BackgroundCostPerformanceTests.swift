import Darwin
import Foundation
import XCTest
@testable import Pulsar

/// Real readers and filesystem events, isolated from the rest of XCTest. Fixture creation and
/// cold indexing are outside the CPU window. PULSAR_PERF_TEST=1 runs 30 s writing + 30 s idle.
final class BackgroundCostPerformanceTests: XCTestCase {
    func testBackgroundCost() async throws {
        let env = ProcessInfo.processInfo.environment
        if env["PULSAR_BACKGROUND_CHILD"] != "1" {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-background-\(UUID()).log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: log) }
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest", "PulsarTests.BackgroundCostPerformanceTests/testBackgroundCost", Bundle(for: Self.self).bundlePath]
            process.environment = env.merging(["PULSAR_BACKGROUND_CHILD": "1"]) { _, new in new }
            process.standardOutput = output; process.standardError = output
            try process.run()
            let deadline = Date().addingTimeInterval(150)
            while process.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(100)) }
            if process.isRunning { process.terminate(); XCTFail("Background harness timed out") }
            let result = try String(contentsOf: log, encoding: .utf8)
            print(result)
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 0, result) }
            XCTAssertTrue(result.contains("PULSAR_BACKGROUND phase=writing"), result)
            return
        }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-background-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent(".claude/projects/fixture")
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        func write(_ object: [String: Any], to url: URL) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: url)
        }
        try write(["commandCentreSessionId": "local_fixture-0"], to: home.appendingPathComponent(".claude/command-centre.json"))
        for i in 0..<3000 {
            // Both active and historical fixtures carry their real conversation age;
            // filesystem dates cannot establish liveness.
            let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(i < 800 ? -120 : -3600))
            let url = projects.appendingPathComponent("fixture-\(i).jsonl")
            var lines = Data()
            let records: [[String: Any]] = [
                ["type": "custom-title", "customTitle": "Fixture session \(i)", "timestamp": stamp],
                ["type": "user", "timestamp": stamp, "message": ["role": "user", "content": "Inspect Sources/Example.swift"]],
                ["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "content": [["type": "tool_use", "id": "read-\(i)", "name": "Read", "input": ["file_path": "Sources/Example.swift"]]]]],
                ["type": "user", "timestamp": stamp, "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "read-\(i)", "content": "File contents"]]]]
            ]
            for record in records { lines.append(try JSONSerialization.data(withJSONObject: record)); lines.append(10) }
            try lines.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(i < 800 ? -120 : -3600)], ofItemAtPath: url.path)
            if i < 800 {
                try write(["sessionId": "local_fixture-\(i)", "cliSessionId": "fixture-\(i)", "title": "Fixture session \(i)",
                           "lastActivityAt": Date().addingTimeInterval(-120).timeIntervalSince1970 * 1000],
                          to: desktop.appendingPathComponent("local_fixture-\(i).json"))
            }
        }
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let map = AgentMapReader(home: home)
        let engine = LiveSessions(home: home, reader: reader)
        await engine.start(pollProcesses: false)
        let published = await engine.publishedSnapshot()
        _ = await reader.read(live: published)
        _ = map.build(live: published)
        // The fallback may register thousands of vnodes after the cold read.
        // Drain registration and its reconciliation before measuring steady work.
        await map.waitForFileEvents()
        await engine.waitForFileEvents()
        _ = await reader.read(live: engine.publishedSnapshot())
        _ = map.build(live: await engine.publishedSnapshot())
        try await SafeSleep.sleep(.milliseconds(1200))
        func cpu() -> Double {
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let full = env["PULSAR_PERF_TEST"] == "1"
        for phase in ["writing", "idle"] {
            let duration = full ? 30.0 : (phase == "writing" ? 3.0 : 1.5)
            let start = Date(), startCPU = cpu(), startBytes = await engine.bytesRead
            let initialTimingCount = await engine.refreshTimings.count
            var append = 0, tick = 0, maximumLatency = 0.0
            var requestTimings: [Double] = []
            while Date().timeIntervalSince(start) < duration {
                if phase == "writing", Date().timeIntervalSince(start) >= Double(append) * 2 {
                    let writtenAt = Date()
                    for i in 0..<3 {
                        let url = projects.appendingPathComponent("fixture-\(i).jsonl")
                        let line: [String: Any] = ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date()),
                            "message": ["role": "assistant", "content": "Working step \(append)"]]
                        let handle = try FileHandle(forWritingTo: url)
                        try handle.seekToEnd(); try handle.write(contentsOf: JSONSerialization.data(withJSONObject: line)); try handle.write(contentsOf: Data([10])); try handle.close()
                    }
                    let expected = "Working step \(append)"
                    var delivered = false
                    repeat {
                        let value = await engine.publishedSnapshot()
                        delivered = (0..<3).allSatisfy { i in value.sessions.first { $0.id == "local_fixture-\(i)" }?.status == expected }
                        if !delivered { try await SafeSleep.sleep(.milliseconds(20)) }
                    } while !delivered && Date().timeIntervalSince(writtenAt) < 1
                    maximumLatency = max(maximumLatency, Date().timeIntervalSince(writtenAt) * 1000)
                    XCTAssertTrue(delivered, "All three file events must publish within one second without a manual refresh")
                    append += 1
                }
                let requestStart = Date()
                await engine.refreshAndWait()
                requestTimings.append(Date().timeIntervalSince(requestStart) * 1000)
                let live = await engine.publishedSnapshot()
                // Exercise evidence consumers as well as the retention checks inside refresh.
                for row in live.sessions.prefix(3) { _ = row.recoveryEvidence?.needsMonitoring; _ = row.recoveryEvidence?.loop?.signals(now: Date()) }
                if tick % 6 == 0 { _ = await reader.read(live: live) }
                if tick % 10 == 0 { _ = map.build(live: live) }
                tick += 1
                try await SafeSleep.sleep(.milliseconds(500))
            }
            let wall = Date().timeIntervalSince(start), used = cpu() - startCPU
            let timings = Array(await engine.refreshTimings.dropFirst(initialTimingCount))
            let sorted = timings.sorted(), mean = timings.reduce(0, +) / Double(timings.count)
            print(String(format: "PULSAR_BACKGROUND phase=%@ wall_s=%.3f process_cpu_s=%.6f process_cpu_pct=%.3f refresh_mean_ms=%.3f refresh_p95_ms=%.3f refresh_max_ms=%.3f polls=%d appended_lines=%d bytes_read=%llu", phase, wall, used, used / wall * 100, mean, sorted[min(sorted.count - 1, sorted.count * 95 / 100)], sorted.last!, tick, append * 3, await engine.bytesRead - startBytes))
            print(String(format: "PULSAR_BACKGROUND phase=%@ request_mean_ms=%.3f file_to_snapshot_max_ms=%.3f", phase, requestTimings.reduce(0, +) / Double(requestTimings.count), maximumLatency))
            if phase == "idle" { let after = await engine.bytesRead; XCTAssertEqual(after, startBytes, "Idle reconciliation must not replay any transcripts") }
            // Generous CI guard for unoptimized builds and busy shared hosts (target: 3%/1%).
            XCTAssertLessThan(used / wall, 0.25, "Background work regressed toward a saturated core")
        }
        await engine.stop()
    }
}
