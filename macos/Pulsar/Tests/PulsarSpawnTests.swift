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
    private func fixture(enabled: Bool = true, resumeFails: Bool = false, account: String? = nil, limited: Bool = false, authMethod: String = "oauth", resumeLimited: Bool = false,
                         allowAcceptEdits: Bool = false) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("spawn-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let home = directory.resolvingSymlinksInPath()
        let fixture = Fixture(home: home)
        for path in ["bin", ".claude/projects/project", "Library/Preferences"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        if let account {
            let store = ClaudeAccounts(home: home)
            try store.select(store.add(account))
        }
        let prefs: [String: Any] = ["sessionLauncher.askBeforeStarting": !enabled, "sessionLauncher.hourlyCap": 5,
                                    "sessionLauncher.allowAcceptEdits": allowAcceptEdits]
        try PropertyListSerialization.data(fromPropertyList: prefs, format: .xml, options: 0)
            .write(to: home.appendingPathComponent("Library/Preferences/team.yourorbit.Pulsar.plist"))
        try Data("Repair routing. Verify tests. report back to the from= address on this message".utf8)
            .write(to: home.appendingPathComponent("brief.txt"))
        // A complete fake executable: no real Claude session, network or speech.
        let script = """
        #!/usr/bin/python3
        import json, sys, pathlib, datetime, os
        home = pathlib.Path(__file__).resolve().parent.parent
        args = sys.argv[1:]
        with (home / 'env.jsonl').open('a') as out:
            out.write(json.dumps(dict(args=args, env=dict(os.environ))) + '\\n')
        if args == ['auth', 'status']:
            print('{"loggedIn":true,"authMethod":"\(authMethod)"}'); sys.exit(0)
        if args == ['--version']:
            print('fixture'); sys.exit(0)
        with (home / 'argv.jsonl').open('a') as out:
            out.write(json.dumps(args) + '\\n')
        if '--resume' in args:
            if \(resumeLimited ? "True" : "False"):
                print('Usage limit reached', flush=True); sys.exit(1)
            sys.exit(1 if \(resumeFails ? "True" : "False") else 0)
        if \(limited ? "True" : "False") and '--session-id' in args:
            print('{"type":"result","is_error":true,"result":"Usage limit reached"}'); sys.exit(1)
        if '--session-id' not in args:
            print('{"result":"API overflow completed"}'); sys.exit(0)
        sid = args[args.index('--session-id') + 1]
        transcript = pathlib.Path(os.environ.get('CLAUDE_CONFIG_DIR', str(home / '.claude'))) / 'projects/project' / (sid + '.jsonl')
        transcript.parent.mkdir(parents=True, exist_ok=True)
        row = dict(type='assistant', timestamp=datetime.datetime.now(datetime.timezone.utc).isoformat(), message=dict(role='assistant', content=[dict(type='text', text='Checking routing.')]))
        transcript.write_text(json.dumps(row) + '\\n')
        if (home / 'desktop-owns').exists():
            record = home / 'Library/Application Support/Claude/claude-code-sessions/account/scope' / ('local_' + sid + '.json')
            record.parent.mkdir(parents=True, exist_ok=True)
            record.write_text(json.dumps(dict(sessionId='local_' + sid, cliSessionId=sid)))
        print(json.dumps(dict(session_id=sid, result="READY")))
        """
        if resumeFails {
            // Fail after the former 100 ms launch grace to cover delayed startup failures.
            // Capture the real argv with shell builtins before that delayed exit.
            try script.write(to: fixture.cli.appendingPathExtension("py"), atomically: true, encoding: .utf8)
            let wrapper = #"""
            #!/bin/bash
            if [[ "${2:-}" == "--resume" ]]; then
                exec 3>>"$HOME/argv.jsonl"
                printf '[' >&3
                separator=''
                for argument in "$@"; do
                    argument=${argument//\\/\\\\}
                    argument=${argument//\"/\\\"}
                    argument=${argument//$'\n'/\\n}
                    argument=${argument//$'\r'/\\r}
                    argument=${argument//$'\t'/\\t}
                    printf '%s"%s"' "$separator" "$argument" >&3
                    separator=','
                done
                printf ']\n' >&3
                sleep 0.2
                exit 1
            fi
            exec /usr/bin/python3 "$0.py" "$@"
            """#
            try wrapper.write(to: fixture.cli, atomically: true, encoding: .utf8)
        } else {
            try script.write(to: fixture.cli, atomically: true, encoding: .utf8)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.cli.path)
        let open = home.appendingPathComponent("bin/open")
        try "#!/bin/sh\necho unexpected-open >> \"\(home.path)/open-calls\"\nexit 1\n".write(to: open, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
        let scripts = home.appendingPathComponent(".claude/skills/pulsar/scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        for name in ["pulsar-worker.py", "pulsar-routing.py"] {
            try FileManager.default.copyItem(at: repo.appendingPathComponent("scripts/" + name), to: scripts.appendingPathComponent(name))
        }
        let policy = home.appendingPathComponent(".claude/skills/orbit-delegation")
        try FileManager.default.createDirectory(at: policy, withIntermediateDirectories: true)
        for name in ["policy.json", "SKILL.md"] {
            try FileManager.default.copyItem(at: repo.appendingPathComponent("skills/orbit-delegation/" + name), to: policy.appendingPathComponent(name))
        }
        return fixture
    }
    private struct Running: @unchecked Sendable {
        var process: Process
        var stdout: Pipe
        var stderr: Pipe
        var trace: URL
        private static func read(_ pipe: Pipe) async -> Data {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: pipe.fileHandleForReading.readDataToEndOfFile())
                }
            }
        }
        func finish() async throws -> (Int32, String, String) {
            // Drain both streams while the process runs; failures must not block on a full pipe.
            async let output = Self.read(stdout)
            async let error = Self.read(stderr)
            let deadline = Date().addingTimeInterval(90)
            while process.isRunning {
                guard Date() < deadline else {
                    process.terminate()
                    throw NSError(domain: "PulsarSpawnFixtureTimeout", code: 1)
                }
                try await SafeSleep.sleep(.milliseconds(10))
            }
            return await (process.terminationStatus, String(decoding: output, as: UTF8.self), String(decoding: error, as: UTF8.self))
        }
    }
    private func spawn(_ fixture: Fixture, healthUp: Bool = false, mission: String = "ask-routing", worktree: String = "yes", cwd: URL? = nil, extraArguments: [String] = []) throws -> Running {
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = repo.appendingPathComponent("scripts/pulsar-spawn")
        process.arguments = ["--name", "Repair routing", "--mission", mission, "--cwd", (cwd ?? fixture.home).path,
                             "--worktree", worktree, "--brief-file", fixture.home.appendingPathComponent("brief.txt").path,
                             "--parent", "parent-session", "--model", "sonnet"] + extraArguments
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = fixture.home.path
        env["CLAUDECODE"] = "1"
        env["CLAUDE_CODE_CHILD_SESSION"] = "fixture"
        env["CLAUDE_CONFIG_DIR"] = "/fixture/incorrect"
        env["CLAUDE_FUTURE_MARKER"] = "fixture"
        env["ANTHROPIC_API_KEY"] = "fixture"
        env["UNRELATED_SECRET"] = "fixture"
        env["PULSAR_CLAUDE"] = fixture.cli.path
        env["PATH"] = fixture.home.appendingPathComponent("bin").path + ":" + (env["PATH"] ?? "")
        env["PULSAR_HEALTH_URL"] = "http://127.0.0.1:1/health"
        if healthUp { env["PYTHONPATH"] = fixture.home.path }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out; process.standardError = err
        try process.run()
        try out.fileHandleForWriting.close()
        try err.fileHandleForWriting.close()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return Running(process: process, stdout: out, stderr: err, trace: fixture.home.appendingPathComponent("argv.jsonl"))
    }
    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
    private func response(_ running: Running) async throws -> [String: Any] {
        let (status, out, err) = try await running.finish()
        XCTAssertEqual(status, 0, err)
        XCTAssertEqual(out.split(separator: "\n").count, 1, out)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        if reply["route"] as? String == "headless" {
            // Launch acknowledgement can precede the detached fake CLI's startup.
            // Wait for its trace before assertions inspect both argv vectors.
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let lines = (try? String(contentsOf: running.trace, encoding: .utf8))?.split(separator: "\n") ?? []
                if lines.count >= 2 { break }
                try await SafeSleep.sleep(.milliseconds(10))
            }
        }
        return reply
    }
    private func calls(_ fixture: Fixture) throws -> [[String]] {
        try String(contentsOf: fixture.home.appendingPathComponent("argv.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
    private func waitForCalls(_ fixture: Fixture, count: Int) async throws -> [[String]] {
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let recorded = try? calls(fixture), recorded.count >= count { return recorded }
            try await SafeSleep.sleep(.milliseconds(20))
        } while Date() < deadline
        throw NSError(domain: "PulsarSpawnTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Fake CLI did not record \(count) calls before the deadline"])
    }
    private func records(_ fixture: Fixture) throws -> [LaunchedSession] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([LaunchedSession].self, from: Data(contentsOf: fixture.queue.appendingPathComponent("launches.json")))
    }
    private func requestURL(_ fixture: Fixture) throws -> URL? {
        try FileManager.default.contentsOfDirectory(at: fixture.queue, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.range(of: #"^[A-Za-z0-9_-]+\.json$"#, options: .regularExpression) != nil && $0.lastPathComponent != "launches.json" }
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
            let mode = try XCTUnwrap(call.firstIndex(of: "--permission-mode"))
            XCTAssertEqual(call[mode + 1], "default")
            XCTAssertFalse(call.contains("bypassPermissions"))
            XCTAssertFalse(call.contains("--dangerously-skip-permissions"))
            XCTAssertFalse(call.contains("--desktop"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("open-calls").path))
        XCTAssertTrue((reply["reason"] as? String)?.contains("preserve focus") == true)
        let actions = try String(contentsOf: fixture.home.appendingPathComponent(".claude/pulsar/actions.log"), encoding: .utf8)
        XCTAssertTrue(actions.contains("parent-session")); XCTAssertTrue(actions.contains("launch_intent"))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.queue.path).contains { $0.hasPrefix(".") && $0 != ".consumer.lock" })
    }
    private func waitForLive(_ live: LiveSessions, id: String, transcript: String) async throws -> LiveSessionsSnapshot {
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: transcript)[.modificationDate] as? Date)
        let deadline = modified.addingTimeInterval(2)
        repeat {
            let snapshot = await live.snapshot()
            if snapshot.live.contains(where: { $0.cliSessionId == id && $0.title == "Repair routing" && $0.parentId == "parent-session" && $0.mission != nil }) {
                XCTAssertLessThan(Date().timeIntervalSince(modified), 2)
                return snapshot
            }
            try await SafeSleep.sleep(.milliseconds(10))
        } while Date() < deadline
        XCTFail("Named session missing within two seconds of transcript")
        return await live.snapshot()
    }
    func testPermissionModeAndProjectAllowlistReachBothConsumersAndBothCLIInvocations() async throws {
        for appUp in [false, true] {
            // acceptEdits applies only with the Settings opt-in; without it the session starts in default mode.
            for (mode, optIn) in [("default", false), ("acceptEdits", false), ("acceptEdits", true), ("plan", false)] {
                let expected = mode == "acceptEdits" && !optIn ? "default" : mode
                let fixture = try fixture(allowAcceptEdits: optIn)
                let allow = fixture.home.appendingPathComponent(".claude/pulsar-allow.json")
                // Permission flags are added only when a helper exists (no helper, no flags).
                let helper = fixture.home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions")
                try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!/bin/sh\n".utf8).write(to: helper)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
                let rules = ["Bash(scripts/*)", "Read(Sources/*)"]
                try JSONSerialization.data(withJSONObject: ["allowedTools": rules]).write(to: allow)
                if appUp {
                    try """
                    import urllib.request
                    class Health:
                        status = 200
                        def __enter__(self): return self
                        def __exit__(self, *args): pass
                    urllib.request.OpenerDirector.open = lambda *args, **kwargs: Health()
                    """.write(to: fixture.home.appendingPathComponent("sitecustomize.py"), atomically: true, encoding: .utf8)
                }
                let running = try spawn(fixture, healthUp: appUp, extraArguments: ["--permission-mode", mode])
                if appUp {
                    for _ in 0..<200 {
                        if FileManager.default.fileExists(atPath: fixture.queue.path), try requestURL(fixture) != nil { break }
                        try await SafeSleep.sleep(.milliseconds(10))
                    }
                    let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: fixture.home, path: fixture.cli.deletingLastPathComponent().path))
                    await SessionLauncher(home: fixture.home, cli: cli).processPending(enabled: true, allowAcceptEdits: optIn)
                }
                _ = try await response(running)
                let calls = try calls(fixture)
                XCTAssertEqual(calls.count, 2)
                for call in calls {
                    let handler = try XCTUnwrap(call.firstIndex(of: "--permission-prompt-tool"))
                    XCTAssertEqual(call[handler + 1], "mcp__pulsar_permissions__approve")
                    let configIndex = try XCTUnwrap(call.firstIndex(of: "--mcp-config"))
                    let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(call[configIndex + 1].utf8)) as? [String: Any])
                    let servers = try XCTUnwrap(config["mcpServers"] as? [String: [String: Any]])
                    XCTAssertEqual(Set(servers.keys), ["pulsar_permissions"])
                    let server = try XCTUnwrap(servers["pulsar_permissions"])
                    XCTAssertTrue((server["command"] as? String)?.hasSuffix("/scripts/pulsar-permissions") == true)
                    let context = try XCTUnwrap(server["args"] as? [String])
                    XCTAssertEqual(context.first, "--session")
                    XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(context.last)).resolvingSymlinksInPath(), fixture.home.resolvingSymlinksInPath())
                    let index = try XCTUnwrap(call.firstIndex(of: "--permission-mode"))
                    XCTAssertEqual(call[index + 1], expected)
                    let toolsIndex = try XCTUnwrap(call.firstIndex(of: "--allowedTools"))
                    XCTAssertEqual(Array(call[(toolsIndex + 1)...].prefix(rules.count)), rules)
                    XCTAssertFalse(call.contains("bypassPermissions"))
                    XCTAssertFalse(call.contains("--dangerously-skip-permissions"))
                }
                let savedRequest = try XCTUnwrap(requestURL(fixture))
                let request = try json(savedRequest)
                XCTAssertEqual(request["permissionMode"] as? String, expected,
                    "appUp=\(appUp), request=\(savedRequest.lastPathComponent), contents=\(request)")
            }
        }
    }
    func testBypassAndMalformedAllowlistAreRejectedWithoutAnyCLITurn() async throws {
        for arguments in [["--permission-mode", "bypassPermissions"], ["--dangerously-skip-permissions"]] {
            let fixture = try fixture()
            let (status, _, error) = try await spawn(fixture, extraArguments: arguments).finish()
            XCTAssertNotEqual(status, 0)
            XCTAssertFalse(error.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
        }
        for content in ["{}", "{\"allowedTools\":[1]}", "{\"allowedTools\":[\"--dangerously-skip-permissions\"]}"] {
            let fixture = try fixture()
            try Data(content.utf8).write(to: fixture.home.appendingPathComponent(".claude/pulsar-allow.json"))
            let (status, _, _) = try await spawn(fixture).finish()
            XCTAssertNotEqual(status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
        }
    }
    func testAppDownSeedsThenResumesWithoutOpenAndLinksMissionParent() async throws {
        let fixture = try fixture()
        let live = LiveSessions(home: fixture.home)
        await live.start()
        let running = try spawn(fixture, mission: "new", worktree: "no")
        let reply = try await response(running)
        try verify(fixture, reply: reply, route: "headless")
        let calls = try await waitForCalls(fixture, count: 2)
        XCTAssertEqual(calls.map { $0[0] }, ["-p", "-p"])
        XCTAssertEqual(Array(calls[0].prefix(4)), ["-p", "Reply with exactly: READY", "--output-format", "json"])
        let resume = try XCTUnwrap(calls.first { $0.contains("--resume") })
        XCTAssertEqual(resume[1], "--resume")
        XCTAssertEqual(resume[2], reply["session_id"] as? String)
        XCTAssertFalse(calls[0].contains { $0.contains("Repair routing.") })
        XCTAssertTrue(resume.last?.contains("Repair routing.") == true)
        XCTAssertFalse(calls.flatMap { $0 }.contains("-w"))
        XCTAssertFalse(calls.flatMap { $0 }.contains("--allowedTools"), "No project file means no extra allow rules")
        let sid = try XCTUnwrap(reply["session_id"] as? String)
        let snapshot = try await waitForLive(live, id: sid, transcript: try XCTUnwrap(reply["transcript"] as? String))
        let row = try XCTUnwrap(snapshot.live.first { $0.cliSessionId == sid })
        XCTAssertEqual(row.parentId, "parent-session")
        let source = MissionBoard(missions: [], now: Date())
        let board = MissionEngine.reconcile(source, live: snapshot, now: Date())
        XCTAssertEqual(board.missions.first?.liveSessions.map(\.id), [row.id])
        await live.stop()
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
        // Keep consuming the queue until the spawn script has its answer: a single early pass
        // races the script under load (the request may land after it) and hangs the script.
        let pump = Task {
            let deadline = Date().addingTimeInterval(60)
            while !Task.isCancelled, Date() < deadline {
                if FileManager.default.fileExists(atPath: fixture.queue.path), (try? requestURL(fixture)) != nil {
                    await launcher.processPending(enabled: true)
                }
                try? await SafeSleep.sleep(.milliseconds(100))
            }
        }
        defer { pump.cancel() }
        let reply = try await response(running)
        try verify(fixture, reply: reply, route: "headless")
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
        _ = try await waitForCalls(fixture, count: 2)
        let queued = await launcher.queuedRequests(); XCTAssertEqual(queued.count, 1)
        let recorded = try await waitForCalls(fixture, count: 2)
        XCTAssertEqual(recorded.count, 2)
        let outcomePath = fixture.home.appendingPathComponent(".claude/pulsar/routing-outcomes.jsonl")
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: outcomePath.path), Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
        XCTAssertEqual(RoutingLearning.read(home: fixture.home).first?.model, "claude-sonnet-5-5")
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
        try PropertyListSerialization.data(fromPropertyList: ["sessionLauncher.askBeforeStarting": false, "sessionLauncher.hourlyCap": 1], format: .xml, options: 0).write(to: prefs)
        let first = try spawn(fixture), second = try spawn(fixture)
        let replies = try await [response(first), response(second)]
        XCTAssertEqual(replies.compactMap { $0["route"] as? String }.sorted(), ["headless", "queued"])
        XCTAssertEqual(try records(fixture).count, 1)
        let recorded = try await waitForCalls(fixture, count: 2)
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.queue.path).filter { $0.hasSuffix(".result.json") }.count, 2)
    }
    func testMissingCLIQueuesWithVisibleReasonWithoutApproval() async throws {
        let fixture = try fixture()
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.cli.path)
        let (status, output, reason) = try await spawn(fixture).finish()
        XCTAssertEqual(status, 0, reason)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(response["route"] as? String, "queued")
        XCTAssertTrue((response["reason"] as? String ?? "").contains("app can't launch"))
        let request = try XCTUnwrap(requestURL(fixture))
        let result = try json(request.deletingPathExtension().appendingPathExtension("result.json"))
        XCTAssertEqual(result["status"] as? String, "queued_guard")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("argv.jsonl").path))
    }
    func testTranscriptTimeoutExitsNonzeroWithReasonAndNeverLaunchesAgain() async throws {
        let fixture = try fixture()
        var script = try String(contentsOf: fixture.cli, encoding: .utf8)
        script = script.replacingOccurrences(of: "transcript.write_text(json.dumps(row) + '\\n')", with: "pass")
        XCTAssertTrue(script.contains("sys.exit(0)"))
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
    func testSetupCopiesSpawnAndRulesAndPreservesForeignHooks() throws {
        let fixture = try fixture()
        let claude = fixture.home.appendingPathComponent(".claude")
        let payload = repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration")
        let settings = claude.appendingPathComponent("settings.json")
        let foreign: [String: Any] = ["hooks": [
            "PreToolUse": [["matcher": "Agent", "hooks": [["type": "command", "command": "/foreign/hint.sh"]]],
                ["matcher": "Bash", "hooks": [["type": "command", "command": "/foreign/second.sh"]]]],
            "Notification": [["matcher": "permission_prompt", "hooks": [["type": "command", "command": "/foreign/live-hook.sh"]]]],
            "PermissionRequest": [["matcher": "Bash", "hooks": [["type": "command", "command": "/foreign/live-hook.sh"]]]],
            "PostToolUse": [["matcher": "Bash", "hooks": [["type": "command", "command": "/foreign/live-hook.sh"]]]]] ]
        var prior = foreign
        var priorHooks = try XCTUnwrap(foreign["hooks"] as? [String: Any])
        priorHooks["PreToolUse"] = [["matcher": "Agent", "hooks": [
            ["type": "command", "command": "/foreign/hint.sh"],
            ["type": "command", "command": claude.appendingPathComponent("skills/pulsar/scripts/spawn-routing-hint.sh").path]]],
            ["matcher": "Bash", "hooks": [["type": "command", "command": "/foreign/second.sh"]]]]
        prior["hooks"] = priorHooks
        try JSONSerialization.data(withJSONObject: prior).write(to: settings)
        let retired = claude.appendingPathComponent("skills/pulsar/scripts/spawn-routing-hint.sh")
        try FileManager.default.createDirectory(at: retired.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("retired hint".utf8).write(to: retired)
        let installer = ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: payload)
        try installer.install(); try installer.install()
        XCTAssertFalse(FileManager.default.fileExists(atPath: retired.path))
        for (source, installed) in [("scripts/pulsar-needs", "skills/pulsar/scripts/pulsar-needs"), ("scripts/pulsar-spawn", "skills/pulsar/scripts/pulsar-spawn"),
            ("orbit-spawn/SKILL.md", "skills/orbit-spawn/SKILL.md"),
            ("skills/orbit-delegation/SKILL.md", "skills/orbit-delegation/SKILL.md"),
            ("skills/orbit-delegation/policy.json", "skills/orbit-delegation/policy.json"), ("ORCHESTRATOR.md", "skills/pulsar/ORCHESTRATOR.md")] {
            XCTAssertEqual(try Data(contentsOf: repo.appendingPathComponent(source)), try Data(contentsOf: claude.appendingPathComponent(installed)))
        }
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: claude.appendingPathComponent("skills/pulsar/scripts/pulsar-spawn").path))
        let hooks = try XCTUnwrap(json(settings)["hooks"] as? [String: Any])
        let groups = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(groups.count, 4, "Keep the foreign Agent hook, managed Bash guard and live activity hook")
        let commands = groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
        XCTAssertEqual(Set(commands), ["/foreign/hint.sh", "/foreign/second.sh", claude.appendingPathComponent("skills/pulsar/scripts/live-hook.sh").path, claude.appendingPathComponent("skills/pulsar/scripts/spawn-guard.sh").path])
        XCTAssertEqual(groups.first?["matcher"] as? String, "Agent")
        XCTAssertEqual((groups[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String, "/foreign/second.sh")
        XCTAssertEqual(groups[2]["matcher"] as? String, "Bash")
        XCTAssertTrue(installer.spawnInstallationReady())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: installer.needsLink.path), installer.needsExecutable.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.home.appendingPathComponent(".local/bin/pulsar-spawn").path), installer.spawnExecutable.path)
        for event in ["Notification", "PermissionRequest", "PostToolUse"] {
            let groups = try XCTUnwrap(hooks[event] as? [[String: Any]])
            let commands = groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
            XCTAssertEqual(commands, ["/foreign/live-hook.sh", claude.appendingPathComponent("skills/pulsar/scripts/live-hook.sh").path])
        }
        try installer.uninstall()
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/orbit-spawn").path))
        XCTAssertEqual(try json(settings)["hooks"] as? NSDictionary, foreign["hooks"] as? NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/orbit-delegation").path))
        let custom = claude.appendingPathComponent("skills/orbit-spawn")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try Data("User-owned skill".utf8).write(to: custom.appendingPathComponent("SKILL.md"))
        try installer.install(); try installer.uninstall()
        XCTAssertEqual(try String(contentsOf: custom.appendingPathComponent("SKILL.md"), encoding: .utf8), "User-owned skill")
    }
    func testSetupRepairsMissingSpawnAndNeverOverwritesForeignBin() throws {
        let fixture = try fixture()
        let claude = fixture.home.appendingPathComponent(".claude")
        let installer = ClaudeIntegrationInstaller(claudeDir: claude,
            payloadDir: repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration"))
        try installer.install()
        try FileManager.default.removeItem(at: installer.spawnExecutable)
        XCTAssertFalse(installer.spawnInstallationReady())
        try installer.install()
        XCTAssertTrue(installer.spawnInstallationReady())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: installer.needsLink.path), installer.needsExecutable.path)
        try FileManager.default.removeItem(at: installer.spawnLink)
        try Data("another tool".utf8).write(to: installer.spawnLink)
        XCTAssertThrowsError(try installer.install())
        XCTAssertEqual(try String(contentsOf: installer.spawnLink), "another tool")
    }

    func testCoreLauncherInstallsWithOptionalGroupsOffAndLeavesStatusLineUntouched() throws {
        let fixture = try fixture()
        let claude = fixture.home.appendingPathComponent(".claude")
        let settings = claude.appendingPathComponent("settings.json")
        let foreign: [String: Any] = ["type": "command", "command": "/generic/status", "padding": 7]
        try JSONSerialization.data(withJSONObject: ["statusLine": foreign]).write(to: settings)
        let installer = ClaudeIntegrationInstaller(claudeDir: claude,
            payloadDir: repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration"))
        _ = try installer.apply(options: SetupOptions(groups: [], statusLine: .skip), dryRun: false)
        XCTAssertTrue(installer.spawnInstallationReady())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: installer.needsLink.path), installer.needsExecutable.path)
        _ = try installer.apply(options: SetupOptions(groups: [], statusLine: .chain), dryRun: false)
        // Chaining wraps the user's status line with the usage recorder; the original is kept whole beside it.
        let wrapped = try XCTUnwrap(json(settings)["statusLine"] as? [String: Any])
        XCTAssertTrue((wrapped["command"] as? String)?.hasSuffix("/skills/pulsar/scripts/statusline-usage.sh") == true)
        XCTAssertEqual(wrapped["padding"] as? Int, 7)
        let kept = claude.appendingPathComponent("skills/pulsar/scripts/statusline-usage.orig.json")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: kept)) as? NSDictionary, foreign as NSDictionary)
    }

    func testBashSpawnGuardDeniesRawLaunchesAndAllowsManagedAndReadOnly() throws {
        func guarded(_ command: String, managed: Bool = false) throws -> String {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = repo.appendingPathComponent("scripts/spawn-guard.sh")
            var env = ProcessInfo.processInfo.environment
            env["PULSAR_SPAWN_INTERNAL"] = managed ? "1" : ""
            process.environment = env
            process.standardInput = input; process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: ["tool_input": ["command": command]]))
            try input.fileHandleForWriting.close()
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return result
        }
        for command in ["claude -p task --name worker", "/opt/bin/claude --name=worker --print task",
                        "claude --bg", "claude -p --resume session -- task", "claude --resume=session",
                        "env FOO=bar claude -p task --name worker", "bash -c 'claude --bg'",
                        "echo ready; claude --resume session", "timeout 30 claude --bg",
                        "env -u CLAUDECODE claude -p task --name worker", "caffeinate -i claude --bg",
                        "nice -n 5 claude --resume session", "bash -lc 'claude --bg'"] {
            let result = try guarded(command)
            XCTAssertTrue(result.contains("deny"), command)
            XCTAssertTrue(result.contains("~/.claude/skills/pulsar/scripts/pulsar-spawn"))
            XCTAssertEqual(try guarded(command, managed: true), "")
        }
        for command in ["claude --version", "claude doctor", "claude auth status", "claude --help",
                        "claude mcp list", "claude plugin list", "env -u CLAUDECODE claude auth status", "timeout 10 claude --version", "echo 'claude -p task --name worker'",
                        "~/.claude/skills/pulsar/scripts/pulsar-spawn --name worker"] {
            XCTAssertEqual(try guarded(command), "", command)
        }
    }

    func testBriefOutsideSessionCwdIsEmbeddedInFirstWorkPrompt() async throws {
        let fixture = try fixture()
        let cwd = fixture.home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let brief = "Implement a generic fixture.\nVerify this exact inline content."
        try brief.write(to: fixture.home.appendingPathComponent("brief.txt"), atomically: true, encoding: .utf8)
        _ = try await response(spawn(fixture, cwd: cwd))
        let argv = try calls(fixture)
        let resume = try XCTUnwrap(argv.first { $0.contains("--resume") })
        XCTAssertEqual(resume.last, brief)
        XCTAssertFalse(resume.contains(fixture.home.appendingPathComponent("brief.txt").path))
        let environments = try String(contentsOf: fixture.home.appendingPathComponent("env.jsonl")).split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertTrue(environments.allSatisfy { ($0["env"] as? [String: String])?["PULSAR_SPAWN_INTERNAL"] == "1" })
    }

    func testDesktopOwnershipSkipsHeadlessDelivery() async throws {
        let fixture = try fixture()
        try Data().write(to: fixture.home.appendingPathComponent("desktop-owns"))
        let (status, _, reason) = try await spawn(fixture).finish()
        XCTAssertNotEqual(status, 0)
        XCTAssertTrue(reason.contains("Desktop already owns"), reason)
        XCTAssertEqual(try calls(fixture).count, 1, "The real brief must never reach a Desktop-owned transcript")
        XCTAssertEqual(try records(fixture).first?.confirmed, false)
    }
    func testResumeFailureRetainsIntentAndNeverSeedsTwice() async throws {
        let fixture = try fixture(resumeFails: true)
        let (status, _, reason) = try await spawn(fixture).finish()
        XCTAssertNotEqual(status, 0)
        XCTAssertTrue(reason.contains("Headless resume failed"), reason)
        let cli = ClaudeCLI(resolver: ClaudeCLIResolver(home: fixture.home, path: fixture.cli.deletingLastPathComponent().path))
        await SessionLauncher(home: fixture.home, cli: cli).processPending(enabled: true)
        let recorded = try await waitForCalls(fixture, count: 2)
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(try records(fixture).first?.confirmed, false)
    }
    func testWorkspaceAccountAndDefaultSpawnUseCleanEnvironment() async throws {
        for name in [nil, "work"] as [String?] {
            let fixture = try fixture(account: name)
            let result = try await spawn(fixture).finish()
            XCTAssertEqual(result.0, 0, result.2)
            _ = try await waitForCalls(fixture, count: 2)
            let bytes = try String(contentsOf: fixture.home.appendingPathComponent("env.jsonl"), encoding: .utf8)
            let calls = try bytes.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
            XCTAssertEqual(calls.count, 3) // auth status, READY, brief
            for call in calls {
                let env = try XCTUnwrap(call["env"] as? [String: String])
                let claude = env.filter { $0.key.hasPrefix("CLAUDE") }
                let expected = try name.map { ["CLAUDE_CONFIG_DIR": try ChatWorkspace.realPath(ClaudeAccount($0)!.configDirectory(home: fixture.home)!)] } ?? [:]
                XCTAssertEqual(claude, expected)
                XCTAssertNil(env["ANTHROPIC_API_KEY"]); XCTAssertNil(env["UNRELATED_SECRET"])
                XCTAssertEqual(env["PULSAR_PARENT_SESSION_ID"], "parent-session")
            }
            let output = try JSONSerialization.jsonObject(with: Data(result.1.utf8)) as! [String: Any]
            XCTAssertEqual(output["account"] as? String, name ?? "default")
        }
    }

    func testUsageLimitReportsAccountAndDoesNotRotate() async throws {
        let fixture = try fixture(account: "work", limited: true)
        let store = ClaudeAccounts(home: fixture.home)
        _ = try store.add("other")
        let result = try await spawn(fixture).finish()
        XCTAssertNotEqual(result.0, 0)
        XCTAssertTrue(result.2.contains("account work. Waiting for reset"), result.2)
        XCTAssertEqual(try store.selected().name, "work")
        let calls = try String(contentsOf: fixture.home.appendingPathComponent("env.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(calls.count, 2)
        for call in calls {
            XCTAssertEqual((call["env"] as? [String: String])?["CLAUDE_CONFIG_DIR"], try ChatWorkspace.realPath(ClaudeAccount("work")!.configDirectory(home: fixture.home)!))
        }
    }

    func testOfflineLongestFolderRuleOverridesOrchestratorAndDefault() async throws {
        let fixture = try fixture(account: "Personal"), store = ClaudeAccounts(home: fixture.home)
        let work = try store.add("Work")
        try store.pinOrchestrator(ClaudeAccount("Personal")!)
        try store.map("~/code", to: ClaudeAccount("Personal")!)
        try store.map("~/code/client-project", to: work)
        let folder = fixture.home.appendingPathComponent("code/client-project/src")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let reply = try await response(spawn(fixture, cwd: folder))
        XCTAssertEqual(reply["account"] as? String, "Work")
        let environments = try String(contentsOf: fixture.home.appendingPathComponent("env.jsonl"), encoding: .utf8)
            .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        for call in environments {
            let env = try XCTUnwrap(call["env"] as? [String: String])
            XCTAssertEqual(env["CLAUDE_CONFIG_DIR"], try ChatWorkspace.realPath(work.configDirectory(home: fixture.home)!))
        }
        XCTAssertEqual(try store.orchestrator().name, "Personal")
    }
    func testOfflineCLIAPIOverflowUsesConfiguredOrderAndKeepsAccount() async throws {
        for resumeLimited in [false, true] {
            let fixture = try fixture(account: "Work", limited: !resumeLimited, authMethod: "api_key", resumeLimited: resumeLimited)
            let store = ClaudeAccounts(home: fixture.home)
            _ = try store.add("Personal")
            try store.configureOverflow([.codex, .cliAPI, .local], action: .useOverflow)
            let reply = try await response(spawn(fixture))
            XCTAssertEqual(reply["route"] as? String, "cliAPI")
            XCTAssertEqual(reply["account"] as? String, "Work")
            XCTAssertEqual(reply["completion"] as? String, "API overflow completed")
            XCTAssertEqual(try calls(fixture).count, resumeLimited ? 3 : 2)
            XCTAssertEqual(try store.selected().name, "Work")
        }
    }
    func testOfflineEmptyOverflowWaitsForResetWithoutTryingOtherAccount() async throws {
        let fixture = try fixture(account: "Work", limited: true)
        let store = ClaudeAccounts(home: fixture.home)
        _ = try store.add("Personal")
        try store.configureOverflow([], action: .useOverflow)
        let (status, _, error) = try await spawn(fixture).finish()
        XCTAssertEqual(status, 1); XCTAssertTrue(error.contains("Waiting for reset"))
        XCTAssertEqual(try calls(fixture).count, 1)
        XCTAssertEqual(try store.selected().name, "Work")
    }

}
