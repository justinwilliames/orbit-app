import CryptoKit
import Darwin
import Foundation
import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

private actor OverflowCalls {
    var checks: [OverflowKind] = []
    var runs: [OverflowKind] = []
    var accounts: [String] = []
    func checked(_ kind: OverflowKind) { checks.append(kind) }
    func ran(_ kind: OverflowKind, account: ClaudeAccount) { runs.append(kind); accounts.append(account.name) }
}
private struct FakeOverflow: OverflowSource {
    var kind: OverflowKind
    var available = true
    var succeeds = true
    var calls: OverflowCalls
    func availability(for work: OverflowWork) async -> OverflowAvailability {
        await calls.checked(kind); return .init(available: available, reason: "fixture")
    }
    func run(_ work: OverflowWork) async -> OverflowCompletion {
        await calls.ran(kind, account: work.account)
        return .init(source: kind, output: "Overflow fixture completed", succeeded: succeeds)
    }
}
private actor RoutingRunner: ClaudeCLIRunning {
    var environments: [[String: String]] = []
    var argumentLists: [[String]] = []
    var limited = false
    var method = "oauth"
    var limitedDelivery = false
    func limitDelivery() { limitedDelivery = true }
    func configure(limited: Bool = false, method: String = "oauth") { self.limited = limited; self.method = method }
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
        environments.append(environment)
        argumentLists.append(arguments)
        if arguments == ["auth", "status"] {
            return .init(status: 0, output: "{\"loggedIn\":true,\"authMethod\":\"\(method)\",\"email\":\"user@example.test\",\"subscriptionType\":\"Pro\",\"usageStatus\":\"available\"}")
        }
        if arguments == ["--version"] { return .init(status: 0, output: "fixture") }
        if limited { return .init(status: 1, output: "Usage limit reached") }
        guard let index = arguments.firstIndex(of: "--session-id") else { return .init(status: 0, output: "{\"result\":\"API completed\"}") }
        let id = arguments[index + 1]
        let root = URL(fileURLWithPath: environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"]! + "/.claude")
        let file = root.appendingPathComponent("projects/fixture/\(id).jsonl")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("{}\n".utf8).write(to: file)
        return .init(status: 0, output: "{\"session_id\":\"\(id)\"}")
    }
    func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
        environments.append(environment)
        argumentLists.append(arguments)
        if limitedDelivery { try? Data("{\"type\":\"result\",\"is_error\":true,\"result\":\"Usage limit reached\"}\n".utf8).write(to: log) }
        return .init(status: 0, output: "", pid: Int32.max)
    }
}
@MainActor private final class RoutingTransport: ChatTransport {
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> { AsyncStream { _ in } }
    func write(_ data: Data) throws {}
    func interrupt() throws {}
    func stop() {}
}

final class AccountRoutingTests: XCTestCase {
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("routing-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func client(_ home: URL, runner: RoutingRunner) throws -> ClaudeCLI {
        let file = home.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: file.deletingLastPathComponent().path), runner: runner)
    }
    private func request(_ home: URL, cwd: URL) throws {
        let queue = home.appendingPathComponent(".claude/pulsar/session-requests")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let request = SessionLaunchRequest(id: "routing", title: "Review folder rules", brief: "Review folder rules and report the result.", cwd: cwd.path,
            worktree: false, requested_by: "Orchestrator")
        try JSONEncoder().encode(request).write(to: queue.appendingPathComponent("routing.json"))
    }
    private func result(_ home: URL) throws -> SessionLaunchResult {
        try JSONDecoder().decode(SessionLaunchResult.self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/routing.result.json")))
    }
    func testTwoPrivateAccountsOrchestratorPinAndLongestFolderPrefix() throws {
        let home = try home(), store = ClaudeAccounts(home: home)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.pinOrchestrator(work); try store.select(personal)
        for account in [work, personal] {
            let directory = try XCTUnwrap(account.configDirectory(home: home))
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }
        XCTAssertNotEqual(work.configDirectory(home: home), personal.configDirectory(home: home))
        try store.map("~/code", to: work)
        try store.map("~/code/side-project", to: personal)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/client-project").path), work)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/side-project/src").path), personal)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/side-project-other").path), work)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code-other").path), personal)
        XCTAssertEqual(try store.orchestrator(), work)
        try store.map("~/code/side-project/", to: work)
        XCTAssertEqual(try store.load().mappings.count, 2)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/side-project").path), work)
        XCTAssertThrowsError(try store.map("relative", to: work))
        XCTAssertEqual(try store.orchestrator(), work)
    }
    func testUsageAccountSetsChatAndNewSessionsWhileFolderRulesStillWin() throws {
        let home = try home(), store = ClaudeAccounts(home: home)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.map("~/code/client-project", to: work)
        try store.setUsageAccount(personal)
        XCTAssertEqual(try store.orchestrator(), personal); XCTAssertEqual(try store.selected(), personal)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/other").path), personal)
        XCTAssertEqual(try store.assigned(to: home.appendingPathComponent("code/client-project/src").path), work)
        try store.setUsageAccount(.default)
        XCTAssertEqual(try store.orchestrator(), .default); XCTAssertEqual(try store.selected(), .default)
        XCTAssertThrowsError(try store.setUsageAccount(ClaudeAccount("missing")!))
        XCTAssertEqual(try store.load().mappings.count, 1)
    }
    func testLegacySelectionMigratesAndRemovalOnlyTouchesChosenFolder() throws {
        let home = try home(), store = ClaudeAccounts(home: home), fm = FileManager.default
        let work = try store.add("Work"), personal = try store.add("Personal")
        try Data(#"{"accounts":["Work","Personal"],"selected":"Work"}"#.utf8).write(to: store.file)
        XCTAssertEqual(try store.orchestrator(), work)
        try store.select(personal); XCTAssertEqual(try store.orchestrator(), work)
        try store.map("~/code/client-project", to: work)
        let workFolder = work.configDirectory(home: home)!, personalFolder = personal.configDirectory(home: home)!
        try Data("CLI-owned fixture".utf8).write(to: workFolder.appendingPathComponent("fixture"))
        try store.remove(work, deleteFolder: false)
        XCTAssertTrue(fm.fileExists(atPath: workFolder.appendingPathComponent("fixture").path))
        XCTAssertTrue(fm.fileExists(atPath: personalFolder.path))
        XCTAssertEqual(try store.orchestrator(), .default); XCTAssertTrue(try store.load().mappings.isEmpty)
        _ = try store.add("Work")
        try store.remove(work, deleteFolder: true)
        XCTAssertFalse(fm.fileExists(atPath: workFolder.path)); XCTAssertTrue(fm.fileExists(atPath: personalFolder.path))
        XCTAssertThrowsError(try store.remove(.default, deleteFolder: true))
    }
    func testLauncherPinsMappedAccountForSeedAndResume() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), runner = RoutingRunner()
        let cli = try client(home, runner: runner)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.pinOrchestrator(personal); try store.select(personal)
        try store.map("~", to: personal); try store.map("~/code/client-project", to: work)
        let folder = home.appendingPathComponent("code/client-project/src")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try request(home, cwd: folder)
        let launcher = SessionLauncher(home: home, cli: cli)
        await launcher.processPending(enabled: false)
        XCTAssertEqual(try result(home).status, .queued)
        let preflight = await runner.argumentLists
        XCTAssertTrue(preflight.allSatisfy { $0 == ["auth", "status"] || $0 == ["--version"] }, "Waiting for approval may inspect provider health, but must not start work")
        try store.map("~/code/client-project", to: personal)
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).account, work.name); XCTAssertEqual(try result(home).status, .started)
        let environments = await runner.environments
        let arguments = await runner.argumentLists
        XCTAssertEqual(arguments.filter { $0.contains("--session-id") }.count, 1)
        XCTAssertEqual(arguments.filter { $0.contains("--resume") }.count, 1)
        XCTAssertTrue(environments.allSatisfy { $0["CLAUDE_CONFIG_DIR"] == work.configDirectory(home: home)!.path })
        XCTAssertEqual(try store.orchestrator(), personal)
    }
    func testOverflowOrderAvailabilityAndWaitNeverChooseSubscriptionAccount() async throws {
        let home = try home(), store = ClaudeAccounts(home: home)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.pinOrchestrator(personal)
        let calls = OverflowCalls()
        let router = OverflowRouter(sources: [FakeOverflow(kind: .cliAPI, calls: calls), FakeOverflow(kind: .codex, available: false, calls: calls), FakeOverflow(kind: .local, calls: calls)])
        let workItem = OverflowWork(prompt: "Check folder rules", cwd: home, account: work)
        let result = await router.use(workItem, order: [.codex, .local, .cliAPI], action: .useOverflow)
        XCTAssertEqual(result?.source, .local)
        let checks = await calls.checks, runs = await calls.runs, accounts = await calls.accounts
        XCTAssertEqual(checks, [.codex, .local]); XCTAssertEqual(runs, [.local]); XCTAssertEqual(accounts, [work.name])
        let empty = await router.use(workItem, order: [], action: .useOverflow)
        let waiting = await router.use(workItem, order: [.cliAPI], action: .waitForReset)
        XCTAssertNil(empty); XCTAssertNil(waiting)
        XCTAssertNil(OverflowKind(rawValue: personal.name)); XCTAssertNil(OverflowKind(rawValue: "subscription"))
        XCTAssertEqual(try store.orchestrator(), personal)
        try store.configureOverflow([.local, .cliAPI], action: .useOverflow)
        XCTAssertEqual(try store.load().overflow, [.local, .cliAPI])
        XCTAssertThrowsError(try store.configureOverflow([.local, .local], action: .useOverflow))
    }
    func testFailedOverflowIsNotSubmittedToAnotherProvider() async throws {
        let home = try home(), calls = OverflowCalls()
        let router = OverflowRouter(sources: [FakeOverflow(kind: .local, succeeds: false, calls: calls), FakeOverflow(kind: .codex, calls: calls)])
        let result = await router.use(.init(prompt: "Review folder rules", cwd: home, account: .default), order: [.local, .codex], action: .useOverflow)
        XCTAssertEqual(result?.succeeded, false)
        let runs = await calls.runs; XCTAssertEqual(runs, [.local])
    }
    func testLauncherLimitUsesOverflowWithoutChangingMappedOrOrchestratorAccounts() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), runner = RoutingRunner(), calls = OverflowCalls()
        let cli = try client(home, runner: runner)
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.select(work); try store.pinOrchestrator(personal)
        try store.configureOverflow([.codex, .local], action: .useOverflow)
        await runner.configure(limited: true)
        try request(home, cwd: home)
        let router = OverflowRouter(sources: [FakeOverflow(kind: .codex, available: false, calls: calls), FakeOverflow(kind: .local, calls: calls)])
        let launcher = SessionLauncher(home: home, cli: cli, overflowRouter: router)
        await launcher.processPending(enabled: true); await launcher.processPending(enabled: true)
        let response = try result(home)
        XCTAssertEqual(response.status, .completed); XCTAssertEqual(response.route, "local"); XCTAssertEqual(response.account, work.name)
        let environments = await runner.environments, runs = await calls.runs
        XCTAssertEqual(environments.count, 3); XCTAssertEqual(runs, [.local])
        XCTAssertTrue(environments.allSatisfy { $0["CLAUDE_CONFIG_DIR"] == work.configDirectory(home: home)!.path })
        XCTAssertEqual(try store.selected(), work); XCTAssertEqual(try store.orchestrator(), personal)
    }
    func testLimitAfterSuccessfulSeedUsesOverflowOnce() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), runner = RoutingRunner(), calls = OverflowCalls()
        let cli = try client(home, runner: runner), work = try store.add("Work")
        _ = try store.add("Personal"); try store.select(work)
        try store.configureOverflow([.local], action: .useOverflow)
        await runner.limitDelivery(); try request(home, cwd: home)
        let launcher = SessionLauncher(home: home, cli: cli,
            overflowRouter: OverflowRouter(sources: [FakeOverflow(kind: .local, calls: calls)]))
        await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .started)
        await launcher.processPending(enabled: true); await launcher.processPending(enabled: true)
        XCTAssertEqual(try result(home).status, .completed)
        let runs = await calls.runs, accounts = await calls.accounts
        XCTAssertEqual(runs, [.local]); XCTAssertEqual(accounts, [work.name])
    }
    func testEmptyOverflowWaitsForResetEvenWithAnotherSubscriptionAvailable() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), runner = RoutingRunner()
        let cli = try client(home, runner: runner), work = try store.add("Work")
        _ = try store.add("Personal"); try store.select(work)
        try store.configureOverflow([], action: .useOverflow)
        await runner.configure(limited: true); try request(home, cwd: home)
        let launcher = SessionLauncher(home: home, cli: cli)
        await launcher.processPending(enabled: true)
        XCTAssertTrue(try result(home).reason!.contains("Waiting for reset"))
        XCTAssertEqual(try result(home).account, work.name)
        let environments = await runner.environments
        XCTAssertEqual(environments.count, 3)
    }
    func testCLIReportsReadOnlyEmailPlanUsageAndAPIOnlyWhenCLIExposesIt() async throws {
        let home = try home(), runner = RoutingRunner(), cli = try client(home, runner: runner)
        let status = await cli.status(account: .default)
        XCTAssertEqual(status.email, "user@example.test"); XCTAssertEqual(status.subscription, "Pro"); XCTAssertEqual(status.usage, "available")
        XCTAssertTrue(status.accountSummary.contains("user@example.test"))
        XCTAssertTrue(ClaudeCLIStatus().accountSummary.contains("Usage: unknown"))
        let source = CLIAPIOverflowSource(cli: cli), work = OverflowWork(prompt: "Review folder rules", cwd: home, account: .default)
        let subscription = await source.availability(for: work); XCTAssertFalse(subscription.available)
        await runner.configure(method: "api_key")
        let api = await source.availability(for: work); XCTAssertTrue(api.available)
        let completion = await source.run(work); XCTAssertTrue(completion.succeeded)
        let stub = await CodexOverflowSource(path: "/fixture/missing").availability(for: work)
        let local = await LocalOverflowSource(path: "/fixture/missing").availability(for: work)
        XCTAssertFalse(stub.available); XCTAssertFalse(local.available)
    }
    @MainActor
    func testNativeLimitKeepsPinnedHomeAndUsesOrderedOverflow() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), calls = OverflowCalls()
        let work = try store.add("Work"), personal = try store.add("Personal")
        try store.pinOrchestrator(work); try store.select(personal)
        try store.configureOverflow([.local], action: .useOverflow)
        let model = NativeChatModel(transport: RoutingTransport(), cwd: home, accounts: store,
            overflowRouter: OverflowRouter(sources: [FakeOverflow(kind: .local, calls: calls)]), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        model.changeAccount(try store.orchestrator()); model.draft = "Review folder rules"; model.sendDraft()
        model.receive(try ChatWire.line(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected"]]))
        let deadline = Date().addingTimeInterval(2)
        while model.busy, Date() < deadline { try await SafeSleep.sleep(.milliseconds(10)) }
        XCTAssertTrue(model.waitingForUsageReset); XCTAssertEqual(model.account, work)
        XCTAssertTrue(model.entries.contains { $0.text == "Overflow fixture completed" })
        let accounts = await calls.accounts; XCTAssertEqual(accounts, [work.name])
        XCTAssertEqual(try store.selected(), personal)
        model.newConversation(); model.useOverflow()
        try await SafeSleep.sleep(.milliseconds(10))
        let afterNewConversation = await calls.accounts
        XCTAssertEqual(afterNewConversation, [work.name], "A fresh conversation must not replay a hidden old prompt")
        model.disconnect()
    }
    func testPrivateAccountTranscriptDiscoveryAndLogCarryAccount() async throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("Work")
        _ = try store.add("Personal")
        let id = UUID().uuidString.lowercased(), folder = work.projects(home: home).appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let records: [[String: Any]] = [
            ["type": "custom-title", "customTitle": "Review folder rules"],
            ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date()), "cwd": home.path,
             "message": ["role": "assistant", "content": [["type": "text", "text": "Checking folder rules."]]]]
        ]
        var data = Data()
        for record in records { data.append(try JSONSerialization.data(withJSONObject: record)); data.append(10) }
        try data.write(to: folder.appendingPathComponent(id + ".jsonl"))
        let sessions = LiveSessions(home: home)
        await sessions.refresh()
        let snapshot = await sessions.snapshot(), row = try XCTUnwrap(snapshot.sessions.first { $0.cliSessionId == id })
        XCTAssertEqual(row.account, "Work"); XCTAssertEqual(row.cwd, home.path)
        let log = try await sessions.log(for: id); XCTAssertTrue(log.contains("Checking folder rules."))
    }
    @MainActor
    func testAccountNamesReachLiveCardsAndRenderOffscreen() async throws {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApplication.shared.accessibilityAttributeValue(enhanced)
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApplication.shared.accessibilitySetValue(previous, forAttribute: enhanced) }
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("Work")
        let sessions = LiveSessions(home: home), id = UUID().uuidString.lowercased()
        await sessions.recordLaunched(.init(requestId: "fixture", sessionId: id, title: "Review folder rules", startedAt: Date(), account: work.name))
        let snapshot = await sessions.snapshot()
        let row = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(row.accountLabel, "Work")
        let source = try XCTUnwrap(snapshot.applying(to: RoutingFlowSnapshot()).sources[id])
        XCTAssertEqual(source.account, "Work"); XCTAssertEqual(AccountNameTag(name: source.account).label, "Work")
        let host = NSHostingView(rootView: CommandCentreSessionCard(source: source, status: "Ready", size: CGSize(width: 260, height: 145)))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 160), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await SafeSleep.sleep(.milliseconds(60))
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); XCTAssertFalse(window.isOnAnyScreen)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsWide, 0)
        func labels(_ object: AnyObject, depth: Int = 0) -> [String] {
            guard depth < 20 else { return [] }
            var result: [String] = []
            if let label = object.accessibilityLabel?() { result.append(label) }
            if let value = object as? NSObject, value.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = value.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { result.append(text) }
            for child in object.accessibilityChildren?() ?? [] { result += labels(child as AnyObject, depth: depth + 1) }
            return result
        }
        let text = labels(host).joined(separator: " ")
        XCTAssertTrue(text.contains("Account: Work") || text.contains("Work"), text)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/pulsar-account-card.png"))
    }
}

/// Every test runs in its own temp home. Nothing here reads or writes the real config directory.
final class AccountFolderSetupTests: XCTestCase {
    private let fm = FileManager.default

    private func home() throws -> URL {
        let home = fm.temporaryDirectory.appendingPathComponent("account-setup-" + UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { [fm] in
            _ = try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.appendingPathComponent(".claude/projects").path)
            try? fm.removeItem(at: home)
        }
        return home
    }

    /// A main config dir holding shared setup, history and private sign-in state.
    @discardableResult
    private func populate(_ main: URL) throws -> URL {
        try fm.createDirectory(at: main, withIntermediateDirectories: true)
        try Data("{\"fixtureSetting\":true}".utf8).write(to: main.appendingPathComponent("settings.json"))
        try Data("# fixture instructions\n".utf8).write(to: main.appendingPathComponent("CLAUDE.md"))
        for folder in ["skills/fixture-skill", "agents", "hooks", "projects/-fixture-project", "statsig", "todos", "sessions", "shell-snapshots"] {
            try fm.createDirectory(at: main.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("skill body".utf8).write(to: main.appendingPathComponent("skills/fixture-skill/SKILL.md"))
        try Data("{}\n".utf8).write(to: main.appendingPathComponent("projects/-fixture-project/fixture.jsonl"))
        try Data("{\"fixture\":\"sign-in\"}".utf8).write(to: main.appendingPathComponent(".credentials.json"))
        try Data("{}".utf8).write(to: main.appendingPathComponent("history.jsonl"))
        try Data("{}".utf8).write(to: main.appendingPathComponent(".claude.json"))
        return main
    }

    /// Relative path, type and content hash of every entry, without following links.
    private func listing(_ root: URL) throws -> [String] {
        var rows: [String] = []
        guard let walker = fm.enumerator(atPath: root.path) else { return rows }
        while let relative = walker.nextObject() as? String {
            let path = root.appendingPathComponent(relative).path
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            switch info.st_mode & S_IFMT {
            case S_IFLNK: rows.append(relative + " link " + ((try? fm.destinationOfSymbolicLink(atPath: path)) ?? "?"))
            case S_IFDIR: rows.append(relative + " dir")
            default:
                let digest = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path)))
                rows.append(relative + " file " + digest.map { String(format: "%02x", $0) }.joined())
            }
        }
        return rows.sorted()
    }

    private func isLink(_ url: URL, to target: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
            && (try? fm.destinationOfSymbolicLink(atPath: url.path)) == target.path
    }

    func testCleanHomeWithoutMainDirAddsNothingAndCreatesNothingOutsideTheAccount() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let setup = AccountFolderSetup(home: home, environment: [:])
        let report = try setup.setUp(account: work)
        XCTAssertEqual(report.added, []); XCTAssertEqual(report.conflicts, []); XCTAssertNil(report.probe)
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".claude").path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: work.configDirectory(home: home)!.path), [])
        XCTAssertEqual(report.lines, ["Nothing to share yet."])
    }

    func testPopulatedMainDirSharesSetupAndHistoryButNeverSignIn() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let main = try populate(home.appendingPathComponent(".claude"))
        let before = try listing(main)
        let setup = AccountFolderSetup(home: home, environment: [:])
        XCTAssertEqual(setup.mainDirectory.path, main.path)
        let report = try setup.setUp(account: work)
        print(try XCTUnwrap(report.probe))
        XCTAssertEqual(report.added, ["settings.json", "CLAUDE.md", "skills", "agents", "hooks", "projects"])
        XCTAssertEqual(report.conflicts, [])
        let folder = try XCTUnwrap(work.configDirectory(home: home))
        for name in report.added { XCTAssertTrue(isLink(folder.appendingPathComponent(name), to: main.appendingPathComponent(name)), name) }
        for name in [".credentials.json", ".claude.json", "statsig", "todos", "sessions", "shell-snapshots", "history.jsonl"] {
            var info = stat()
            XCTAssertNotEqual(lstat(folder.appendingPathComponent(name).path, &info), 0, name)
        }
        XCTAssertTrue(try XCTUnwrap(report.probe).hasPrefix("Probe self-check work: wrote .orbit-probe-"))
        XCTAssertEqual(try listing(main), before, "the probe is removed and the main dir is untouched")
        XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("projects/-fixture-project/fixture.jsonl").path))
        XCTAssertEqual(setup.loadManifest().links.count, 6)
        XCTAssertEqual(report.lines.first, "Shared: settings.json, CLAUDE.md, skills, agents, hooks, projects")
    }

    func testConfigDirOverrideIsTheMainDirUnlessItIsAnAccountFolder() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let custom = try populate(home.appendingPathComponent("custom-config"))
        let setup = AccountFolderSetup(home: home, environment: ["CLAUDE_CONFIG_DIR": custom.path])
        XCTAssertEqual(setup.mainDirectory.path, custom.path)
        let report = try setup.setUp(account: work)
        print(try XCTUnwrap(report.probe))
        let folder = try XCTUnwrap(work.configDirectory(home: home))
        XCTAssertTrue(isLink(folder.appendingPathComponent("projects"), to: custom.appendingPathComponent("projects")))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent(".claude").path))
        XCTAssertEqual(AccountFolderSetup(home: home, environment: ["CLAUDE_CONFIG_DIR": "~/custom-config"]).mainDirectory.path, custom.path)
        let inside = AccountFolderSetup(home: home, environment: ["CLAUDE_CONFIG_DIR": folder.path])
        XCTAssertEqual(inside.mainDirectory.path, home.appendingPathComponent(".claude").path)
        XCTAssertEqual(AccountFolderSetup(home: home, environment: ["CLAUDE_CONFIG_DIR": ""]).mainDirectory.path, home.appendingPathComponent(".claude").path)
    }

    func testExistingEntriesAreConflictsAndNeverTouched() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let main = try populate(home.appendingPathComponent(".claude"))
        let folder = try XCTUnwrap(work.configDirectory(home: home))
        let own = Data("{\"accountOwn\":true}".utf8)
        try own.write(to: folder.appendingPathComponent("settings.json"))
        let elsewhere = home.appendingPathComponent("elsewhere-skills")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("skills"), withDestinationURL: elsewhere)
        let report = try AccountFolderSetup(home: home, environment: [:]).setUp(account: work)
        XCTAssertEqual(report.conflicts, ["settings.json", "skills"])
        XCTAssertFalse(report.added.contains("settings.json")); XCTAssertFalse(report.added.contains("skills"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("settings.json")), own)
        XCTAssertTrue(isLink(folder.appendingPathComponent("skills"), to: elsewhere))
        XCTAssertTrue(report.lines.contains("Left as is (the account has its own): settings.json, skills"))
        XCTAssertNotNil(main)
    }

    func testRerunIsIdempotentAndSetUpAllCoversEveryAccount() throws {
        let home = try home(), store = ClaudeAccounts(home: home)
        let work = try store.add("work"), personal = try store.add("personal")
        try populate(home.appendingPathComponent(".claude"))
        let setup = AccountFolderSetup(home: home, environment: [:])
        let first = try setup.setUp(account: work)
        let again = try setup.setUp(account: work)
        XCTAssertEqual(again.added, []); XCTAssertEqual(again.alreadyPresent, first.added); XCTAssertEqual(again.conflicts, [])
        let all = setup.setUpAll()
        XCTAssertEqual(all.map(\.account), ["work", "personal"])
        XCTAssertEqual(all[0].added, []); XCTAssertEqual(all[1].added, first.added); XCTAssertTrue(all.allSatisfy { $0.error == nil })
        XCTAssertEqual(setup.setUpAll().flatMap(\.added), [])
        XCTAssertEqual(setup.loadManifest().links.count, 12)
        XCTAssertNotNil(personal)
    }

    func testUndoRemovesOnlyOurLinksAndLeavesMainDirByteIdentical() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let main = try populate(home.appendingPathComponent(".claude"))
        let before = try listing(main)
        let setup = AccountFolderSetup(home: home, environment: [:])
        _ = try setup.setUp(account: work)
        let folder = try XCTUnwrap(work.configDirectory(home: home))
        // The user re-points one link themselves: undo must leave it alone.
        let replacement = home.appendingPathComponent("user-agents")
        try fm.createDirectory(at: replacement, withIntermediateDirectories: true)
        try fm.removeItem(at: folder.appendingPathComponent("agents"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("agents"), withDestinationURL: replacement)
        let report = setup.undoAll()
        XCTAssertEqual(Set(report.removed), Set(["settings.json", "CLAUDE.md", "skills", "hooks", "projects"].map { "work/" + $0 }))
        XCTAssertEqual(report.conflicts, ["work/agents"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["agents"])
        XCTAssertTrue(isLink(folder.appendingPathComponent("agents"), to: replacement))
        XCTAssertEqual(try listing(main), before)
        XCTAssertEqual(setup.loadManifest().links, [])
        XCTAssertEqual(setup.undoAll().removed, [])
    }

    func testHistoryProbeFailureThrowsAClearError() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let main = try populate(home.appendingPathComponent(".claude"))
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: main.appendingPathComponent("projects").path)
        let setup = AccountFolderSetup(home: home, environment: [:])
        XCTAssertThrowsError(try setup.setUp(account: work)) { error in
            let message = error.localizedDescription
            print("Probe failure message: " + message)
            XCTAssertTrue(message.hasPrefix("Couldn’t share session history with work: "), message)
        }
        let all = setup.setUpAll()
        XCTAssertTrue(all[0].error?.hasPrefix("Couldn’t share session history with work") == true)
        // The links made before the failure are still recorded for undo.
        XCTAssertEqual(setup.loadManifest().links.count, 6)
    }

    func testRemovingAnAccountFolderLeavesTheSharedMainDirIntact() throws {
        let home = try home(), store = ClaudeAccounts(home: home), work = try store.add("work")
        let main = try populate(home.appendingPathComponent(".claude"))
        let before = try listing(main)
        _ = try AccountFolderSetup(home: home, environment: [:]).setUp(account: work)
        try store.remove(work, deleteFolder: true)
        XCTAssertFalse(fm.fileExists(atPath: work.configDirectory(home: home)!.path))
        XCTAssertEqual(try listing(main), before)
    }
}
