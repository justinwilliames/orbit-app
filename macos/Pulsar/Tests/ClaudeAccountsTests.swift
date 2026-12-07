import AppKit
import SwiftUI
import Foundation
import XCTest
@testable import Pulsar

private actor AccountRunner: ClaudeCLIRunning {
    struct Call: Sendable { var arguments: [String]; var environment: [String: String] }
    private(set) var calls: [Call] = []
    var limited = false
    var method = "oauth"
    func configure(limited: Bool = false, method: String = "oauth") { self.limited = limited; self.method = method }
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
        calls.append(Call(arguments: arguments, environment: environment))
        if arguments == ["auth", "status"] { return ClaudeCLIOutput(status: 0, output: "{\"loggedIn\":true,\"authMethod\":\"\(method)\"}") }
        if arguments == ["--version"] { return ClaudeCLIOutput(status: 0, output: "fixture") }
        if limited { return ClaudeCLIOutput(status: 1, output: "{\"is_error\":true,\"result\":\"Usage limit reached\"}") }
        let session = arguments[arguments.firstIndex(of: "--session-id")! + 1]
        let root = URL(fileURLWithPath: environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"]! + "/.claude")
        let transcript = root.appendingPathComponent("projects/fixture/" + session + ".jsonl")
        try? FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("{}\n".utf8).write(to: transcript)
        return ClaudeCLIOutput(status: 0, output: "{\"session_id\":\"\(session)\"}")
    }
    func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
        calls.append(Call(arguments: arguments, environment: environment))
        return ClaudeCLIOutput(status: 0, output: "", pid: 123)
    }
}

@MainActor
private final class AccountChatTransport: ChatTransport {
    var starts = 0
    var writes = 0
    var stopped = false
    var continuation: AsyncStream<ChatTransportEvent>.Continuation?
    func start(executable: URL, arguments: [String], cwd: URL) throws -> AsyncStream<ChatTransportEvent> {
        starts += 1
        let (stream, continuation) = AsyncStream<ChatTransportEvent>.makeStream()
        self.continuation = continuation
        return stream
    }
    func write(_ data: Data) throws { writes += 1 }
    func interrupt() throws {}
    func stop() { stopped = true; continuation?.finish() }
}

final class ClaudeAccountsTests: XCTestCase {
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("accounts-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }
    private func cli(home: URL, runner: AccountRunner) throws -> ClaudeCLI {
        let executable = home.appendingPathComponent("bin/claude")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return ClaudeCLI(resolver: ClaudeCLIResolver(home: home, path: executable.deletingLastPathComponent().path), runner: runner)
    }
    private func request(_ home: URL, id: String = "fixture") throws {
        let queue = home.appendingPathComponent(".claude/pulsar/session-requests")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        let value = SessionLaunchRequest(id: id, title: "Check routing", brief: "Check routing and report the outcome.", cwd: home.path,
            worktree: false, requested_by: "Orchestrator", parent: "parent-fixture")
        try JSONEncoder().encode(value).write(to: queue.appendingPathComponent(id + ".json"))
    }

    func testFoldersAre0700MetadataOnlyAndDefaultPathsStayUnchanged() throws {
        let home = try home(), store = ClaudeAccounts(home: home)
        let normal = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: normal, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let original = Data("{\"fixtureSetting\":true}".utf8)
        try original.write(to: home.appendingPathComponent(".claude.json"))
        let work = try store.add("work")
        for folder in [work.configDirectory(home: home)!, work.configDirectory(home: home)!.deletingLastPathComponent()] {
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: work.configDirectory(home: home)!.path)
        try store.prepare(work)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: work.configDirectory(home: home)!.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try store.selected(), .default)
        try store.select(work); XCTAssertEqual(try store.selected(), work)
        try store.select(.default)
        XCTAssertNil(ClaudeAccount.default.configDirectory(home: home))
        XCTAssertEqual(ClaudeAccount.default.projects(home: home), normal.appendingPathComponent("projects"))
        XCTAssertEqual(ChatWorkspace(home: home).config, home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(".claude.json")), original)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: normal.path)[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        XCTAssertNil(ClaudeAccount("../other")); XCTAssertNil(ClaudeAccount("bad name"))
        let linked = ClaudeAccount("linked")!
        try FileManager.default.createSymbolicLink(at: linked.configDirectory(home: home)!, withDestinationURL: normal)
        XCTAssertThrowsError(try store.prepare(linked))
    }

    func testExactLoginCommandAndCleanChosenEnvironment() throws {
        let home = URL(fileURLWithPath: "/fixture/Example User"), cli = URL(fileURLWithPath: "/fixture/a\"$`/claude")
        let work = ClaudeAccount("work")!
        XCTAssertEqual(work.loginCommand(cli: cli, home: home), "CLAUDE_CONFIG_DIR=\"/fixture/Example User/Library/Application Support/Pulsar/accounts/work\" \"/fixture/a\\\"\\$\\`/claude\" auth login")
        XCTAssertEqual(ClaudeAccount.default.loginCommand(cli: cli, home: home), ClaudeCLIStatus.quote(cli.path) + " auth login")
        let inherited = ["CLAUDE_CONFIG_DIR": "/fixture/wrong", "CLAUDECODE": "1", "CLAUDE_FUTURE_MARKER": "1", "ANTHROPIC_API_KEY": "fixture", "UNRELATED_SECRET": "fixture", "PATH": "/usr/bin:/bin"]
        for account in [ClaudeAccount.default, work] {
            let env = account.environment(home: home, source: inherited)
            let expected = account.configDirectory(home: home).map { ["CLAUDE_CONFIG_DIR": $0.path] } ?? [:]
            XCTAssertEqual(env.filter { $0.key.hasPrefix("CLAUDE") }, expected)
            XCTAssertEqual(Set(env.keys), Set(["HOME", "PATH", "LANG", "USER", "TMPDIR", "SHELL"] + (account == .default ? [] : ["CLAUDE_CONFIG_DIR"])))
        }
    }

    func testPerAccountStatusUsesChosenEnvironmentAndOnlyReportsCLIAuthMethod() async throws {
        let home = try home(), runner = AccountRunner(), client = try cli(home: home, runner: runner)
        let store = ClaudeAccounts(home: home), work = try store.add("work")
        try store.select(work)
        await runner.configure(method: "api_key")
        let status = await client.status()
        XCTAssertEqual(status.account, work); XCTAssertTrue(status.loggedIn); XCTAssertTrue(status.usesConfiguredAPI)
        XCTAssertEqual(status.loginCommand, work.loginCommand(cli: try XCTUnwrap(status.path), home: home))
        let calls = await runner.calls
        XCTAssertEqual(calls.map(\.arguments), [["auth", "status"], ["--version"]])
        for call in calls { XCTAssertEqual(call.environment.filter { $0.key.hasPrefix("CLAUDE") }, ["CLAUDE_CONFIG_DIR": work.configDirectory(home: home)!.path]) }
        let normal = await client.status(account: .default)
        XCTAssertFalse(normal.loginCommand!.contains("CLAUDE_CONFIG_DIR"))
        XCTAssertEqual(try store.selected(), work, "Checking another account must not select it")
    }

    func testQueuedLaunchPinsAccountAndBothProcessesUseItAfterSettingsChange() async throws {
        let home = try home(), runner = AccountRunner(), client = try cli(home: home, runner: runner)
        let store = ClaudeAccounts(home: home), work = try store.add("work"), other = try store.add("other")
        try store.select(work); try request(home)
        let launcher = SessionLauncher(home: home, cli: client)
        await launcher.processPending(enabled: false)
        let preflight = await runner.calls
        XCTAssertTrue(preflight.allSatisfy { $0.arguments == ["auth", "status"] || $0.arguments == ["--version"] }, "Approval waits may inspect health but must not start work")
        try store.select(other)
        await launcher.processPending(enabled: true)
        let calls = await runner.calls
        XCTAssertEqual(calls.filter { $0.arguments.contains("--session-id") }.count, 1)
        XCTAssertEqual(calls.filter { $0.arguments.contains("--resume") }.count, 1)
        for call in calls {
            XCTAssertEqual(call.environment.filter { $0.key.hasPrefix("CLAUDE") }, ["CLAUDE_CONFIG_DIR": work.configDirectory(home: home)!.path])
        }
        XCTAssertEqual(calls.last?.environment["PULSAR_PARENT_SESSION_ID"], "parent-fixture")
        let resultURL = home.appendingPathComponent(".claude/pulsar/session-requests/fixture.result.json")
        let result = try JSONDecoder().decode(SessionLaunchResult.self, from: Data(contentsOf: resultURL))
        XCTAssertEqual(result.status, .started); XCTAssertEqual(result.account, "work")
    }

    func testLauncherLimitNeverRotatesOrAutomaticallyRetries() async throws {
        let home = try home(), runner = AccountRunner(), client = try cli(home: home, runner: runner)
        let store = ClaudeAccounts(home: home), work = try store.add("work")
        _ = try store.add("other"); try store.select(work); try request(home)
        await runner.configure(limited: true)
        let launcher = SessionLauncher(home: home, cli: client)
        await launcher.processPending(enabled: true)
        await launcher.processPending(enabled: true, retryLogin: true)
        let calls = await runner.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(try store.selected(), work)
        let resultURL = home.appendingPathComponent(".claude/pulsar/session-requests/fixture.result.json")
        let result = try JSONDecoder().decode(SessionLaunchResult.self, from: Data(contentsOf: resultURL))
        XCTAssertEqual(result.status, .failed); XCTAssertEqual(result.account, "work")
        XCTAssertTrue(result.reason!.contains("account work. Waiting for reset"))
    }

    @MainActor
    func testNativeLimitKeepsAccountAndWaitsForResetWithoutQueueOrReconnect() throws {
        let transport = AccountChatTransport(), home = try home()
        let model = NativeChatModel(transport: transport, cwd: home, accounts: ClaudeAccounts(home: home),
            permissions: PermissionCenter(home: home), resolve: { URL(fileURLWithPath: "/fixture/claude") })
        let work = ClaudeAccount("work")!
        model.changeAccount(work)
        model.draft = "Check routing"; model.sendDraft()
        model.draft = "Queued work"; model.sendDraft()
        model.receive(try ChatWire.line(["type": "rate_limit_event", "rate_limit_info": ["status": "rejected"]]))
        XCTAssertTrue(model.waitingForUsageReset); XCTAssertEqual(model.account, work)
        XCTAssertTrue(model.status.contains("account work. Waiting for reset")); XCTAssertTrue(transport.stopped)
        XCTAssertTrue(model.queued.isEmpty)
        model.draft = "Still waiting"; model.sendDraft()
        model.newConversation(); model.draft = "New conversation"; model.sendDraft()
        XCTAssertEqual(transport.starts, 1); XCTAssertEqual(transport.writes, 1)
        model.usageWindowDidReset(); model.sendDraft()
        XCTAssertEqual(transport.starts, 2); XCTAssertEqual(model.account, work)
        model.disconnect()
    }

    @MainActor
    func testPTYLimitDoesNotStartFallback() async throws {
        let root = try home(), terminal = AccountChatTransport(), fallback = AccountChatTransport()
        let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root, account: ClaudeAccount("work")!), terminal: terminal, fallback: fallback)
        let stream = try remote.start(executable: URL(fileURLWithPath: "/fixture/claude"), arguments: [], cwd: root)
        terminal.continuation?.yield(.bytes(Data("You've hit your limit · resets tomorrow\n".utf8)))
        var limited = false
        for await event in stream { if case .usageLimit = event { limited = true; break } }
        XCTAssertTrue(limited); XCTAssertEqual(fallback.starts, 0)
        remote.stop()
    }

    @MainActor
    func testRealPTYAndFallbackCarryExactlyTheWorkspaceAccount() async throws {
        for name in ["default", "work"] {
            let root = try home(), account = ClaudeAccount(name)!
            let executable = root.appendingPathComponent("fake-claude")
            let script = #"""
            #!/usr/bin/python3
            import os, sys, json, pathlib
            home = pathlib.Path(__file__).resolve().parent
            with (home / 'chat-env.jsonl').open('a') as out:
                out.write(json.dumps(dict(args=sys.argv[1:], env=dict(os.environ))) + '\n')
            if '--remote-control' in sys.argv:
                print("error: unknown option '--remote-control'", flush=True)
                sys.exit(1)
            for line in sys.stdin:
                print(json.dumps(dict(type='result', session_id='fixture-session')), flush=True)
            """#
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let remote = ChatRemoteTransport(workspace: ChatWorkspace(home: root, account: account))
            let model = NativeChatModel(transport: remote, resolve: { executable })
            model.changeAccount(account)
            model.draft = "Check routing"; model.sendDraft()
            let end = Date().addingTimeInterval(8)
            while model.busy, Date() < end { try await SafeSleep.sleep(.milliseconds(10)) }
            model.disconnect()
            XCTAssertFalse(model.busy)
            XCTAssertEqual(model.sessionID, "fixture-session")
            let calls = try String(contentsOf: root.appendingPathComponent("chat-env.jsonl"), encoding: .utf8)
                .split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
            XCTAssertEqual(calls.count, 2)
            XCTAssertTrue((calls.first?["args"] as? [String])?.contains("--remote-control") == true)
            for call in calls {
                let env = try XCTUnwrap(call["env"] as? [String: String])
                XCTAssertEqual(env.filter { $0.key.hasPrefix("CLAUDE") }, account.configDirectory(home: root).map { ["CLAUDE_CONFIG_DIR": $0.path] } ?? [:])
                XCTAssertNil(env["ANTHROPIC_API_KEY"]); XCTAssertNil(env["CLAUDECODE"])
                XCTAssertEqual(env["HOME"], root.path)
            }
        }
    }

    func testNewAccountCodeHasNoCredentialReadsOrDebugBranchesUsingGrep() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        process.arguments = ["-Ein", "SecItem|Keychain|kSec[A-Z]|accessToken|refreshToken|\\.credentials|security find-|#if DEBUG"] + [
            "macos/Pulsar/Sources/Sessions/ClaudeAccounts.swift", "macos/Pulsar/Sources/Sessions/ClaudeCLI.swift",
            "macos/Pulsar/Sources/Sessions/ClaudeUsageLimit.swift", "macos/Pulsar/Sources/Sessions/ClaudeAccountsView.swift",
            "macos/Pulsar/Sources/Sessions/OverflowSource.swift", "macos/Pulsar/Sources/Sessions/SessionLauncher.swift",
            "macos/Pulsar/Sources/Sessions/LiveSessions.swift", "macos/Pulsar/Sources/Chat/NativeChatModel.swift",
            "macos/Pulsar/Sources/CommandCentre/AnswerInbox.swift", "scripts/pulsar-spawn"
        ].map { root.appendingPathComponent($0).path }
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 1, String(decoding: output, as: UTF8.self))
    }
}

/// Records what the Accounts screen asked for. Nothing here runs the CLI, Terminal, the chat or the Claude app.
@MainActor
private final class AccountsProbe {
    var logins: [String] = []
    var chats: [String] = []
    var opened: [URL] = []
    var statuses: [String: ClaudeCLIStatus] = [:]
    var app: URL?

    func services(home: URL) -> AccountsServices {
        AccountsServices(
            store: ClaudeAccounts(home: home),
            setup: AccountFolderSetup(home: home, environment: [:]),
            status: { [unowned self] account in self.statuses[account.name] },
            overflow: { _ in [:] },
            login: { [unowned self] account in self.logins.append(account.name) },
            changeChat: { [unowned self] account in self.chats.append(account.name) },
            desktop: ClaudeDesktopApp(locate: { [unowned self] in self.app }, open: { [unowned self] url in self.opened.append(url) }))
    }
}

@MainActor
final class AccountsViewTests: XCTestCase {
    private let fm = FileManager.default

    private func home() throws -> URL {
        let home = fm.temporaryDirectory.appendingPathComponent("accounts-view-" + UUID().uuidString).resolvingSymlinksInPath()
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { [fm] in try? fm.removeItem(at: home) }
        return home
    }

    private func populate(_ home: URL) throws {
        let main = home.appendingPathComponent(".claude")
        try fm.createDirectory(at: main.appendingPathComponent("projects/-fixture"), withIntermediateDirectories: true)
        try fm.createDirectory(at: main.appendingPathComponent("skills"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: main.appendingPathComponent("settings.json"))
    }

    private func status(_ account: String, loggedIn: Bool, email: String? = nil) -> ClaudeCLIStatus {
        var value = ClaudeCLIStatus(); value.loggedIn = loggedIn; value.email = email; value.account = ClaudeAccount(account)!
        return value
    }

    // MARK: Add account

    func testAddAccountIsAlwaysAvailableAndOpensTheSheet() throws {
        let home = try home(), probe = AccountsProbe(), model = AccountsScreenModel(services: probe.services(home: home))
        model.newName = "left over"
        model.addTapped()
        XCTAssertTrue(model.showingAdd); XCTAssertEqual(model.newName, "")
        model.cancelAdd()
        XCTAssertFalse(model.showingAdd)
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Sessions/ClaudeAccountsView.swift"), encoding: .utf8)
        let line = try XCTUnwrap(source.split(separator: "\n").first { $0.contains("ClaudeAccountsView.add_account") })
        XCTAssertFalse(line.contains(".disabled"), "+ Add account is never greyed out")
    }

    func testAddIsEnabledOnlyForAValidUniqueName() {
        var existing = ClaudeAccounts.State(); existing.accounts = ["Work"]
        func form(_ typed: String) -> AddAccountForm { AddAccountForm(typed: typed, existing: existing) }
        XCTAssertFalse(form("").canAdd); XCTAssertNil(form("").message); XCTAssertNil(form("").savedAs)
        XCTAssertFalse(form("   ").canAdd); XCTAssertNil(form("   ").message)
        XCTAssertFalse(form("!!!").canAdd); XCTAssertEqual(form("!!!").message, "Use at least one letter or number.")
        XCTAssertTrue(form("Personal").canAdd); XCTAssertEqual(form("Personal").savedAs, "Saved as: Personal"); XCTAssertNil(form("Personal").message)
        XCTAssertEqual(form("fixture.user@example.com").folder, "fixture-user-example-com")
        XCTAssertEqual(form("My   side  account").folder, "My-side-account")
        XCTAssertEqual(form("-_client--work-").folder, "client-work")
        XCTAssertEqual(form("Ünïcode name").folder, "n-code-name")
        XCTAssertEqual(form(String(repeating: "a", count: 63) + " b" + String(repeating: "c", count: 20)).folder, String(repeating: "a", count: 63))
        XCTAssertEqual(form(String(repeating: "x", count: 100)).folder?.count, 64)
        XCTAssertFalse(form("work").canAdd); XCTAssertEqual(form("work").message, "An account saved as work already exists.")
        XCTAssertFalse(form("Default").canAdd)
        XCTAssertEqual(AddAccountForm.helper, "A name you’ll recognise, like Work or your email. Orbit makes a folder for this account’s sign-in.")
        for typed in ["Personal", "fixture.user@example.com", "My   side  account", String(repeating: "x", count: 100)] {
            XCTAssertNotNil(ClaudeAccount(form(typed).folder!), typed)
        }
    }

    func testSheetOpensWithTheNameFieldFocused() async throws {
        _ = NSApplication.shared
        var name = ""
        let binding = Binding(get: { name }, set: { name = $0 })
        let host = NSHostingView(rootView: AddAccountSheet(name: binding, existing: .init(), onCancel: {}, onAdd: { _ in }))
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        var focused = false
        for _ in 0..<40 where !focused {
            try await SafeSleep.sleep(.milliseconds(25))
            focused = (window.firstResponder as? NSTextView)?.isFieldEditor == true || window.firstResponder is NSTextField
        }
        XCTAssertFalse(window.isOnAnyScreen)
        XCTAssertTrue(focused, "first responder: \(String(describing: window.firstResponder))")
    }

    func testAddCreatesFolderSharesSetupAndOffersSignInWithoutLoggingIn() throws {
        let home = try home(); try populate(home)
        let probe = AccountsProbe(), model = AccountsScreenModel(services: probe.services(home: home))
        model.addTapped(); model.newName = "Client work"
        let folder = try XCTUnwrap(AddAccountForm(typed: model.newName, existing: model.state).folder)
        model.add(folder: folder)
        XCTAssertNil(model.error); XCTAssertFalse(model.showingAdd)
        XCTAssertEqual(model.state.accounts, ["Client-work"]); XCTAssertEqual(model.added?.name, "Client-work")
        XCTAssertEqual(model.changes.first, "Shared: settings.json, skills, projects")
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Library/Application Support/Pulsar/accounts/Client-work").path))
        XCTAssertEqual(probe.logins, [], "adding never opens the Terminal login")
        model.signIn(try XCTUnwrap(model.added))
        XCTAssertEqual(probe.logins, ["Client-work"])
    }

    func testAddShowsTheHistoryErrorWhenTheProbeFails() throws {
        let home = try home(); try populate(home)
        let projects = home.appendingPathComponent(".claude/projects")
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: projects.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: projects.path) }
        let model = AccountsScreenModel(services: AccountsProbe().services(home: home))
        model.add(folder: "work")
        XCTAssertEqual(model.added?.name, "work")
        XCTAssertTrue(model.error?.hasPrefix("Couldn’t share session history with work: ") == true, model.error ?? "nil")
    }

    // MARK: Account for usage

    func testUsageSwitchSetsBothAccountsAndShowsTheConfirmationLine() async throws {
        let home = try home(), probe = AccountsProbe(), model = AccountsScreenModel(services: probe.services(home: home))
        model.add(folder: "work")
        await model.setUsage("work")
        let state = try ClaudeAccounts(home: home).load()
        XCTAssertEqual(state.orchestrator, "work"); XCTAssertEqual(state.selected, "work")
        XCTAssertEqual(probe.chats, ["work"])
        XCTAssertEqual(model.confirmation?.text, "Now using work for the CLI chat and new sessions · sign-in not checked yet")
        XCTAssertEqual(model.confirmation?.needsSignIn, false)

        probe.statuses["work"] = status("work", loggedIn: false)
        await model.setUsage("work")
        XCTAssertEqual(model.confirmation?.text, "Now using work for the CLI chat and new sessions · Not signed in")
        XCTAssertEqual(model.confirmation?.needsSignIn, true)

        probe.statuses["default"] = status("default", loggedIn: true, email: "fixture@example.com")
        await model.setUsage("default")
        XCTAssertEqual(model.confirmation?.text, "Now using Main for the CLI chat and new sessions · Signed in as fixture@example.com")
        XCTAssertEqual(model.confirmation?.needsSignIn, false)
        XCTAssertEqual(probe.chats, ["work", "work", "default"]); XCTAssertEqual(probe.logins, [])
    }

    func testClaudeAppFlagOnlyWhenTheAppIsFound() async throws {
        let home = try home(), probe = AccountsProbe(), model = AccountsScreenModel(services: probe.services(home: home))
        model.add(folder: "work")
        await model.setUsage("work")
        XCTAssertNil(model.desktopFlag)
        model.openClaude(); XCTAssertEqual(probe.opened, [])
        let app = URL(fileURLWithPath: "/Applications/Claude.app")
        probe.app = app
        await model.setUsage("default")
        XCTAssertEqual(model.desktopFlag, "Claude app still uses its own sign-in. To move it too: in the Claude app, log out of Claude.ai, then sign in as Main.")
        model.openClaude(); XCTAssertEqual(probe.opened, [app])
        XCTAssertEqual(ClaudeDesktopApp.bundleIdentifier, "com.anthropic.claudefordesktop")
    }

    // MARK: Proof renders

    private func proofDirectory() throws -> URL {
        let value = ProcessInfo.processInfo.environment["PULSAR_PROOF_DIR"] ?? ""
        let url = value.isEmpty ? fm.temporaryDirectory.appendingPathComponent("accounts-proof") : URL(fileURLWithPath: value)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, name: String) async throws -> String {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let window = OffscreenTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await SafeSleep.sleep(.milliseconds(150))
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        XCTAssertFalse(window.isOnAnyScreen)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: bitmap)
        let file = try proofDirectory().appendingPathComponent("accounts-\(name)-\(dark ? "dark" : "light").png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
        print("Proof render: " + file.lastPathComponent + " \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
        return file.path
    }

    private func screen(_ model: AccountsScreenModel) -> some View {
        Form { ClaudeAccountsView(model: model) }.formStyle(.grouped)
            .foregroundStyle(DesignTokens.text).background(DesignTokens.surface).font(.system(size: 13))
            .buttonStyle(SecondaryButtonStyle())
    }

    func testProofRendersOfScreenSheetAndSwitch() async throws {
        for dark in [false, true] {
            let home = try home(); try populate(home)
            let probe = AccountsProbe()
            probe.statuses["default"] = status("default", loggedIn: true, email: "fixture@example.com")
            let model = AccountsScreenModel(services: probe.services(home: home))
            model.add(folder: "work")
            _ = try await render(screen(model), size: CGSize(width: 760, height: 680), dark: dark, name: "screen")

            var name = "fixture.user@example.com"
            let binding = Binding(get: { name }, set: { name = $0 })
            _ = try await render(AddAccountSheet(name: binding, existing: model.state, onCancel: {}, onAdd: { _ in }),
                                 size: CGSize(width: 420, height: 230), dark: dark, name: "add-sheet")

            probe.app = URL(fileURLWithPath: "/Applications/Claude.app")
            probe.statuses["work"] = status("work", loggedIn: false)
            await model.setUsage("work")
            XCTAssertEqual(model.confirmation?.text, "Now using work for the CLI chat and new sessions · Not signed in")
            XCTAssertNotNil(model.desktopFlag)
            _ = try await render(screen(model), size: CGSize(width: 760, height: 680), dark: dark, name: "after-switch")
            XCTAssertEqual(probe.logins, []); XCTAssertEqual(probe.opened, [])
        }
    }
}
