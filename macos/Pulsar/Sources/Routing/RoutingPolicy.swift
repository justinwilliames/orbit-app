import Foundation

enum RoutingTaskKind: String, Codable, CaseIterable, Sendable {
    case reasoning, architecture, ambiguous, build, integration, copy, outward, browser, messaging, crm
    case coding, tests, review, mechanical, lint, rename, summary, lookup, classify
    case largeSurface = "large-surface"
}

/// The source skill's six-question triage. Parallelism requires independent ownership.
struct DelegationTriage: Codable, Equatable, Sendable {
    var independentUnits = 1
    var expectedContextFraction = 0.0
    var needsFreshWindow = false
    var parallelUnits = 1
    var requiredReadTokens = 0
    var needsOpusReasoning = true
    var irreducibleReadSurface = true

    var largeSurface: Bool { requiredReadTokens > 150_000 && irreducibleReadSurface }
    var delegate: Bool {
        independentUnits >= 2 || expectedContextFraction > 0.30 || needsFreshWindow
            || parallelUnits >= 2 || largeSurface || !needsOpusReasoning
    }
    var summary: String {
        if largeSurface { return "fresh 1M delegate; keep the orchestrator lean" }
        if parallelUnits >= 2 { return "fan out independent units with disjoint file ownership" }
        if delegate { return "fresh-window delegate; verify the returned result" }
        return "in-session Claude judgment"
    }
}

enum ModelProvider: String, Codable, CaseIterable, Sendable {
    case claude, codex, ollama, lmstudio, codexOSS
    var isLocal: Bool { self == .ollama || self == .lmstudio || self == .codexOSS }
}

struct ProviderHealth: Codable, Equatable, Sendable, Identifiable {
    var id: ModelProvider
    var available: Bool
    var status: String
    var executable: String? = nil
    /// nil means the tool has not published an entitlement list, not an empty list.
    var models: [String]? = nil
    /// Fractions left, never inferred from token totals. Unknown stays unknown.
    var remaining: Double? = nil
    var modelRemaining: [String: Double]? = nil
    var checkedAt: Date = Date()
    var connectCommand: String? = nil
    var localProvider: ModelProvider? = nil
}

struct ModelRoute: Codable, Hashable, Sendable {
    var provider: ModelProvider
    var model: String
    var label: String
    var effort: String
    var why: String
    var largeContext = false
    var line: String { "\(label): \(why)" }
}

struct RoutingPolicy: Codable, Sendable {
    /// Retained through reviewed model changes, including approved legacy policies.
    struct DelegationRules: Codable, Equatable, Sendable {
        var `default`: String
        var worktreeIsolation: String
        var sessionException: String
        var launcher: String
        var forbidden: [String]
        var userChat: String
        var liveOutward: String
    }
    struct Model: Codable, Sendable {
        var provider: ModelProvider; var model: String; var label: String; var effort: String
        var explicitOnly: Bool?; var largeContext: Bool?
        var trial: Bool? = nil
    }
    struct TaskRule: Codable, Sendable {
        var why: String; var tiers: [[String]]
        var claudeOnly: Bool?; var localEligible: Bool?
    }
    var version: Int
    var provenance: String? = nil
    var models: [String: Model]
    var tasks: [String: TaskRule]
    var delegation: DelegationRules? = nil

    static func bundled(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Self {
        let approved = home.appendingPathComponent(".claude/pulsar/delegation/policy.json")
        if FileManager.default.fileExists(atPath: approved.path) {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: approved))
        }
        // One artifact is used by Swift, offline pulsar-spawn, and installed CLI skills.
        let roots = [PulsarResources.root]
        for root in roots {
            let url = root.appendingPathComponent("claude-integration/skills/pulsar-delegation/policy.json")
            if let data = try? Data(contentsOf: url) { return try JSONDecoder().decode(Self.self, from: data) }
        }
        throw Failure.message("Pulsar routing policy is missing. Reinstall Pulsar.")
    }
    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
    }

    static let trialKinds: Set<RoutingTaskKind> = [.summary, .lookup, .classify, .lint, .rename, .mechanical]

    func resolve(kind: RoutingTaskKind, triage: DelegationTriage = .init(),
                 providers: [ProviderHealth], explicitModel: String? = nil,
                 outward: Bool = false) throws -> ModelRoute {
        // A live/connector boundary overrides every task label, explicit local request and quota.
        let claudeOnly = outward || tasks[kind.rawValue]?.claudeOnly == true
        let effective: RoutingTaskKind = triage.largeSurface ? .largeSurface : outward ? .outward : kind
        guard let rule = tasks[effective.rawValue] else { throw Failure.message("Unknown task kind.") }
        var tiers = rule.tiers
        if let explicitModel {
            let aliases = ["opus": "opus", "sonnet": "sonnet", "haiku": "haiku", "fable": "fable",
                           "opus[1m]": "opus1m", "sonnet[1m]": "sonnet"]
            let key = effective == .largeSurface && ["opus", "opus[1m]", "claude-opus-5-5"].contains(explicitModel)
                ? "opus1m" : aliases[explicitModel] ?? models.keys.sorted().first { models[$0]?.model == explicitModel }
            guard let key, let model = models[key], !model.provider.isLocal || rule.localEligible == true,
                  !claudeOnly || model.provider == .claude,
                  model.trial != true || (!claudeOnly && Self.trialKinds.contains(effective)),
                  effective != .largeSurface || model.largeContext == true else {
                throw Failure.message("Requested model does not fit this task or its live-work boundary.")
            }
            tiers.insert([key], at: 0)
        }
        var skipped = false
        for tier in tiers {
            var candidates: [(ModelRoute, Double?, Int)] = []
            for (index, key) in tier.enumerated() {
                guard let model = models[key], explicitModel != nil || model.explicitOnly != true,
                      !claudeOnly || model.provider == .claude,
                      model.trial != true || (!claudeOnly && Self.trialKinds.contains(effective)),
                      !model.provider.isLocal || rule.localEligible == true,
                      let health = providers.first(where: { $0.id == model.provider }), health.available else { continue }
                let quarantined = Set(models.values.filter { $0.provider == model.provider && $0.trial == true }.map(\.model))
                let target = model.model == "*" ? health.models?.sorted().first(where: { !quarantined.contains($0) }) : model.model
                guard let target, health.models == nil || health.models!.contains(target) else { continue }
                let left = health.modelRemaining?[target] ?? health.remaining
                if let left, left <= 0 { continue }
                let reason = explicitModel != nil && tier == tiers.first ? "explicit model request; " + rule.why : rule.why
                let route = ModelRoute(provider: model.provider, model: target,
                    label: model.model == "*" ? model.label + " " + target : model.label,
                    effort: model.effort, why: (model.trial == true ? "trial, low-risk only; " : "") + (skipped ? "best fit unavailable or exhausted; " : "") + reason,
                    largeContext: model.largeContext == true)
                candidates.append((route, left, index))
            }
            // Remaining usage is ONLY a tie-break inside an equal-fit tier. Unknown isn't zero.
            if !candidates.isEmpty {
                if candidates.allSatisfy({ $0.1 != nil }) {
                    candidates.sort { $0.1! == $1.1! ? $0.2 < $1.2 : $0.1! > $1.1! }
                }
                return candidates[0].0
            }
            skipped = true
        }
        throw Failure.message("No healthy route with usage left. Connect Claude Code or wait for usage to reset.")
    }
}
