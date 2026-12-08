import XCTest
@testable import Pulsar

/// One-shot headless processes (`claude -p` from tests, helpers or scripts) must not
/// fill the live map with "Claude CLI" nodes after they exit (8 Dec 2026: 57 such rows).
final class OneShotLingerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func exitedOneShot(title: String = "Claude CLI") -> LiveSession {
        var row = LiveSession(id: UUID().uuidString, cliSessionId: nil, title: title, startedAt: start, lastActivityAt: start)
        row.isHeadless = true; row.processGone = true; row.isRunning = false; row.state = .idle
        return row
    }

    func testExitedUnnamedOneShotLeavesAfterLinger() {
        let row = exitedOneShot()
        XCTAssertTrue(row.isUnnamedOneShot)
        XCTAssertTrue(row.isLive(at: start.addingTimeInterval(60)))
        XCTAssertFalse(row.isLive(at: start.addingTimeInterval(LiveSession.oneShotLinger)))
        XCTAssertFalse(exitedOneShot(title: "Codex exec").isLive(at: start.addingTimeInterval(121)))
    }

    func testRunningProcessStays() {
        var row = exitedOneShot(); row.processGone = nil; row.isRunning = true
        XCTAssertFalse(row.isUnnamedOneShot)
        XCTAssertTrue(row.isLive(at: start.addingTimeInterval(3_600)))
    }

    func testNamedChildOrDesktopRowsKeepTheNormalWindow() {
        var named = exitedOneShot(title: "Build text audit page")
        XCTAssertFalse(named.isUnnamedOneShot)
        XCTAssertTrue(named.isLive(at: start.addingTimeInterval(300)))
        var child = exitedOneShot(); child.parentId = "parent"
        XCTAssertTrue(child.isLive(at: start.addingTimeInterval(300)))
        var desktop = exitedOneShot(); desktop.isHeadless = false
        XCTAssertTrue(desktop.isLive(at: start.addingTimeInterval(300)))
        named.processGone = nil
        XCTAssertTrue(named.isLive(at: start.addingTimeInterval(300)))
    }

    func testOneShotWithOpenQuestionStays() {
        var row = exitedOneShot(); row.desktopQuestion = true
        XCTAssertFalse(row.isUnnamedOneShot)
    }

    func testSnapshotRunsNeverResolveARealCLI() {
        let real = URL(fileURLWithPath: "/usr/local/bin/claude")
        XCTAssertNil(NativeChatModel.cliResolver(snapshot: true, { real })())
        XCTAssertEqual(NativeChatModel.cliResolver(snapshot: false, { real })(), real)
    }
}
