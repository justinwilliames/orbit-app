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
        sources = [CLIAPIOverflowSource(cli: cli), CodexOverflowSource(path: cli.resolver.path), LocalOverflowSource(path: cli.resolver.path)]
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
            arguments: ["-p", work.prompt, "--output-format", "json", "--permission-mode", "default"],
            cwd: work.cwd, timeout: 120, environment: work.account.environment(home: cli.resolver.home))
        let json = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? [String: Any]
        return .init(source: kind, output: json?["result"] as? String ?? result.output,
            succeeded: result.status == 0 && json?["is_error"] as? Bool != true && !ClaudeUsageLimit.isLimit(result.output))
    }
}
/// Stubs report installation status, but remain unavailable until the model router supplies an adapter.
struct CodexOverflowSource: OverflowSource {
    let kind = OverflowKind.codex
    var path: String
    func availability(for work: OverflowWork) async -> OverflowAvailability {
        let installed = path.split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: String($0) + "/codex") }
        return .init(available: false, reason: installed ? "Installed · waiting for model router adapter" : "Codex CLI unavailable")
    }
    func run(_ work: OverflowWork) async -> OverflowCompletion { .init(source: kind, output: "Model router adapter required", succeeded: false) }
}
struct LocalOverflowSource: OverflowSource {
    let kind = OverflowKind.local
    var path: String
    func availability(for work: OverflowWork) async -> OverflowAvailability {
        let installed = path.split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: String($0) + "/ollama") }
        return .init(available: false, reason: installed ? "Installed · waiting for model router adapter" : "Local model runtime unavailable")
    }
    func run(_ work: OverflowWork) async -> OverflowCompletion { .init(source: kind, output: "Model router adapter required", succeeded: false) }
}
