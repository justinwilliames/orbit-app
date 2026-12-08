import Foundation
import XCTest
@testable import Pulsar

final class PermissionWaitTests: XCTestCase {
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("permission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }
    private func fixture(_ event: String, session: String = "permission-session", tool: String = "Bash", command: String = "scripts/build.sh") -> [String: Any] {
        ["hook_event_name": event, "session_id": session, "title": "Build project",
         "tool_name": tool, "tool_input": ["command": command], "notification_type": "permission_prompt"]
    }
    func testPermissionNotificationPublishesWaitingCommandWithinOneRefreshAndPostToolClears() async throws {
        let engine = LiveSessions(home: try home())
        await engine.hook("PreToolUse", body: fixture("PreToolUse"))
        let start = Date()
        await engine.hook("Notification", body: fixture("Notification"))
        await engine.refresh()
        let snapshot = await engine.snapshot()
        let inbox = InboxSnapshot()
        let row = try XCTUnwrap(snapshot.sessions.filter { $0.state == .waiting_on_user }.first)
        XCTAssertEqual(row.title, "Build project")
        XCTAssertEqual(row.activity(now: Date()), .waiting)
        XCTAssertEqual(row.tool, "Bash")
        XCTAssertEqual(row.pendingToolCall?.command, "scripts/build.sh")
        XCTAssertEqual(row.waitingDetail, "Bash: scripts/build.sh")
        XCTAssertEqual(inbox.attentionCount(snapshot), 0)
        XCTAssertTrue(SessionLink.canOpen(row.openSessionId))
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let json = try snapshot.json()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let api = try decoder.decode(LiveSessionsSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(api.sessions.first?.pendingToolCall?.command, "scripts/build.sh")
        await engine.hook("PostToolUse", body: fixture("PostToolUse"))
        await engine.refresh()
        let cleared = await engine.snapshot()
        XCTAssertTrue(cleared.sessions.filter { $0.state == .waiting_on_user }.isEmpty)
        XCTAssertNil(cleared.sessions.first?.pendingToolCall)
        XCTAssertEqual(inbox.attentionCount(cleared), 0)
        await engine.stop()
    }
    func testWaitingSurvivesAnHourAndClearsOnEachLifecycleEdge() async throws {
        for event in ["UserPromptSubmit", "Stop", "PostToolUse", "PostToolUseFailure"] {
            let engine = LiveSessions(home: try home())
            let now = Date()
            await engine.hook("PreToolUse", body: fixture("PreToolUse"), now: now)
            await engine.hook("Notification", body: fixture("Notification"), now: now)
            await engine.refresh(now: now.addingTimeInterval(3601))
            let waiting = await engine.snapshot(now: now.addingTimeInterval(3601))
            XCTAssertEqual(waiting.live.first?.state, .waiting_on_user)
            await engine.hook(event, body: fixture(event), now: now.addingTimeInterval(3602))
            let cleared = await engine.snapshot(now: now.addingTimeInterval(3602))
            XCTAssertNotEqual(cleared.sessions.first?.state, .waiting_on_user)
            XCTAssertNil(cleared.sessions.first?.pendingToolCall)
            if event == "PostToolUseFailure" {
                XCTAssertEqual(cleared.sessions.first?.recoveryEvidence?.permissionPending, false)
                XCTAssertTrue(cleared.sessions.first?.recoveryEvidence?.openTools.isEmpty == true)
            }
            await engine.stop()
        }
    }
    func testLatestPreToolIsSessionScopedTruncatedAndUnrelatedNotificationsDoNothing() async throws {
        let engine = LiveSessions(home: try home())
        await engine.hook("PreToolUse", body: fixture("PreToolUse", command: "old"))
        await engine.hook("PreToolUse", body: fixture("PreToolUse", command: String(repeating: "x", count: 250)))
        await engine.hook("PreToolUse", body: fixture("PreToolUse", session: "other-session", command: "other"))
        var idle = fixture("Notification"); idle["notification_type"] = "idle_prompt"
        await engine.hook("Notification", body: idle)
        var snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.sessions.filter { $0.state == .waiting_on_user }.isEmpty)
        await engine.hook("Notification", body: fixture("Notification"))
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sessions.filter { $0.state == .waiting_on_user }.first?.pendingToolCall?.command, String(repeating: "x", count: 200))
        XCTAssertEqual(snapshot.sessions.first { $0.id == "other-session" }?.state, .tool)
        await engine.hook("PostToolUse", body: fixture("PostToolUse"))
        var read = fixture("PreToolUse", tool: "Read")
        read["tool_input"] = ["file_path": "/project/Sources/Main.swift"]
        await engine.hook("PreToolUse", body: read)
        await engine.hook("Notification", body: fixture("Notification"))
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sessions.filter { $0.state == .waiting_on_user }.first?.waitingDetail, "Read: /project/Sources/Main.swift")
        await engine.stop()
    }
    func testOrchestratorWithoutMatchingPermissionNotificationIsNeverFlagged() async throws {
        let engine = LiveSessions(home: try home())
        var body = fixture("Notification", session: "orchestrator")
        body["title"] = "Orchestrator"
        await engine.hook("Notification", body: body)
        await engine.hook("PermissionRequest", body: body)
        var snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.sessions.filter { $0.state == .waiting_on_user }.isEmpty)
        await engine.hook("PreToolUse", body: fixture("PreToolUse", session: "orchestrator"))
        body["message"] = "Claude is waiting for your input"
        await engine.hook("Notification", body: body)
        snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.sessions.filter { $0.state == .waiting_on_user }.isEmpty)
        XCTAssertNotEqual(snapshot.sessions.first?.permissionRequested, true)
        await engine.stop()
    }

    func testDesktopWaitShowsCommandKnownFromTranscriptWithoutHooks() async throws {
        let home = try home(), engine = LiveSessions(home: home)
        let now = Date()
        let record = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope/local_desktop.json")
        let transcript = home.appendingPathComponent(".claude/projects/project/permission-session.jsonl")
        for file in [record, transcript] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_desktop", "cliSessionId": "permission-session", "title": "Build project",
            "lastActivityAt": now.timeIntervalSince1970 * 1000, "postTurnSummary": ["status_category": "needs_action"]]).write(to: record)
        var line = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: now),
            "message": ["role": "assistant", "content": [["type": "tool_use", "name": "Bash", "input": ["command": "scripts/build.sh"]]]]])
        line.append(10); try line.write(to: transcript)
        await engine.refresh(now: now)
        let snapshot = await engine.snapshot(now: now)
        XCTAssertEqual(snapshot.sessions.filter { $0.state == .waiting_on_user }.first?.waitingDetail, "Bash: scripts/build.sh")
        await engine.stop()
    }

    func testDesktopNeedsInputAndActionKeepKnownCommandAndDoNotUndoPostToolClear() async throws {
        for category in ["needs_input", "needs_action"] {
            let home = try home(), engine = LiveSessions(home: home)
            let now = Date()
            await engine.hook("PreToolUse", body: fixture("PreToolUse"), now: now)
            let record = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope/local_desktop.json")
            try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["sessionId": "local_desktop", "cliSessionId": "permission-session", "title": "Build project",
                "lastActivityAt": now.timeIntervalSince1970 * 1000, "postTurnSummary": ["status_category": category]])
                .write(to: record)
            await engine.refresh(now: now)
            let waiting = await engine.snapshot(now: now)
            let row = try XCTUnwrap(waiting.sessions.filter { $0.state == .waiting_on_user }.first)
            XCTAssertEqual(row.id, "local_desktop")
            XCTAssertEqual(row.waitingDetail, "Bash: scripts/build.sh")
            let later = await engine.snapshot(now: now.addingTimeInterval(3601))
            XCTAssertEqual(later.sessions.filter { $0.state == .waiting_on_user }.first?.id, "local_desktop")
            await engine.hook("PostToolUse", body: fixture("PostToolUse"), now: now.addingTimeInterval(1))
            await engine.refresh(now: now.addingTimeInterval(1))
            let cleared = await engine.snapshot(now: now.addingTimeInterval(1))
            XCTAssertTrue(cleared.sessions.filter { $0.state == .waiting_on_user }.isEmpty)
            await engine.stop()
        }
    }
}
