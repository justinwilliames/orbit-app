import Foundation

/// Subscription accounts cannot be represented as overflow sources.
enum OverflowKind: String, Codable, CaseIterable, Sendable {
    case cliAPI, codex, local
    var label: String {
        switch self {
        case .cliAPI: return "CLI API key · billed per use"
        case .codex: return "Codex"
        case .local: return "Local models"
        }
    }
}
enum LimitAction: String, Codable, CaseIterable, Sendable {
    case waitForReset, useOverflow
    var label: String { self == .waitForReset ? "Wait for reset" : "Use overflow" }
}
struct OverflowWork: Sendable {
    var prompt: String
    var cwd: URL
    var account: ClaudeAccount
    var taskKind: RoutingTaskKind = .reasoning
    var triage: DelegationTriage = .init()
    var outward = false
    var permissionMode = "default"
}
struct OverflowAvailability: Equatable, Sendable {
    var available: Bool
    var reason: String
}
struct OverflowCompletion: Equatable, Sendable {
    var source: OverflowKind
    var output: String
    var succeeded: Bool
}
/// The model router supplies execution adapters. Availability alone never starts work.
protocol OverflowSource: Sendable {
    var kind: OverflowKind { get }
    func availability(for work: OverflowWork) async -> OverflowAvailability
    func run(_ work: OverflowWork) async -> OverflowCompletion
}
struct OverflowRouter: Sendable {
    var sources: [any OverflowSource]
    init(sources: [any OverflowSource]) { self.sources = sources }
    init(cli: ClaudeCLI = ClaudeCLI()) {
        sources = [CLIAPIOverflowSource(cli: cli), CodexOverflowSource(path: cli.resolver.path, home: cli.resolver.home, runner: cli.runner), LocalOverflowSource(path: cli.resolver.path, home: cli.resolver.home, runner: cli.runner)]
    }
    func use(_ work: OverflowWork, order: [OverflowKind], action: LimitAction) async -> OverflowCompletion? {
        guard action == .useOverflow else { return nil }
        for kind in order {
            guard let source = sources.first(where: { $0.kind == kind }),
                  await source.availability(for: work).available else { continue }
            // A failed execution may already have side effects. Never submit it to a second provider.
            return await source.run(work)
        }
        return nil
    }
}
struct CLIAPIOverflowSource: OverflowSource {
    let kind = OverflowKind.cliAPI
    var cli: ClaudeCLI
    func availability(for work: OverflowWork) async -> OverflowAvailability {
        let status = await cli.status(account: work.account)
        return .init(available: status.loggedIn && status.usesConfiguredAPI,
            reason: status.usesConfiguredAPI ? "API billing configured in CLI" : "Configure API billing in the CLI itself")
    }
    func run(_ work: OverflowWork) async -> OverflowCompletion {
        guard let path = cli.resolver.resolve() else { return .init(source: kind, output: "CLI unavailable", succeeded: false) }
        let result = await cli.runner.run(executable: path,
            arguments: ["-p", work.prompt, "--output-format", "json", "--permission-mode", work.permissionMode]
                + PermissionBridge.arguments(session: UUID().uuidString.lowercased(), name: "Pulsar overflow", cwd: work.cwd, home: cli.resolver.home),
            cwd: work.cwd, timeout: 120, environment: work.account.environment(home: cli.resolver.home))
        let json = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any]
        return .init(source: kind, output: json?["result"] as? String ?? result.output,
            succeeded: result.status == 0 && json?["is_error"] as? Bool != true && !ClaudeUsageLimit.isLimit(result.output))
    }
}
/// Execute the same fit policy inside the user's ordered overflow provider list.
struct RoutedOverflowSource: OverflowSource {
    var kind: OverflowKind
    var home: URL
    var discovery: any RoutingProviderDiscovering
    var runner: any ClaudeCLIRunning

    private func selection(_ work: OverflowWork) async throws -> (ModelRoute, [ProviderHealth]) {
        let health = await discovery.discover(claude: ClaudeCLIStatus())
            .filter { kind == .codex ? $0.id == .codex : $0.id.isLocal }
        let route = try RoutingPolicy.bundled(home: home).resolve(kind: work.taskKind,
            triage: work.triage, providers: health, outward: work.outward)
        return (route, health)
    }
    func availability(for work: OverflowWork) async -> OverflowAvailability {
        do {
            let (route, _) = try await selection(work)
            return .init(available: true, reason: route.line)
        } catch { return .init(available: false, reason: error.localizedDescription) }
    }
    func run(_ work: OverflowWork) async -> OverflowCompletion {
        do {
            let (route, health) = try await selection(work)
            let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
            guard FileManager.default.isExecutableFile(atPath: worker.path) else {
                return .init(source: kind, output: "Run Pulsar Setup to install the model worker.", succeeded: false)
            }
            let directory = home.appendingPathComponent(".claude/pulsar/session-requests")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let id = UUID().uuidString.lowercased()
            let brief = directory.appendingPathComponent(id + ".overflow.txt")
            defer { try? FileManager.default.removeItem(at: brief) }
            try Data(work.prompt.utf8).write(to: brief, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: brief.path)
            var args = ["--provider", route.provider.rawValue, "--model", route.model, "--effort", route.effort,
                "--brief-file", brief.path, "--cwd", work.cwd.path, "--id", id, "--home", home.path,
                "--kind", work.outward ? "outward" : work.taskKind.rawValue, "--permission-mode", work.permissionMode]
            if let local = health.first(where: { $0.id == route.provider })?.localProvider { args += ["--local-provider", local.rawValue] }
            if let executable = health.first(where: { $0.id == route.provider })?.executable { args += ["--executable", executable] }
            let result = await runner.run(executable: worker, arguments: args, cwd: work.cwd, timeout: 300,
                environment: work.account.environment(home: home))
            return .init(source: kind, output: result.output, succeeded: result.status == 0)
        } catch { return .init(source: kind, output: error.localizedDescription, succeeded: false) }
    }
}
struct CodexOverflowSource: OverflowSource {
    let kind = OverflowKind.codex
    var path: String
    var home = FileManager.default.homeDirectoryForCurrentUser
    var runner: any ClaudeCLIRunning = ClaudeProcessRunner()
    private var adapter: RoutedOverflowSource {
        RoutedOverflowSource(kind: kind, home: home, discovery: ProviderDiscovery(home: home, path: path, runner: runner), runner: runner)
    }
    func availability(for work: OverflowWork) async -> OverflowAvailability { await adapter.availability(for: work) }
    func run(_ work: OverflowWork) async -> OverflowCompletion { await adapter.run(work) }
}
struct LocalOverflowSource: OverflowSource {
    let kind = OverflowKind.local
    var path: String
    var home = FileManager.default.homeDirectoryForCurrentUser
    var runner: any ClaudeCLIRunning = ClaudeProcessRunner()
    private var adapter: RoutedOverflowSource {
        RoutedOverflowSource(kind: kind, home: home, discovery: ProviderDiscovery(home: home, path: path, runner: runner), runner: runner)
    }
    func availability(for work: OverflowWork) async -> OverflowAvailability { await adapter.availability(for: work) }
    func run(_ work: OverflowWork) async -> OverflowCompletion { await adapter.run(work) }
}
