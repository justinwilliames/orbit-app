import Foundation
import XCTest
@testable import Pulsar

final class PulsarSpawnTests: XCTestCase {
    private var repo: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }
    private struct Fixture {
        var home: URL
        var cli: URL { home.appendingPathComponent("bin/claude") }
        var queue: URL { home.appendingPathComponent(".claude/pulsar/session-requests") }
    }
    private func fixture(enabled: Bool = true, desktopFails: Bool = false) throws -> Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("spawn-" + UUID().uuidString).resolvingSymlinksInPath()
        let fixture = Fixture(home: home)
        for path in ["bin", ".claude/projects/project", "Library/Preferences"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let prefs: [String: Any] = ["sessionLauncher.enabled": enabled, "sessionLauncher.hourlyCap": 5]
        try PropertyListSerialization.data(fromPropertyList: prefs, format: .xml, options: 0)
            .write(to: home.appendingPathComponent("Library/Preferences/team.yourorbit.Pulsar.plist"))
        try Data("Repair routing. Verify tests. report back to the from= address on this message".utf8)
            .write(to: home.appendingPathComponent("brief.txt"))
        // A complete fake executable: no real Claude session, network or speech.
        let script = """
        #!/usr/bin/python3
        import json, sys, pathlib, datetime
        home = pathlib.Path(__file__).resolve().parent.parent
        args = sys.argv[1:]
        if args == ['auth', 'status']:
            print('{"loggedIn":true}'); sys.exit(0)
        if args == ['--version']:
            print('fixture'); sys.exit(0)
        with (home / 'argv.jsonl').open('a') as out:
            out.write(json.dumps(args) + '\\n')
        if args[0] == '--desktop' and \(desktopFails ? "True" : "False"):
            sys.exit(1)
        sid = args[args.index('--session-id') + 1]
        transcript = home / '.claude/projects/project' / (sid + '.jsonl')
        row = dict(type='assistant', timestamp=datetime.datetime.now(datetime.timezone.utc).isoformat(), message=dict(role='assistant', content=[dict(type='text', text='Checking routing.')]))
        transcript.write_text(json.dumps(row) + '\\n')
        print(sid)
        """
        try script.write(to: fixture.cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.cli.path)
        return fixture
    }
    private struct Running: @unchecked Sendable {
        var process: Process
        var stdout: Pipe
        var stderr: Pipe
        func finish() async throws -> (Int32, String, String) {
            await Task.detached {
                process.waitUntilExit()
                return (process.terminationStatus,
                        String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                        String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }.value
        }
    }
    private func spawn(_ fixture: Fixture, healthUp: Bool = false, mission: String = "ask-routing", worktree: String = "yes") throws -> Running {
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = repo.appendingPathComponent("scripts/pulsar-spawn")
        process.arguments = ["--name", "Repair routing", "--mission", mission, "--cwd", fixture.home.path,
                             "--worktree", worktree, "--brief-file", fixture.home.appendingPathComponent("brief.txt").path,
                             "--parent", "parent-session", "--model", "sonnet"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = fixture.home.path
        env["PULSAR_CLAUDE"] = fixture.cli.path
        env["PULSAR_HEALTH_URL"] = "http://127.0.0.1:1/health"
        if healthUp { env["PYTHONPATH"] = fixture.home.path }
        process.environment = env
        process.standardOutput = out; process.standardError = err
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return Running(process: process, stdout: out, stderr: err)
    }
    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
    private func response(_ running: Running) async throws -> [String: Any] {
        let (status, out, err) = try await running.finish()
        XCTAssertEqual(status, 0, err)
        XCTAssertEqual(out.split(separator: "\n").count, 1, out)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
    }
    private func calls(_ fixture: Fixture) throws -> [[String]] {
        try String(contentsOf: fixture.home.appendingPathComponent("argv.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
    private func records(_ fixture: Fixture) throws -> [LaunchedSession] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([LaunchedSession].self, from: Data(contentsOf: fixture.queue.appendingPathComponent("launches.json")))
    }
    private func requestURL(_ fixture: Fixture) throws -> URL? {
        try FileManager.default.contentsOfDirectory(at: fixture.queue, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" && $0.lastPathComponent != "launches.json" && !$0.lastPathComponent.hasSuffix(".result.json") }
    }
    private func verify(_ fixture: Fixture, reply: [String: Any], route: String) throws {
        XCTAssertEqual(reply["route"] as? String, route)
        XCTAssertEqual(reply["name"] as? String, "Repair routing")
        let sid = try XCTUnwrap(reply["session_id"] as? String)
        XCTAssertNotNil(UUID(uuidString: sid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(reply["transcript"] as? String)))
        let request = try json(XCTUnwrap(requestURL(fixture)))
        XCTAssertEqual(request["title"] as? String, "Repair routing")
        XCTAssertEqual(request["parent"] as? String, "parent-session")
        XCTAssertEqual(request["mission"] as? String, reply["mission"] as? String)
        XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(request["cwd"] as? String)).resolvingSymlinksInPath(), fixture.home.resolvingSymlinksInPath())
        XCTAssertEqual(request["requested_by"] as? String, "parent-session")
        XCTAssertEqual(request["model"] as? String, "sonnet")
        XCTAssertNotNil(request["brief"] as? String)
        XCTAssertEqual(request["id"] as? String, try XCTUnwrap(requestURL(fixture)).deletingPathExtension().lastPathComponent)
        let record = try XCTUnwrap(records(fixture).first)
        XCTAssertEqual(record.sessionId, sid)
        XCTAssertEqual(record.mission, reply["mission"] as? String)
        XCTAssertEqual(record.parent, "parent-session")
        for call in try calls(fixture) {
            XCTAssertFalse(call.contains("--bg"))
            XCTAssertTrue(call.contains("--name")); XCTAssertTrue(call.contains("acceptEdits"))
        }
        let actions = try String(contentsOf: fixture.home.appendingPathComponent(".claude/pulsar/actions.log"), encoding: .utf8)
        XCTAssertTrue(actions.contains("parent-session")); XCTAssertTrue(actions.contains("launch_intent"))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.queue.path).contains { $0.hasPrefix(".") && $0 != ".consumer.lock" })
    }
    private func waitForLive(_ live: LiveSessions, id: String, transcript: String) async throws -> LiveSessionsSnapshot {
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: transcript)[.modificationDate] as? Date)
        let deadline = modified.addingTimeInterval(2)
        repeat {
            let snapshot = await live.snapshot()
            if snapshot.live.contains(where: { $0.cliSessionId == id && $0.title == "Repair routing" }) {
                XCTAssertLessThan(Date().timeIntervalSince(modified), 2)
                return snapshot
            }
            try await SafeSleep.sleep(.milliseconds(10))
        } while Date() < deadline
        XCTFail("Named session missing within two seconds of transcript")
        return await live.snapshot()
    }
    func testAppDownDesktopAndHeadlessFallbackUseOneQueueAndLinkMissionParent() async throws {
        for fails in [false, true] {
            let fixture = try fixture(desktopFails: fails)
            let live = LiveSessions(home: fixture.home)
            await live.start()
            let running = try spawn(fixture, mission: "new", worktree: "no")
            let reply = try await response(running)
            try verify(fixture, reply: reply, route: fails ? "headless" : "desktop")
            let calls = try calls(fixture)
            XCTAssertEqual(calls.map { $0[0] }, fails ? ["--desktop", "-p"] : ["--desktop"])
            XCTAssertFalse(calls.flatMap { $0 }.contains("-w"))
            let sid = try XCTUnwrap(reply["session_id"] as? String)
            let snapshot = try await waitForLive(live, id: sid, transcript: try XCTUnwrap(reply["transcript"] as? String))
            let row = try XCTUnwrap(snapshot.live.first { $0.cliSessionId == sid })
            XCTAssertEqual(row.parentId, "parent-session")
            let source = MissionBoard(missions: [], now: Date())
            let board = MissionEngine.reconcile(source, live: snapshot, now: Date())
            XCTAssertEqual(board.missions.first?.liveSessions.map(\.id), [row.id])
            await live.stop()
        }
    }
    func testAppUpDesktopAndChildrenUseSpawningSessionInsteadOfDesktopContainer() async throws {
        let fixture = try fixture()
        // A fake HTTP transport: this sandbox forbids binding even a loopback socket.
        // The production health probe still runs, while SessionLauncher consumes the queue.
        let healthTransport = """
        import urllib.request
        class Health:
            status = 200
            def __enter__(self): return self
            def __exit__(self, *args): pass
        urllib.request.OpenerDirector.open = lambda *args, **kwargs: Health()
        """
        try healthTransport.write(to: fixture.home.appendingPathComponent("sitecustomize.py"), atomically: true, encoding: .utf8)
        let live = LiveSessions(home: fixture.home)
        await live.start()
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: fixture.home, path: fixture.cli.deletingLastPathComponent().path))
        let launcher = SessionLauncher(home: fixture.home, cli: cli)
        let running = try spawn(fixture, healthUp: true)
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: fixture.queue.path), try requestURL(fixture) != nil { break }
            try await SafeSleep.sleep(.milliseconds(10))
        }
        await launcher.processPending(enabled: true)
        let reply = try await response(running)
        try verify(fixture, reply: reply, route: "desktop")
        XCTAssertTrue(try calls(fixture).first!.contains("-w"))
        let sid = try XCTUnwrap(reply["session_id"] as? String)
        _ = try await waitForLive(live, id: sid, transcript: try XCTUnwrap(reply["transcript"] as? String))
        // Desktop metadata may carry a shell/container parent. The explicit session wins.
        let desktop = fixture.home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope/local_worker.json")
        try FileManager.default.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_worker", "cliSessionId": sid,
            "title": "Repair routing", "spawnedFrom": ["sessionId": "shell-container"], "lastActivityAt": Date().timeIntervalSince1970 * 1000])
            .write(to: desktop)
        let parent = desktop.deletingLastPathComponent().appendingPathComponent("local_parent-session.json")
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_parent-session", "cliSessionId": "parent-session", "title": "Routing owner"])
            .write(to: parent)
        let child = fixture.home.appendingPathComponent(".claude/projects/project/\(sid)/subagents/agent-read.jsonl")
        try FileManager.default.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(reply["transcript"] as? String))).write(to: child)
        await live.indexFilesChanged([desktop.path, parent.path, child.path])
        await live.refresh()
        let snapshot = await live.snapshot()
        XCTAssertEqual(snapshot.sessions.first { $0.id == "local_worker" }?.parentId, "local_parent-session")
        XCTAssertEqual(snapshot.sessions.first { $0.id == "local_worker/agent-read" }?.parentId, "local_worker")
        let asks = MissionEngine.group([MissionAsk(id: "ask-routing", title: "Routing mission", createdAt: Date(), updatedAt: Date(), status: "Active")])
        let board = MissionEngine.reconcile(MissionBoard(missions: asks), live: snapshot)
        XCTAssertEqual(board.missions.count, 1)
        XCTAssertTrue(board.missions[0].liveSessions.contains { $0.id == "local_worker" })
        await live.stop()
    }
    func testApprovalOffQueuesThenOneClickStartsOnlyApprovedRequest() async throws {
        let fixture = try fixture(enabled: false)
        let reply = try await response(spawn(fixture))
        XCTAssertEqual(reply["route"] as? String, "queued")
        XCTAssertTrue(reply["session_id"] is NSNull)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: fixture.home, path: fixture.cli.deletingLastPathComponent().path))
        let launcher = SessionLauncher(home: fixture.home, cli: cli, standingApproval: { false })
        _ = try await response(spawn(fixture))
        let requests = await launcher.queuedRequests()
        XCTAssertEqual(requests.count, 2)
        let request = try XCTUnwrap(requests.first)
        await launcher.processPending(enabled: false, approvedRequestID: request.id)
        let result = try json(fixture.queue.appendingPathComponent(request.id + ".result.json"))
        XCTAssertEqual(result["status"] as? String, "started")
        await launcher.processPending(enabled: false)
        let queued = await launcher.queuedRequests(); XCTAssertEqual(queued.count, 1)
        XCTAssertEqual(try calls(fixture).count, 1)
    }
    func testOfflineRollingHourCapAndInvalidInputNeverInvokeCLI() async throws {
        let fixture = try fixture()
        try FileManager.default.createDirectory(at: fixture.queue, withIntermediateDirectories: true)
        let records = (0..<5).map { LaunchedSession(requestId: "old-\($0)", sessionId: UUID().uuidString, title: "Earlier work", startedAt: Date()) }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(records).write(to: fixture.queue.appendingPathComponent("launches.json"))
        let reply = try await response(spawn(fixture))
        XCTAssertEqual(reply["route"] as? String, "queued")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
        let (status, _, reason) = try await spawn(fixture, mission: "../escape").finish()
        XCTAssertNotEqual(status, 0); XCTAssertTrue(reason.contains("safe identifiers"))
    }
    func testConcurrentOfflineConsumersShareRollingCapWithoutLosingHistory() async throws {
        let fixture = try fixture()
        let prefs = fixture.home.appendingPathComponent("Library/Preferences/team.yourorbit.Pulsar.plist")
        try PropertyListSerialization.data(fromPropertyList: ["sessionLauncher.enabled": true, "sessionLauncher.hourlyCap": 1], format: .xml, options: 0).write(to: prefs)
        let first = try spawn(fixture), second = try spawn(fixture)
        let replies = try await [response(first), response(second)]
        XCTAssertEqual(replies.compactMap { $0["route"] as? String }.sorted(), ["desktop", "queued"])
        XCTAssertEqual(try records(fixture).count, 1)
        XCTAssertEqual(try calls(fixture).count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.queue.path).filter { $0.hasSuffix(".result.json") }.count, 2)
    }
    func testMissingCLIReportsAppCannotLaunchAndAcknowledgesFailure() async throws {
        let fixture = try fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.cli.path)
        let (status, output, reason) = try await spawn(fixture).finish()
        XCTAssertNotEqual(status, 0); XCTAssertTrue(output.isEmpty)
        XCTAssertTrue(reason.contains("app can't launch"), reason)
        let request = try XCTUnwrap(requestURL(fixture))
        let result = try json(request.deletingPathExtension().appendingPathExtension("result.json"))
        XCTAssertEqual(result["status"] as? String, "failed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
    }
    func testTranscriptTimeoutExitsNonzeroWithReasonAndNeverLaunchesAgain() async throws {
        let fixture = try fixture()
        var script = try String(contentsOf: fixture.cli, encoding: .utf8)
        script = script.replacingOccurrences(of: "transcript.write_text(json.dumps(row) + '\\n')", with: "sys.exit(0)")
        XCTAssertTrue(script.contains("sys.exit(0)\nprint(sid)"))
        try script.write(to: fixture.cli, atomically: true, encoding: .utf8)
        let began = Date()
        let (status, output, reason) = try await spawn(fixture).finish()
        XCTAssertNotEqual(status, 0); XCTAssertTrue(output.isEmpty)
        XCTAssertTrue(reason.contains("No session transcript within 30 seconds"), reason)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(began), 29)
        XCTAssertLessThan(Date().timeIntervalSince(began), 34)
        XCTAssertEqual(try calls(fixture).count, 1)
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: fixture.home, path: fixture.cli.deletingLastPathComponent().path))
        await SessionLauncher(home: fixture.home, cli: cli).processPending(enabled: true)
        XCTAssertEqual(try calls(fixture).count, 1, "An interrupted request must never launch twice")
        XCTAssertEqual(try records(fixture).first?.confirmed, false)
    }
    func testSetupCopiesSpawnSkillScriptHookAndRulesByteForByteAndUninstallsOwnedHookOnly() throws {
        let fixture = try fixture()
        let claude = fixture.home.appendingPathComponent(".claude")
        let payload = repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration")
        let settings = claude.appendingPathComponent("settings.json")
        let foreign: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Agent", "hooks": [["type": "command", "command": "/foreign/hint.sh"]]]]]]
        try JSONSerialization.data(withJSONObject: foreign).write(to: settings)
        let installer = ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: payload)
        try installer.install(); try installer.install()
        for (source, installed) in [("scripts/pulsar-spawn", "skills/pulsar/scripts/pulsar-spawn"),
            ("scripts/spawn-routing-hint.sh", "skills/pulsar/scripts/spawn-routing-hint.sh"),
            ("pulsar-spawn/SKILL.md", "skills/pulsar-spawn/SKILL.md"), ("ORCHESTRATOR.md", "skills/pulsar/ORCHESTRATOR.md")] {
            XCTAssertEqual(try Data(contentsOf: repo.appendingPathComponent(source)), try Data(contentsOf: claude.appendingPathComponent(installed)))
        }
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: claude.appendingPathComponent("skills/pulsar/scripts/pulsar-spawn").path))
        let hooks = try XCTUnwrap(json(settings)["hooks"] as? [String: Any])
        let groups = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 2)
        try installer.uninstall()
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/pulsar-spawn").path))
        XCTAssertEqual(try json(settings)["hooks"] as? NSDictionary, foreign["hooks"] as? NSDictionary)
        let custom = claude.appendingPathComponent("skills/pulsar-spawn")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data("User-owned skill".utf8).write(to: custom.appendingPathComponent("SKILL.md"))
        try installer.install(); try installer.uninstall()
        XCTAssertEqual(try String(contentsOf: custom.appendingPathComponent("SKILL.md"), encoding: .utf8), "User-owned skill")
    }
    func testPreToolUseOnlySuggestsForLongBackgroundAgentOrTaskAndNeverDenies() throws {
        for (tool, background, length, hint) in [("Agent", true, 1501, true), ("Task", true, 1800, true),
            ("Agent", false, 1800, false), ("Bash", true, 1800, false), ("Task", true, 1500, false)] {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = repo.appendingPathComponent("scripts/spawn-routing-hint.sh")
            process.standardInput = input; process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: ["tool_name": tool,
                "tool_input": ["run_in_background": background, "prompt": String(repeating: "a", count: length)]]))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(!data.isEmpty, hint)
            if hint {
                let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let specific = try XCTUnwrap(value["hookSpecificOutput"] as? [String: Any])
                XCTAssertEqual(specific["hookEventName"] as? String, "PreToolUse")
                XCTAssertTrue((specific["additionalContext"] as? String)?.contains("pulsar-spawn") == true)
                XCTAssertNil(specific["permissionDecision"])
            }
        }
    }
}
