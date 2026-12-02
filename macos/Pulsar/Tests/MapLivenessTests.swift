import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Work that runs without writing a transcript must stay on the map.
final class MapLivenessTests: XCTestCase {
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A real, long-lived process whose executable is named `codex`, started detached.
    private func startCodex(_ root: URL) throws -> Process {
        let source = root.appendingPathComponent("codex.c"), binary = root.appendingPathComponent("codex")
        try Data("#include <unistd.h>\nint main(void) { for (;;) sleep(60); }\n".utf8).write(to: source)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc"); compile.arguments = [source.path, "-o", binary.path]
        try compile.run(); compile.waitUntilExit()
        try XCTSkipIf(compile.terminationStatus != 0, "No C compiler on this machine")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["exec", "-c", "key=value", "Review the fixture"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        return process
    }

    func testRealCodexProcessAndQuietDesktopSessionStayOnTheMap() async throws {
        let root = try home(), codex = try startCodex(root)
        let records = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let id = UUID().uuidString, quiet = Date().addingTimeInterval(-8 * 60)
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_\(id)", "cliSessionId": id, "title": "Quiet fixture",
            "createdAt": quiet.timeIntervalSince1970 * 1000, "lastActivityAt": quiet.timeIntervalSince1970 * 1000])
            .write(to: records.appendingPathComponent("local_\(id).json"))
        // Files the desktop app keeps in the same folders.
        try Data(#"{"scheduledTasks":[]}"#.utf8).write(to: records.appendingPathComponent("scheduled-tasks.json"))
        try Data(#"{"tasks":[]}"#.utf8).write(to: records.appendingPathComponent("tasks.json"))
        let transcript = root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: quiet),
            "message": ["content": [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "swift test"]]]]])
        line.append(10); try line.write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: quiet], ofItemAtPath: transcript.path)
        let claude = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--desktop", "--resume", id]))
        let pid = Int(codex.processIdentifier)
        let probe = SessionProcessProbe()
        let engine = LiveSessions(home: root, processProvider: { [claude] + (await probe.processes()).filter { $0.pid == pid } })
        // Cold, then warm: the warm pass used to raise the reader error forever.
        for pass in 0..<3 {
            await engine.refresh()
            let snapshot = await engine.snapshot()
            XCTAssertNil(snapshot.readerError, "pass \(pass)")
            var fetch = LiveMapFetchState()
            let received = try XCTUnwrap(fetch.receive(LiveSessionsSnapshot(presentationOf: snapshot), at: Date()))
            let rows = LiveMapGraph.rows(flow: .init(), live: received, missions: .init())
            XCTAssertTrue(rows.contains { $0.cliPID == pid }, "Codex, pass \(pass)")
            XCTAssertTrue(rows.contains { $0.cliSessionId == id }, "Desktop session, pass \(pass)")
        }
        await engine.stop()
    }

    func testUnreadableRecordNeverFreezesTheMap() {
        var row = LiveSession(id: "work", title: "Work", startedAt: Date(), lastActivityAt: Date())
        row.isRunning = true; row.state = .tool
        var fetch = LiveMapFetchState(); let now = Date()
        let next = LiveSessionsSnapshot(sessions: [row], readerError: "Session record unreadable. Showing stale data.")
        XCTAssertEqual(fetch.receive(next, at: now)?.sessions.count, 1)
        XCTAssertTrue(fetch.stale(at: now.addingTimeInterval(10)))
    }

    func testPersistentCodexServicesAreNotWork() {
        for service in ["app-server", "exec-server"] {
            XCTAssertNil(SessionProcess.parse(pid: 1, arguments: ["codex", "-c", "features.code_mode_host=true", service, "--flag"]))
        }
        XCTAssertNotNil(SessionProcess.parse(pid: 1, arguments: ["codex", "exec", "-c", "a=b", "Review"]))
    }

    func testBackgroundJobSurvivesPresentation() {
        var row = LiveSession(id: "work", title: "Work", startedAt: Date(), lastActivityAt: Date())
        row.isRunning = true; row.state = .waiting_on_user
        row.recoveryEvidence = SessionRecoveryEvidence(backgroundJobs: ["shell"])
        let live = LiveSessionsSnapshot(presentationOf: .init(sessions: [row]))
        XCTAssertEqual(LiveMapGraph.rows(flow: .init(), live: live, missions: .init()).count, 1)
        row.isRunning = false
        XCTAssertTrue(LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: .init(sessions: [row])), missions: .init()).isEmpty)
    }
}
