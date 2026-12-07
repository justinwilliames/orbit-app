import XCTest
@testable import Pulsar

final class ShellProgressTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func reading(cpu: Double, output: Date? = nil, started: Date) -> ShellProgress.Reading {
        .init(pid: 9, identity: "x", started: started, cpu: cpu, outputAt: output)
    }
    func testDayOldQuietShellIsNotRunning() {
        var tracker = ShellProgress(); let old = start.addingTimeInterval(-86_400)
        for step in 0..<90 { // a poll loop: under 1% of a core, nothing written
            XCTAssertFalse(tracker.update([reading(cpu: 40 + Double(step) * 0.03, started: old)], now: start.addingTimeInterval(Double(step) * 10)))
        }
    }
    func testCommandDoingWorkStaysThenLeavesAfterTenQuietMinutes() {
        var tracker = ShellProgress(); let old = start.addingTimeInterval(-7200)
        _ = tracker.update([reading(cpu: 100, started: old)], now: start)
        XCTAssertTrue(tracker.update([reading(cpu: 105, started: old)], now: start.addingTimeInterval(10)))
        XCTAssertTrue(tracker.update([reading(cpu: 105, started: old)], now: start.addingTimeInterval(600)))
        XCTAssertFalse(tracker.update([reading(cpu: 105, started: old)], now: start.addingTimeInterval(611)))
    }
    func testOutputCountsAndAReusedPIDDoesNotInheritProgress() {
        var tracker = ShellProgress(); let old = start.addingTimeInterval(-7200)
        XCTAssertTrue(tracker.update([reading(cpu: 1, output: start.addingTimeInterval(-60), started: old)], now: start))
        var other = reading(cpu: 1, started: old); other.identity = "y"
        XCTAssertFalse(tracker.update([other], now: start))
    }
    /// Real processes: a busy shell is seen, a sleeping one leaves nothing to count.
    func testRealShellTrees() async throws {
        func run(_ script: String) throws -> Process {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/zsh"); process.arguments = ["-c", script]
            process.standardOutput = FileHandle.nullDevice; try process.run()
            addTeardownBlock { if process.isRunning { process.terminate(); process.waitUntilExit() } }
            return process
        }
        let busy = try run("while true; do : $((i++)); done"), idle = try run("sleep 300; true")
        func cpu(_ process: Process) -> Double? { ShellProgress.shells(of: getpid()).first { $0.pid == process.processIdentifier }?.cpu }
        try await SafeSleep.sleep(nanoseconds: 500_000_000)
        let first = (try XCTUnwrap(cpu(busy)), try XCTUnwrap(cpu(idle)))
        try await SafeSleep.sleep(nanoseconds: 2_000_000_000)
        XCTAssertGreaterThan((try XCTUnwrap(cpu(busy)) - first.0) / 2, ShellProgress.busyShare)
        XCTAssertLessThan((try XCTUnwrap(cpu(idle)) - first.1) / 2, ShellProgress.busyShare)
    }
    func testIdleSessionRunningACommandIsShownWithItsOwnLabel() {
        let now = Date()
        var row = LiveSession(id: "a", title: "Fixture", startedAt: now, lastActivityAt: now.addingTimeInterval(-3600))
        row.isRunning = true; row.live = true; row.processBusy = false
        func shown() -> Bool { !LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: .init(sessions: [row])), missions: .init(), at: now).isEmpty }
        XCTAssertTrue(shown())
        row.runsCommand = true
        XCTAssertTrue(shown()); XCTAssertEqual(row.mapLabel(row.activity(now: now)), "Fixture")
        row.processBusy = true
        XCTAssertEqual(row.mapLabel(row.activity(now: now)), "Fixture")
    }
}
