import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class PermissionCardTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("permission-card-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func request(_ home: URL, command: String = "echo READY") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["session": "permission-fixture", "name": "Build fixture", "cwd": home.path,
            "tool_name": "Bash", "input": ["command": command]])
    }
    @MainActor
    private func seedPrompt(_ center: PermissionCenter, session: String = "permission-fixture", tool: String = "Bash", command: String = "echo READY") {
        center.observeHook("PreToolUse", body: ["session_id": session, "tool_name": tool, "tool_input": ["command": command]])
        center.observeHook("Notification", body: ["session_id": session, "notification_type": "permission_prompt", "message": "Claude needs your permission to use " + tool])
    }
    @MainActor
    private func waitForCard(_ center: PermissionCenter) async throws -> PermissionPrompt {
        let deadline = Date().addingTimeInterval(4)
        while !center.pending.contains(where: \.hosted) && Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
        return try XCTUnwrap(center.pending.first(where: \.hosted))
    }
    @MainActor
    func testRequestPreservesAccountBeforeLiveSessionDiscovery() throws {
        let home = try home(), center = PermissionCenter(home: home)
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: request(home)) as? [String: Any])
        body["account"] = "Work"
        let id = try XCTUnwrap(center.enqueue(JSONSerialization.data(withJSONObject: body), completion: { _ in }))
        let prompt = try XCTUnwrap(center.pending.first)
        XCTAssertEqual(prompt.account, "Work")
        XCTAssertEqual(prompt.session, "permission-fixture")
        XCTAssertEqual(prompt.tool, "Bash")
        XCTAssertEqual(prompt.command, "echo READY")
        XCTAssertEqual(prompt.project, home.path)
        center.withdraw(id)
    }

    @MainActor
    func testAllowDenyTimeoutAndFeed() async throws {
        for choice in [PermissionCenter.Choice.once, .deny] {
            let home = try home(), center = PermissionCenter(home: home)
            seedPrompt(center)
            let data = try request(home)
            let task = Task { await center.request(data) }
            let start = Date(), prompt = try await waitForCard(center)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5)
            XCTAssertEqual(prompt.name, "Build fixture")
            XCTAssertEqual(prompt.shownCommand, "echo READY")
            center.userClicked(prompt.id, choice: choice)
            center.userClicked(prompt.id, choice: .once) // a replay never grants twice
            let response = await task.value
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
            XCTAssertEqual(answer["behavior"] as? String, choice == .once ? "allow" : "deny", String(describing: answer))
            if choice == .once { XCTAssertEqual((answer["updatedInput"] as? [String: String])?["command"], "echo READY") }
            XCTAssertTrue(center.pending.isEmpty)
            let feed = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl"), encoding: .utf8)
            let lines = try feed.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String]) }
            XCTAssertEqual(lines.map { $0["state"]! }, ["waiting", choice == .once ? "allowed" : "denied"])
            XCTAssertNil(lines.first?["by"])
            XCTAssertEqual(lines.last?["by"], "user-click")
            XCTAssertTrue(lines.allSatisfy { $0["session"] == "permission-fixture" })
        }
        let home = try home(), center = PermissionCenter(home: home, timeout: 40_000_000)
        let data = try request(home)
        let task = Task { await center.request(data) }
        _ = try await waitForCard(center)
        let response = await task.value
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertEqual(answer["behavior"] as? String, "deny")
        XCTAssertEqual(center.prompts.last?.state, "timeout")
        let feed = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl"), encoding: .utf8)
        XCTAssertTrue(feed.contains("\"by\":\"timeout\""))
    }
    @MainActor
    func testAlwaysAllowIsOneExactAtomicRuleAndPreservesSettings() async throws {
        let home = try home(), center = PermissionCenter(home: home)
        let settings = home.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"env\":{\"FIXTURE\":\"1\"},\"permissions\":{\"deny\":[\"Bash(rm *)\"]}}".utf8).write(to: settings)
        var before = stat(); XCTAssertEqual(lstat(settings.path, &before), 0)
        for _ in 0..<2 {
            let data = try request(home), task = Task { await center.request(data) }
            let prompt = try await waitForCard(center)
            XCTAssertEqual(prompt.exactRule, "Bash(echo READY)")
            center.userClicked(prompt.id, choice: .project)
            let response = await task.value
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
            XCTAssertEqual(answer["behavior"] as? String, "allow")
        }
        var after = stat(); XCTAssertEqual(lstat(settings.path, &after), 0)
        XCTAssertNotEqual(before.st_ino, after.st_ino, "Atomic replacement must replace the inode")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        XCTAssertEqual(object["env"] as? [String: String], ["FIXTURE": "1"])
        let permissions = try XCTUnwrap(object["permissions"] as? [String: [String]])
        XCTAssertEqual(permissions["allow"], ["Bash(echo READY)"])
        XCTAssertEqual(permissions["deny"], ["Bash(rm *)"])
        for command in ["echo *", "echo READY\necho hidden", String(repeating: "x", count: 201), "echo (wild)"] {
            var prompt = try XCTUnwrap(center.prompts.first); prompt.command = command
            XCTAssertNil(prompt.exactRule)
        }
    }
    @MainActor
    func testDesktopCardsCannotAnswerAndShowSameDetail() throws {
        let center = PermissionCenter(home: try home())
        var row = LiveSession(id: "local_fixture", cliSessionId: "cli-fixture", title: "Build fixture", state: .waiting_on_user,
            tool: "Bash", startedAt: Date(), lastActivityAt: Date())
        row.permissionRequested = true; row.pendingToolCall = .init(tool: "Bash", input: ["command": "echo READY"])
        seedPrompt(center, session: "cli-fixture")
        center.observe(LiveSessionsSnapshot(sessions: [row]))
        let prompt = try XCTUnwrap(center.pending.first)
        XCTAssertFalse(prompt.hosted); XCTAssertNil(prompt.exactRule)
        center.userClicked(prompt.id, choice: .once)
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertEqual(prompt.shownCommand, "echo READY")
        XCTAssertEqual(prompt.session, "local_fixture")
        center.observe(LiveSessionsSnapshot(sessions: [row]))
        XCTAssertEqual(center.pending.count, 1)
        center.observeHook("Stop", body: ["session_id": "cli-fixture"])
        XCTAssertTrue(center.pending.isEmpty)
    }
    @MainActor
    func testHookObservationUpgradesToHostedCardWithoutDuplicatingFeed() async throws {
        let home = try home(), center = PermissionCenter(home: home)
        var row = LiveSession(id: "local_fixture", cliSessionId: "permission-fixture", title: "Build fixture", state: .waiting_on_user,
            tool: "Bash", startedAt: Date(), lastActivityAt: Date())
        row.permissionRequested = true; row.pendingToolCall = .init(tool: "Bash", input: ["command": "echo READY"])
        seedPrompt(center)
        center.observe(LiveSessionsSnapshot(sessions: [row]))
        let observed = try XCTUnwrap(center.pending.first)
        let data = try request(home), task = Task { await center.request(data) }
        for _ in 0..<100 {
            if center.pending.first?.hosted == true { break }
            try await SafeSleep.sleep(.milliseconds(5))
        }
        let hosted = try XCTUnwrap(center.pending.first)
        XCTAssertEqual(hosted.id, observed.id); XCTAssertTrue(hosted.hosted)
        center.observe(LiveSessionsSnapshot(sessions: [row]))
        XCTAssertEqual(center.pending.count, 1)
        center.userClicked(hosted.id, choice: .once)
        _ = await task.value
        let feed = try String(contentsOf: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl"), encoding: .utf8)
        XCTAssertEqual(feed.split(separator: "\n").count, 2)
    }

    @MainActor
    func testNewDesktopWaitAfterHostedOutcomeIsStillVisibleAndAliasesResolve() async throws {
        let home = try home(), center = PermissionCenter(home: home)
        let data = try request(home), task = Task { await center.request(data) }
        let prompt = try await waitForCard(center)
        center.userClicked(prompt.id, choice: .deny)
        _ = await task.value
        var row = LiveSession(id: "local_fixture", cliSessionId: prompt.session, title: "Build fixture", state: .waiting_on_user,
            tool: "Bash", startedAt: Date(), lastActivityAt: Date().addingTimeInterval(1))
        row.permissionRequested = true; row.pendingToolCall = .init(tool: "Bash", input: ["command": "echo READY"])
        seedPrompt(center)
        center.observe(LiveSessionsSnapshot(sessions: [row]))
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertFalse(try XCTUnwrap(center.pending.first).hosted)
        center.observeHook("PostToolUse", body: ["session_id": prompt.session])
        XCTAssertTrue(center.pending.isEmpty)
        XCTAssertEqual(center.prompts.last?.state, "denied")
    }

    @MainActor
    func testIdleNotificationsAndOrchestratorSnapshotsNeverWritePermissionRows() throws {
        let home = try home(), center = PermissionCenter(home: home)
        var orchestrator = LiveSession(id: "orchestrator", cliSessionId: "orchestrator", title: "Orchestrator",
            state: .waiting_on_user, tool: "Permission", startedAt: Date(), lastActivityAt: Date())
        orchestrator.permissionRequested = true
        center.observe(LiveSessionsSnapshot(sessions: [orchestrator]))
        center.observeHook("PreToolUse", body: ["session_id": "orchestrator", "tool_name": "Bash", "tool_input": ["command": "echo READY"]])
        center.observeHook("Notification", body: ["session_id": "orchestrator", "notification_type": "idle_prompt", "message": "Claude is waiting for your input"])
        center.observeHook("Notification", body: ["session_id": "orchestrator", "notification_type": "permission_prompt", "message": "Claude is waiting for your input"])
        XCTAssertTrue(center.pending.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl").path))
    }

    @MainActor
    func testStartupHistoricalTranscriptsWriteZeroPermissionRows() async throws {
        let home = try home(), center = PermissionCenter(home: home), live = LiveSessions(home: home)
        let transcript = home.appendingPathComponent(".claude/projects/fixture/historical.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": "2026-10-01T00:00:00Z",
            "message": ["content": [["type": "tool_use", "id": "old", "name": "Bash", "input": ["command": "echo old"]]]]])
        data.append(10); try data.write(to: transcript)
        await live.refresh()
        center.observe(await live.snapshot())
        center.observe(await live.snapshot())
        XCTAssertTrue(center.pending.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl").path))
        await live.stop()
    }

    @MainActor
    func testRealPromptRequiresLatestSessionToolAndWritesExactlyOneUnattributedWaitingRow() throws {
        let home = try home(), center = PermissionCenter(home: home)
        let notification: [String: Any] = ["session_id": "fixture", "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"]
        center.observeHook("Notification", body: notification) // no PreToolUse
        center.observeHook("PreToolUse", body: ["session_id": "other", "tool_name": "Bash", "tool_input": ["command": "wrong session"]])
        center.observeHook("Notification", body: notification)
        center.observeHook("PreToolUse", body: ["session_id": "fixture", "tool_name": "Bash", "tool_input": [:]])
        center.observeHook("Notification", body: notification) // empty command
        center.observeHook("PreToolUse", body: ["session_id": "fixture", "tool_name": "Read", "tool_input": ["file_path": "/tmp/file"]])
        center.observeHook("Notification", body: notification) // wrong tool
        XCTAssertTrue(center.pending.isEmpty)
        center.observeHook("PreToolUse", body: ["session_id": "fixture", "tool_name": "Bash", "tool_input": ["command": "old command"]])
        center.observeHook("PreToolUse", body: ["session_id": "fixture", "tool_name": "Bash", "tool_input": ["command": "echo READY"]])
        center.observeHook("Notification", body: notification)
        center.observeHook("Notification", body: notification)
        center.observeHook("PostToolUse", body: ["session_id": "fixture"])
        let data = try Data(contentsOf: home.appendingPathComponent(".claude/pulsar/permission-feed.jsonl"))
        let lines = try String(decoding: data, as: UTF8.self).split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String]) }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?["tool"], "Bash"); XCTAssertEqual(lines.first?["command"], "echo READY")
        XCTAssertEqual(lines.first?["state"], "waiting"); XCTAssertNil(lines.first?["by"])
        XCTAssertTrue(center.pending.isEmpty)
    }

    @MainActor
    func testFakeCLIMCPProducesSharedCardsAndResumesOnClick() async throws {
        for choice: PermissionCenter.Choice? in [.once, .deny, nil] {
            let home = try home(), center = PermissionCenter(home: home, timeout: choice == nil ? 3_000_000_000 : 600_000_000_000)
            try FileManager.default.createDirectory(at: home.appendingPathComponent(".pulsar"), withIntermediateDirectories: true)
            try Data("fixture-token".utf8).write(to: home.appendingPathComponent(".pulsar/daemon-token"))
            // A file-backed HTTP transport is used because the test environment can
            // forbid bind(2). The actual shipped approve tool still builds its POST;
            // the fixture forwards that body to the daemon's production handler.
            let transport = #"""
            import io, json, os, pathlib, time, urllib.request
            root = pathlib.Path(os.environ["HOME"])
            def open_request(self, request, timeout=None):
                assert request.full_url == "http://127.0.0.1:7865/permissions/request"
                assert request.get_header("X-pulsar-token") == "fixture-token"
                temporary = root / "request.tmp"
                temporary.write_bytes(request.data)
                temporary.replace(root / "daemon-request.json")
                deadline = time.monotonic() + 15
                response = root / "daemon-response.json"
                while not response.exists() and time.monotonic() < deadline:
                    time.sleep(0.005)
                return io.BytesIO(response.read_bytes())
            urllib.request.OpenerDirector.open = open_request
            """#
            try transport.write(to: home.appendingPathComponent("sitecustomize.py"), atomically: true, encoding: .utf8)
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/pulsar-permissions.py")
            // This subprocess is the fake CLI: initialize, discover, and invoke the
            // actual shipped MCP server. No Claude binary, account or real turn.
            let child = Process(), input = Pipe(), output = Pipe()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = [script.path, "--session", "permission-fixture", "--name", "Build fixture", "--cwd", home.path]
            var env = ProcessInfo.processInfo.environment; env["HOME"] = home.path
            env["PYTHONPATH"] = home.path
            env.removeValue(forKey: "PULSAR_PERMISSION_URL")
            child.environment = env; child.standardInput = input; child.standardOutput = output
            try child.run()
            try output.fileHandleForWriting.close()
            try input.fileHandleForReading.close()
            defer { if child.isRunning { child.terminate() } }
            for object: [String: Any] in [
                ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2024-11-05"]],
                ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
                ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "approve", "arguments": ["tool_name": "Bash", "input": ["command": "echo READY"]]]]
            ] { try input.fileHandleForWriting.write(contentsOf: ChatWire.line(object)) }
            try input.fileHandleForWriting.close()
            let forwarded = Task { @MainActor in
                let file = home.appendingPathComponent("daemon-request.json")
                let deadline = Date().addingTimeInterval(4)
                while !FileManager.default.fileExists(atPath: file.path) && Date() < deadline { try await SafeSleep.sleep(.milliseconds(5)) }
                let response = await PulsarHTTPServer.permissionRequest(try Data(contentsOf: file), center: center)
                // Publish the transport response only after its bytes are complete.
                // The file-backed client polls existence, like a completed HTTP body.
                let temporary = home.appendingPathComponent("response.tmp")
                try response.write(to: temporary)
                try FileManager.default.moveItem(at: temporary, to: home.appendingPathComponent("daemon-response.json"))
            }
            let start = Date(), prompt = try await waitForCard(center)
            // Chat links to the single decision surface in Needs you.
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: HStack {
                PermissionSummary(center: center)
                AnswerInboxView(inbox: AnswerInbox(outbox: InboxOutbox(home: home)), permissions: center)
            })
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isOnAnyScreen)
            XCTAssertEqual(center.pending.count, 1)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5)
            let api = try PulsarHTTPServer.permissionSnapshot(center: center)
            XCTAssertEqual(try JSONDecoder().decode([PermissionPrompt].self, from: api).first?.id, prompt.id)
            if let choice {
                center.userClicked(prompt.id, choice: choice)
                XCTAssertEqual(center.prompts.first { $0.id == prompt.id }?.state, choice == .once ? "allowed" : "denied")
            }
            let deadline = Date().addingTimeInterval(8)
            while child.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
            XCTAssertFalse(child.isRunning)
            try await forwarded.value
            let lines = try output.fileHandleForReading.readToEnd() ?? Data()
            let messages = try String(decoding: lines, as: UTF8.self).split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
            let result = try XCTUnwrap(messages.first { $0["id"] as? Int == 3 }?["result"] as? [String: Any])
            let content = try XCTUnwrap(result["content"] as? [[String: String]])
            let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(content.first?["text"]).utf8)) as? [String: Any])
            XCTAssertEqual(answer["behavior"] as? String, choice == .once ? "allow" : "deny", String(describing: answer))
            if choice == .once { XCTAssertEqual((answer["updatedInput"] as? [String: String])?["command"], "echo READY") }
            else { XCTAssertNotNil(answer["message"]) }
            if choice == nil { XCTAssertEqual(center.prompts.last?.state, "timeout") }
            window.close()
        }
    }
}
