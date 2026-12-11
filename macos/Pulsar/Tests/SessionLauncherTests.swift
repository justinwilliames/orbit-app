import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

private actor FakeClaudeRunner: ClaudeCLIRunning {
    struct Call: Sendable { var path: URL; var arguments: [String]; var cwd: URL?; var environment: [String: String] }
    var calls: [Call] = []
    var loggedIn = true
    var launchStatus: Int32 = 0
    var printedID: String?
    private var pauseNext = false
    private var paused: CheckedContinuation<Void, Never>?
    func pauseNextLaunch() { pauseNext = true }
    func isPaused() -> Bool { paused != nil }
    func resumeLaunch() { pauseNext = false; paused?.resume(); paused = nil }
    func configure(loggedIn: Bool = true, launchStatus: Int32 = 0, printedID: String? = nil) {
        self.loggedIn = loggedIn; self.launchStatus = launchStatus; self.printedID = printedID
    }
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
        calls.append(Call(path: executable, arguments: arguments, cwd: cwd, environment: environment))
        if arguments == ["auth", "status"] {
            return ClaudeCLIOutput(status: 0, output: "{\"loggedIn\":\(loggedIn),\"authMethod\":\"oauth\",\"subscription\":\"Max\"}")
        }
        if arguments == ["--version"] { return ClaudeCLIOutput(status: 0, output: "2.1.0 (Claude Code)") }
        if arguments.first == "stop" { return ClaudeCLIOutput(status: 0, output: "Stopped") }
        if pauseNext {
            pauseNext = false
            await withCheckedContinuation { paused = $0 }
        }
        let index = arguments.firstIndex(of: "--session-id")!
        let sid = printedID ?? arguments[index + 1]
        let transcript = cwd!.appendingPathComponent(".claude/projects/fixture/" + sid + ".jsonl")
        try? FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("{}\n".utf8).write(to: transcript)
        return ClaudeCLIOutput(status: launchStatus, output: "{\"session_id\":\"\(sid)\",\"result\":\"READY\"}", pid: 123)
    }
    func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
        calls.append(Call(path: executable, arguments: arguments, cwd: cwd, environment: environment))
        return ClaudeCLIOutput(status: launchStatus, output: "", pid: 124)
    }
    func launches() -> [Call] { calls.filter { $0.arguments.contains("--session-id") } }
}

final class SessionLauncherTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.resolvingSymlinksInPath()
    }
    private func executable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Deliberately not a working CLI. Every execution goes to the injected fake.
        try Data().write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    private func client(_ home: URL, runner: FakeClaudeRunner) throws -> ClaudeCLI {
        try executable(home.appendingPathComponent("bin/claude"))
        return ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: home.appendingPathComponent("bin").path), runner: runner)
    }
    private func request(_ home: URL, id: String = "request-one", title: String = "🛠 Repair launcher", brief: String = "Repair the launcher and verify the result.", cwd: String? = nil,
                         worktree: Bool = true, model: String? = "sonnet", briefPath: String? = nil) throws -> URL {
        let directory = home.appendingPathComponent(".claude/pulsar/session-requests")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(id + ".json")
        let value = SessionLaunchRequest(id: id, title: title, brief: briefPath == nil ? brief : nil, briefPath: briefPath,
            cwd: cwd ?? home.path, worktree: worktree, model: model, requested_by: "Orchestrator")
        try JSONEncoder().encode(value).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        return url
    }
    private func result(_ home: URL, id: String = "request-one") throws -> SessionLaunchResult {
        try JSONDecoder().decode(SessionLaunchResult.self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/" + id + ".result.json")))
    }

    func testRecoveryExitReceiptIsNotConsumedAsLaunchRequest() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home)
        let directory = home.appendingPathComponent(".claude/pulsar/session-requests")
        let receipt = directory.appendingPathComponent("request-one.cli.log.exit.json")
        let data = Data("{\"status\":0,\"at\":\"2026-12-01T10:00:00Z\"}".utf8)
        try data.write(to: receipt)
        let launcher = SessionLauncher(home: home, cli: cli)
        await launcher.processPending(enabled: false)
        XCTAssertEqual(try result(home).status, .queued)
        XCTAssertEqual(try Data(contentsOf: receipt), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("request-one.cli.log.exit.result.json").path))
        let queued = await launcher.queuedRequests()
        XCTAssertEqual(queued.map(\.id), ["request-one"])
    }

    func testBypassModeAndMalformedProjectAllowlistRejectBeforeLaunching() async throws {
        for mode in ["bypassPermissions", "--dangerously-skip-permissions"] {
            let home = try home(), fake = FakeClaudeRunner()
            let cli = try client(home, runner: fake)
            let file = try request(home)
            var value = try JSONDecoder().decode(SessionLaunchRequest.self, from: Data(contentsOf: file))
            value.permissionMode = mode
            try JSONEncoder().encode(value).write(to: file)
            await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
            XCTAssertEqual(try result(home).status, .queued_guard)
            let calls = await fake.launches()
            XCTAssertTrue(calls.isEmpty)
        }
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home)
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude/pulsar-allow.json"))
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .queued_guard)
        let calls = await fake.launches()
        XCTAssertTrue(calls.isEmpty)
    }

    func testRequestLaunchesSafeArgvWritesResultAuditAndImmediateLiveRow() async throws {
        let home = try home(), fake = FakeClaudeRunner(), live = LiveSessions(home: try self.home())
        // Permission flags are added only when a helper exists (no helper, no flags).
        try executable(home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-permissions"))
        let cli = try client(home, runner: fake)
        let launcher = SessionLauncher(home: home, cli: cli, started: { await live.recordLaunched($0) })
        let printed = UUID().uuidString.lowercased()
        await fake.configure(printedID: printed)
        _ = try request(home)
        await launcher.processPending(enabled: true)
        let calls = await fake.launches()
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(call.cwd?.path, home.path)
        XCTAssertEqual(call.environment["PULSAR_SPAWN_INTERNAL"], "1")
        let args = call.arguments
        XCTAssertEqual(Array(args.prefix(9)), ["-p", "Reply with exactly: READY", "--output-format", "json", "--name", "Repair launcher", "--permission-mode", "default", "--session-id"])
        XCTAssertNotNil(UUID(uuidString: args[9]))
        XCTAssertEqual(args[10], "-w"); XCTAssertTrue(args[11].hasPrefix("repair-launcher-"))
        XCTAssertEqual(Array(args[12..<14]), ["--model", "sonnet"])
        XCTAssertEqual(Array(args.suffix(4).prefix(3)), ["--permission-prompt-tool", "mcp__pulsar_permissions__approve", "--mcp-config"])
        let deliveries = await fake.calls.filter { $0.arguments.contains("--resume") }
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(deliveries.first?.arguments, ["-p", "--resume", printed, "--permission-mode", "default"] + PermissionBridge.arguments(session: printed, name: "🛠 Repair launcher", cwd: home, home: home) + ["--model", "sonnet", "--", "Repair the launcher and verify the result."])
        let allCalls = await fake.calls
        XCTAssertFalse(allCalls.contains { $0.path.path == "/usr/bin/open" || $0.arguments.contains("--desktop") })
        for forbidden in ["--bg", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "bypassPermissions"] { XCTAssertFalse(args.contains(forbidden)) }
        let result = try result(home)
        XCTAssertEqual(result.status, .started); XCTAssertEqual(result.sessionId, printed)
        XCTAssertEqual(result.open?.attach, "claude attach \(printed)")
        XCTAssertEqual(result.open?.desktop, "claude --desktop --resume \(printed)")
        XCTAssertEqual(result.route, "headless")
        XCTAssertTrue(result.reason?.contains("preserve focus") == true)
        let rows = await live.snapshot().live
        XCTAssertEqual(rows.map(\.displayTitle), ["Repair launcher"])
        let auditURL = home.appendingPathComponent(".claude/pulsar/session-requests/log.jsonl")
        let logs = try String(contentsOf: auditURL, encoding: .utf8).split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        XCTAssertEqual(logs.map { $0["event"] as! String }, ["request", "launch_intent", "outcome"])
        for log in logs {
            XCTAssertEqual(log["who"] as? String, "Orchestrator")
            XCTAssertEqual(log["title"] as? String, "Repair launcher")
            XCTAssertEqual((log["briefHash"] as? String)?.count, 64)
            XCTAssertNotNil(log["time"])
        }
        let permissions = try FileManager.default.attributesOfItem(atPath: auditURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o700)
        // Both repeated scans and a new consumer instance acknowledge the same request without another start.
        await launcher.processPending(enabled: true)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        let count = await fake.launches().count; XCTAssertEqual(count, 1)
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/pulsar/session-requests/request-one.result.json"))
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        let afterRecovery = await fake.launches().count; XCTAssertEqual(afterRecovery, 1)
        XCTAssertEqual(try self.result(home).sessionId, printed)
    }

    func testDesktopOwnedSeedNeverReceivesHeadlessBrief() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let sid = UUID().uuidString.lowercased()
        await fake.configure(printedID: sid)
        let record = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope/local_" + sid + ".json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: record)
        _ = try request(home)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        let result = try result(home)
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(result.sessionId, sid)
        XCTAssertTrue(result.reason?.contains("Desktop already owns") == true)
        let deliveries = await fake.calls.filter { $0.arguments.contains("--resume") }
        XCTAssertTrue(deliveries.isEmpty)
    }

    func testSeedIDMustComeFromJSONAndDetachedBriefOutlivesStart() async throws {
        let sid = UUID().uuidString.lowercased()
        XCTAssertNil(SessionLauncher.printedID("diagnostic uuid " + sid))
        XCTAssertNil(SessionLauncher.printedID("{\"session_id\":\"not-a-uuid\"}"))
        let home = try home()
        let script = home.appendingPathComponent("resume")
        try "#!/bin/sh\nsleep 0.3\necho READY\necho done > finished\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let output = await ClaudeProcessRunner().start(executable: script, arguments: [], cwd: home, log: home.appendingPathComponent("resume.log"))
        XCTAssertEqual(output.status, 0)
        XCTAssertNotNil(output.pid)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: home.appendingPathComponent("finished").path) { break }
            try await SafeSleep.sleep(.milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent("finished").path))
        XCTAssertTrue(try String(contentsOf: home.appendingPathComponent("resume.log"), encoding: .utf8).contains("READY"))
    }

    @MainActor
    func testAskBeforeStartingIsTheDefaultAndWaitsForTap() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let launcher = SessionLauncher(home: home, cli: cli)
        _ = try request(home)
        await launcher.processPending(enabled: false)
        XCTAssertEqual(try result(home).status, .queued)
        let calls = await fake.launches(); XCTAssertTrue(calls.isEmpty)
        let defaults = TestDefaults.suite(UUID().uuidString)!
        // Unset means ask: a fresh install never starts a queued session without a click.
        XCTAssertFalse(SessionLauncherService.automaticStarts(defaults: defaults))
        defaults.set(true, forKey: SessionLauncherService.approvalSetting)
        XCTAssertFalse(SessionLauncherService.automaticStarts(defaults: defaults))
        defaults.set(false, forKey: SessionLauncherService.approvalSetting)
        XCTAssertTrue(SessionLauncherService.automaticStarts(defaults: defaults))
        await launcher.processPending(enabled: false, approvedRequestID: "request-one")
        XCTAssertEqual(try result(home).status, .started)
        let secondHome = try self.home(), secondFake = FakeClaudeRunner()
        let secondCLI = try client(secondHome, runner: secondFake)
        _ = try request(secondHome)
        await SessionLauncher(home: secondHome, cli: secondCLI).processPending()
        XCTAssertEqual(try result(secondHome).status, .started)
    }

    @MainActor
    func testAcceptEditsRequestStartsInDefaultModeUnlessOptedIn() async throws {
        let defaults = TestDefaults.suite(UUID().uuidString)!
        XCTAssertFalse(SessionLauncherService.allowAcceptEdits(defaults: defaults))
        XCTAssertEqual(SessionLauncher.effectivePermissionMode(nil, allowAcceptEdits: false), "default")
        XCTAssertEqual(SessionLauncher.effectivePermissionMode("plan", allowAcceptEdits: false), "plan")
        for optIn in [false, true] {
            let home = try home(), fake = FakeClaudeRunner()
            let cli = try client(home, runner: fake)
            let printed = UUID().uuidString.lowercased()
            await fake.configure(printedID: printed)
            let path = try request(home)
            var value = try JSONDecoder().decode(SessionLaunchRequest.self, from: Data(contentsOf: path))
            value.permissionMode = "acceptEdits"
            try JSONEncoder().encode(value).write(to: path)
            await SessionLauncher(home: home, cli: cli).processPending(enabled: true, allowAcceptEdits: optIn)
            XCTAssertEqual(try result(home).status, .started)
            let expected = optIn ? "acceptEdits" : "default"
            let calls = await fake.calls.filter { $0.arguments.contains("--permission-mode") }
            XCTAssertEqual(calls.count, 2)
            for call in calls {
                let index = try XCTUnwrap(call.arguments.firstIndex(of: "--permission-mode"))
                XCTAssertEqual(call.arguments[index + 1], expected)
            }
            let stored = try JSONDecoder().decode(SessionLaunchRequest.self, from: Data(contentsOf: path))
            XCTAssertEqual(stored.permissionMode, expected)
        }
    }

    func testRequestFolderIs0700AndWrittenFilesAre0600() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        await fake.configure(printedID: UUID().uuidString.lowercased())
        let path = try request(home)
        let directory = path.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        func mode(_ url: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        XCTAssertEqual(try mode(directory), 0o700)
        for name in ["request-one.json", "request-one.result.json", "launches.json", "log.jsonl"] {
            XCTAssertEqual(try mode(directory.appendingPathComponent(name)), 0o600, name)
        }
    }

    @MainActor
    func testSnapshotServiceCannotConsumeOrApproveAnyRequests() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-isolated-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let service = SessionLauncherService(snapshotMode: true, snapshotHome: home)
        let directory = await service.launcher.directory
        XCTAssertEqual(directory, home.appendingPathComponent(".claude/pulsar/session-requests"))
        service.start()
        await service.approve("snapshot-request")
        await service.refreshRows()
        try await SafeSleep.sleep(.milliseconds(20))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.path), "Snapshots must not create a queue, launch process, or read a live request directory")
        XCTAssertTrue(service.entries.isEmpty)
        XCTAssertTrue(service.notices.isEmpty)
    }

    func testPendingApprovalFromEarlierBuildStartsOnNextLaunchWhenAskSettingIsOff() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: false)
        XCTAssertEqual(try result(home).status, .queued)
        let nextLaunch = SessionLauncher(home: home, cli: cli)
        await nextLaunch.processPending()
        XCTAssertEqual(try result(home).status, .started)
        let notices = await nextLaunch.startedNotices()
        XCTAssertEqual(notices.map(\.title), ["Repair launcher"])
        let calls = await fake.launches()
        XCTAssertEqual(calls.count, 1)
    }

    func testCapAndProviderGuardsQueueWithReasonAndNoApprovalAction() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home)
        let launcher = SessionLauncher(home: home, cli: cli)
        await launcher.processPending(hourlyCap: 1)
        _ = try request(home, id: "capped")
        await launcher.processPending(enabled: false, hourlyCap: 1)
        let capRows = await launcher.queueEntries()
        let cap = try XCTUnwrap(capRows.first)
        XCTAssertEqual(cap.result.status, .queued_cap)
        XCTAssertFalse(cap.needsApproval)
        XCTAssertTrue(cap.result.reason?.contains("cap") == true)
        let other = try self.home(), providerFake = FakeClaudeRunner()
        let providerCLI = try client(other, runner: providerFake)
        _ = try request(other)
        let blocked = SessionLauncher(home: other, cli: providerCLI,
            providers: RoutingFixtureProviders(values: [.init(id: .claude, available: false, status: "Unavailable")]))
        await blocked.processPending(enabled: false)
        let guardRows = await blocked.queueEntries()
        let guardRow = try XCTUnwrap(guardRows.first)
        XCTAssertEqual(guardRow.result.status, .queued_guard)
        XCTAssertFalse(guardRow.needsApproval)
        XCTAssertFalse(guardRow.result.reason?.isEmpty ?? true)
        let launches = await providerFake.launches()
        XCTAssertTrue(launches.isEmpty)
    }

    func testRollingCapQueuesPersistsAndAutomaticallyRetriesAtExpiry() async throws {
        let home = try home(), fake = FakeClaudeRunner(), now = Date()
        let cli = try client(home, runner: fake)
        let launcher = SessionLauncher(home: home, cli: cli)
        for i in 0..<6 { _ = try request(home, id: "request-\(i)") }
        await launcher.processPending(enabled: true, now: now)
        var count = await fake.launches().count; XCTAssertEqual(count, 5)
        XCTAssertEqual(try result(home, id: "request-5").status, .queued_cap)
        let restarted = SessionLauncher(home: home, cli: cli)
        await restarted.processPending(enabled: true, now: now.addingTimeInterval(3599))
        count = await fake.launches().count; XCTAssertEqual(count, 5)
        await restarted.processPending(enabled: true, now: now.addingTimeInterval(3601))
        count = await fake.launches().count; XCTAssertEqual(count, 6)
        XCTAssertEqual(try result(home, id: "request-5").status, .started)
    }

    func testNeedsLoginDoesNotStartThenCanRetryAfterLogin() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        await fake.configure(loggedIn: false)
        let launcher = SessionLauncher(home: home, cli: cli)
        _ = try request(home)
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .needs_login)
        let count = await fake.launches().count; XCTAssertEqual(count, 0)
        await fake.configure()
        await launcher.processPending(enabled: true, retryLogin: true)
        XCTAssertEqual(try result(home).status, .started)
    }

    func testInvalidCWDPermissionsOwnerBriefSizeAndModelsAreRejectedBeforeCLI() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let launcher = SessionLauncher(home: home, cli: cli)
        _ = try request(home, id: "outside", cwd: "/usr")
        _ = try request(home, id: "missing", cwd: home.appendingPathComponent("absent").path)
        _ = try request(home, id: "oversize", brief: String(repeating: "x", count: 20_481))
        _ = try request(home, id: "bytes", brief: String(repeating: "é", count: 10_241))
        _ = try request(home, id: "long-title", title: String(repeating: "x", count: 81))
        _ = try request(home, id: "model", model: "--dangerously-skip-permissions")
        let permissions = try request(home, id: "permissions")
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: permissions.path)
        let executable = try request(home, id: "executable")
        try FileManager.default.setAttributes([.posixPermissions: 0o744], ofItemAtPath: executable.path)
        let original = try request(home, id: "target")
        let target = home.appendingPathComponent("target.json")
        try FileManager.default.moveItem(at: original, to: target)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".claude/pulsar/session-requests/link.json"), withDestinationURL: target)
        let escape = home.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: URL(fileURLWithPath: "/usr"))
        _ = try request(home, id: "symlink-cwd", cwd: escape.path)
        _ = try request(home, id: "boundary", cwd: home.path + "-sibling")
        await launcher.processPending(enabled: true)
        for id in ["outside", "missing", "oversize", "bytes", "long-title", "model", "permissions", "executable", "link", "symlink-cwd", "boundary"] {
            XCTAssertEqual(try result(home, id: id).status, .queued_guard, id)
        }
        // Fake the expected owner instead of chown-ing any real file.
        let wrongOwnerHome = try self.home()
        let wrongOwnerCLI = try client(wrongOwnerHome, runner: fake)
        _ = try request(wrongOwnerHome)
        let wrongOwner = SessionLauncher(home: wrongOwnerHome, cli: wrongOwnerCLI, fileUID: getuid() + 1)
        await wrongOwner.processPending(enabled: true)
        XCTAssertEqual(try result(wrongOwnerHome).status, .queued_guard)
        XCTAssertTrue(try result(wrongOwnerHome).reason!.contains("owned"))
        let calls = await fake.launches(); XCTAssertTrue(calls.isEmpty)
    }

    func testBriefFileAndDefaultModelAndFailureAndStop() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let brief = home.appendingPathComponent("brief.txt")
        try Data("-This is still a positional brief".utf8).write(to: brief)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: brief.path)
        _ = try request(home, worktree: false, model: nil, briefPath: brief.path)
        let launcher = SessionLauncher(home: home, cli: cli)
        await launcher.processPending(enabled: true)
        let launches = await fake.launches()
        let call = try XCTUnwrap(launches.first)
        XCTAssertTrue(call.arguments.contains("--model")); XCTAssertTrue(call.arguments.contains("claude-opus-5-5")); XCTAssertFalse(call.arguments.contains("-w"))
        XCTAssertFalse(call.arguments.contains("-This is still a positional brief"))
        let delivery = await fake.calls.last
        XCTAssertEqual(Array(delivery!.arguments.suffix(2)), ["--", "-This is still a positional brief"])
        let id = try XCTUnwrap(result(home).sessionId)
        let stopped = await launcher.stop(sessionID: id); XCTAssertNil(stopped)
        let calls = await fake.calls; XCTAssertEqual(calls.last?.arguments, ["stop", id])
        await fake.configure(launchStatus: 1)
        _ = try request(home, id: "failure")
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home, id: "failure").status, .failed)
    }

    func testStopWhileAnotherLaunchIsPendingPreservesEndedState() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let live = LiveSessions(home: try self.home())
        let launcher = SessionLauncher(home: home, cli: cli, started: { await live.recordLaunched($0) })
        _ = try request(home)
        await launcher.processPending(enabled: true)
        let firstID = try XCTUnwrap(result(home).sessionId)
        _ = try request(home, id: "second")
        await fake.pauseNextLaunch()
        let pending = Task { await launcher.processPending(enabled: true) }
        for _ in 0..<100 {
            if await fake.isPaused() { break }
            try await SafeSleep.sleep(.milliseconds(5))
        }
        let paused = await fake.isPaused(); XCTAssertTrue(paused)
        let stopError = await launcher.stop(sessionID: firstID); XCTAssertNil(stopError)
        await fake.resumeLaunch(); await pending.value
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = try decoder.decode([LaunchedSession].self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")))
        XCTAssertEqual(records.first { $0.sessionId == firstID }?.ended, true)
        // A late launch acknowledgement must not resurrect a session whose end hook won the race.
        await live.markStopped(firstID)
        await live.recordLaunched(try XCTUnwrap(records.first { $0.sessionId == firstID }))
        let snapshot = await live.snapshot()
        XCTAssertFalse(snapshot.live.contains { $0.id == firstID })
    }

    func testCWDRevalidatedAfterAuthAndMalformedFilenameGetsAcknowledgement() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let cwd = home.appendingPathComponent("working")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        _ = try request(home, cwd: cwd.path)
        let launcher = SessionLauncher(home: home, cli: cli, connectionChanged: { _ in
            try? FileManager.default.removeItem(at: cwd)
            try? FileManager.default.createSymbolicLink(at: cwd, withDestinationURL: URL(fileURLWithPath: "/usr"))
        })
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .queued_guard)
        let launches = await fake.launches(); XCTAssertTrue(launches.isEmpty)
        _ = try request(home, id: "bad name")
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home, id: "bad name").status, .queued_guard)
    }

    func testRevokedApprovalAndCorruptHistoryFailClosed() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home)
        let launcher = SessionLauncher(home: home, cli: cli, standingApproval: { false })
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .queued)
        let calls = await fake.launches(); XCTAssertTrue(calls.isEmpty)
        _ = try request(home, id: "next")
        try Data("corrupt".utf8).write(to: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json"))
        let fresh = SessionLauncher(home: home, cli: cli)
        await fresh.processPending(enabled: true)
        let error = await fresh.lastError; XCTAssertNotNil(error)
        let launches = await fake.launches(); XCTAssertTrue(launches.isEmpty)
    }

    func testLauncherUsesBundledDesktopEvenWhenPATHContainsAnotherCLI() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let bundled = home.appendingPathComponent("Library/Application Support/Claude/claude-code/2.1.0/build/claude.app/Contents/MacOS/claude")
        try executable(bundled)
        _ = try request(home)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        let calls = await fake.launches()
        XCTAssertEqual(calls.first?.path.resolvingSymlinksInPath(), bundled.resolvingSymlinksInPath())
        XCTAssertEqual(calls.first?.arguments.first, "-p")
        XCTAssertFalse(calls.flatMap(\.arguments).contains("--bg"))
    }

    func testResolverPrefersPATHThenNumericNewestBundle() throws {
        let home = try home()
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        let old = root.appendingPathComponent("2.9.0/99/claude.app/Contents/MacOS/claude")
        let newest = root.appendingPathComponent("2.10.0/10/claude.app/Contents/MacOS/claude")
        try executable(old); try executable(newest)
        try executable(root.appendingPathComponent("2.10.0/9/claude.app/Contents/MacOS/claude"))
        XCTAssertEqual(ClaudeCLIResolver(home: home, path: "").resolve()?.resolvingSymlinksInPath(), newest.resolvingSymlinksInPath())
        let path = home.appendingPathComponent("bin/claude"); try executable(path)
        XCTAssertEqual(ClaudeCLIResolver(home: home, path: path.deletingLastPathComponent().path).resolve(), path)
    }

    @MainActor
    func testFakeAuthDrivesAllFeatureGatesAndExactLoginCommand() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let connection = ClaudeConnection(cli: cli)
        await fake.configure(loggedIn: false)
        await connection.check()
        for feature in ClaudeFeature.allCases { XCTAssertFalse(feature.isAvailable(status: connection.status), "\(feature)") }
        let path = try XCTUnwrap(cli.resolver.resolve())
        XCTAssertEqual(connection.status.loginCommand, "\"\(path.path)\" auth login")
        let command = "\"/Users/any user/a\\\"\\$b/claude\" auth login"
        XCTAssertTrue(ClaudeConnection.terminalScript(command: command).contains("do script"))
        await fake.configure()
        await connection.check()
        for feature in ClaudeFeature.allCases { XCTAssertTrue(feature.isAvailable(status: connection.status), "\(feature)") }
        XCTAssertEqual(connection.status.subscription, "Max"); XCTAssertNotNil(connection.status.verifiedAt)
        await fake.configure(loggedIn: false)
        await connection.check()
        XCTAssertFalse(connection.connected, "Runtime logout must flip to connect state")
        let absent = ClaudeCLI(resolver: ClaudeCLIResolver(home: try self.home(), path: ""), runner: fake)
        let missing = await absent.status()
        XCTAssertNil(missing.path); XCTAssertNil(missing.loginCommand); XCTAssertTrue(missing.reason!.contains("Install"))
    }

    @MainActor
    func testGateDoesNotConstructContentUntilConnectedOffscreen() async throws {
        _ = NSApplication.shared
        final class Counter { var count = 0 }
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let connection = ClaudeConnection(cli: cli)
        for feature in ClaudeFeature.allCases {
            let counter = Counter()
            let host = NSHostingView(rootView: ClaudeConnectionGate(connection: connection, feature: feature) {
                counter.count += 1
                return Text("Protected content")
            })
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(counter.count, 0)
            connection.accept(ClaudeCLIStatus(loggedIn: true, verifiedAt: Date()))
            host.rootView = ClaudeConnectionGate(connection: connection, feature: feature) {
                counter.count += 1
                return Text("Protected content")
            }
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(counter.count, 0)
            XCTAssertFalse(window.isOnAnyScreen)
            window.orderOut(nil)
            connection.accept(ClaudeCLIStatus(loggedIn: false, verifiedAt: Date()))
        }
    }

    @MainActor
    func testConnectionRecoveryActionsAndInstallGuidanceRenderOffscreen() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        func labels(_ object: AnyObject, depth: Int = 0) -> [String] {
            guard depth < 30 else { return [] }
            var result: [String] = []
            if let label = object.accessibilityLabel?() { result.append(label) }
            if let value = (object as? NSObject), value.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { result.append(text) }
            for child in object.accessibilityChildren?() ?? [] { result += labels(child as AnyObject, depth: depth + 1) }
            return result
        }
        let path = URL(fileURLWithPath: "/Users/Example User/bin/claude")
        for state in [ClaudeCLIStatus(path: path, version: "2.1.0", loggedIn: false),
                      ClaudeCLIStatus(),
                      ClaudeCLIStatus(path: path, version: "2.1.0", loggedIn: true, subscription: "Max", verifiedAt: Date())] {
            let connection = ClaudeConnection(status: state)
            let host = NSHostingView(rootView: ClaudeConnectionView(connection: connection, blocking: true)
                .frame(width: 680, height: 400).background(DesignTokens.surface))
            let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let text = labels(host).joined(separator: "\n")
            XCTAssertTrue(text.contains("Connection checks run automatically."), text)
            if state.loggedIn { XCTAssertTrue(text.contains("Connected"), text) }
            else if state.loginCommand != nil {
                XCTAssertTrue(text.contains("Sign in to Claude Code in Terminal."), text)
                XCTAssertFalse(text.contains(path.path), "Settings should not show executable paths")
                XCTAssertTrue(text.contains("Copy"), text)
                XCTAssertTrue(text.contains("Open in Terminal"), text)
            } else { XCTAssertTrue(text.contains("Install Claude Code — official instructions"), text) }
            XCTAssertFalse(window.isOnAnyScreen)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let name = state.loggedIn ? "connected" : state.path == nil ? "install" : "login"
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/pulsar-cli-\(name).png"))
        }
    }

    func testFeatureSourcesHaveNoCredentialHandlingOrBypassFlags() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for file in ["Sessions/ClaudeCLI.swift", "Sessions/ClaudeConnection.swift", "Sessions/SessionLauncher.swift"] {
            let text = try String(contentsOf: source.appendingPathComponent(file), encoding: .utf8)
            for forbidden in ["Keychain", "SecItem", "accessToken", "refreshToken", "apiKey", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "bypassPermissions"] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(forbidden), "\(file): \(forbidden)")
            }
            XCTAssertFalse(text.contains("#if DEBUG"))
        }
        let popover = try String(contentsOf: source.appendingPathComponent("Views/Popover/PopoverRootView.swift"), encoding: .utf8)
        XCTAssertTrue(popover.contains("AnswerInboxView("), "The menu bar must retain readable asks while disconnected")
        let inbox = try String(contentsOf: source.appendingPathComponent("CommandCentre/AnswerInbox.swift"), encoding: .utf8)
        XCTAssertTrue(inbox.contains("guard connection.connected else"), "Answer writes still require Claude connection")
    }
}


extension SessionLauncherTests {
    func testTaskKindChoosesCodexWorkerAndPersistsRouteWithFakeProviders() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
        try executable(worker)
        let path = try request(home, worktree: false, model: nil)
        var value = try JSONDecoder().decode(SessionLaunchRequest.self, from: Data(contentsOf: path))
        value.taskKind = .coding
        value.permissionMode = "plan"
        value.account = try ClaudeAccounts(home: home).add("work").name
        try JSONEncoder().encode(value).write(to: path)
        let providers = RoutingFixtureProviders(values: [
            .init(id: .claude, available: true, status: "Connected"),
            .init(id: .codex, available: true, status: "Connected", executable: home.appendingPathComponent("bin/codex").path,
                  models: ["gpt-6.1-sol"])])
        let launcher = SessionLauncher(home: home, cli: cli, providers: providers)
        await launcher.processPending(enabled: true)
        let output = try result(home)
        XCTAssertEqual(output.status, .started)
        XCTAssertEqual(output.route, "codex")
        XCTAssertEqual(output.modelRoute?.model, "gpt-6.1-sol")
        let calls = await fake.calls
        XCTAssertEqual(calls.last?.path, worker)
        XCTAssertTrue(calls.last?.arguments.contains("gpt-6.1-sol") == true)
        XCTAssertTrue(calls.last?.arguments.contains("plan") == true)
        XCTAssertEqual(calls.last?.environment["CLAUDE_CONFIG_DIR"], ClaudeAccount("work")?.configDirectory(home: home)?.path)
        XCTAssertEqual(output.account, "work")
        XCTAssertNil(calls.last?.environment["CLAUDECODE"])
        XCTAssertFalse(calls.contains { $0.arguments.contains("--session-id") })
        await launcher.processPending(enabled: true)
        let after = await fake.calls
        XCTAssertEqual(after.count, calls.count, "Durable acknowledgement prevents duplicate worker starts")
    }

    func testCodingKindWithoutOptionalProvidersUsesClaudeModelFlag() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        let path = try request(home, worktree: false, model: nil)
        var value = try JSONDecoder().decode(SessionLaunchRequest.self, from: Data(contentsOf: path))
        value.taskKind = .coding
        try JSONEncoder().encode(value).write(to: path)
        await SessionLauncher(home: home, cli: cli).processPending(enabled: true)
        XCTAssertEqual(try result(home).modelRoute?.model, "claude-sonnet-5-5")
        let launches = await fake.launches()
        XCTAssertTrue(launches.first?.arguments.contains("claude-sonnet-5-5") == true)
    }

    func testExplicitExhaustedFableDoesNotLeakIntoClaudeArguments() async throws {
        let home = try home(), fake = FakeClaudeRunner()
        let cli = try client(home, runner: fake)
        _ = try request(home, model: "fable")
        let providers = RoutingFixtureProviders(values: [.init(id: .claude, available: true, status: "Connected",
            modelRemaining: ["claude-fable-5-2": 0])])
        await SessionLauncher(home: home, cli: cli, providers: providers).processPending(enabled: true)
        let launches = await fake.launches()
        XCTAssertTrue(launches.first?.arguments.contains("claude-opus-5-5") == true)
        XCTAssertEqual(try result(home).modelRoute?.label, "Opus")
    }
}

struct RoutingFixtureProviders: RoutingProviderDiscovering {
    var values: [ProviderHealth]
    func discover(claude: ClaudeCLIStatus) async -> [ProviderHealth] { values }
}
