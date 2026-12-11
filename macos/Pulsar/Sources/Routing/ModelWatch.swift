import Foundation
import Darwin

struct WatchedModels: Codable, Sendable {
    var provider: ModelProvider
    var models: [String]
    var source: String
}

/// Only identifiers cross the discovery boundary. Provider prose is never a prompt or a command.
enum ModelIdentifiers {
    static func valid(_ value: String, provider: ModelProvider) -> Bool {
        let pattern: String
        switch provider {
        case .claude: pattern = #"^claude-(?:opus|sonnet|haiku|fable)-[0-9]+(?:[.-][0-9]+)*(?:-[0-9]{8})?$"#
        case .codex: pattern = #"^(?:gpt-[0-9]+(?:\.[0-9]+)*(?:-[a-z][a-z0-9]*)*|o[0-9]+(?:-[a-z0-9]+)*)$"#
        default: pattern = #"^[a-zA-Z0-9][a-zA-Z0-9._/-]{0,119}(?::[a-zA-Z0-9._-]{1,40})?$"#
        }
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    static func list(_ text: String, provider: ModelProvider) -> [String] {
        // Parse structured model fields only, never arbitrary strings in error messages or instructions.
        guard text.utf8.count <= 1_048_576 else { return [] }
        var found = Set<String>()
        func walk(_ value: Any) {
            if let rows = value as? [Any] { rows.forEach(walk) }
            if let row = value as? [String: Any] {
                for key in ["model", "id", "slug", "value", "name"] {
                    if let name = row[key] as? String, valid(name, provider: provider) { found.insert(name) }
                }
                for key in ["models", "supportedModels", "data", "result", "response"] {
                    if let next = row[key] {
                        if let names = next as? [String] {
                            names.filter { valid($0, provider: provider) }.forEach { found.insert($0) }
                        } else { walk(next) }
                    }
                }
            }
        }
        if let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) { walk(json) }
        else {
            for line in text.split(separator: "\n") {
                if let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) { walk(json) }
            }
        }
        return found.sorted()
    }

    // Optional release-note ingestion has no network implementation by default. Exact URLs only.
    static let officialPages: [String: ModelProvider] = [
        "https://code.claude.com/docs/en/changelog": .claude,
        "https://developers.openai.com/codex/changelog/": .codex
    ]
    static func releaseNotes(_ text: String, url: String) -> WatchedModels? {
        guard let provider = officialPages[url], text.utf8.count <= 1_048_576 else { return nil }
        let pattern = provider == .claude
            ? #"(?<![\w./-])claude-(?:opus|sonnet|haiku|fable)-[0-9]+(?:[.-][0-9]+)*(?:-[0-9]{8})?(?![\w/-]|\.[\w])"#
            : #"(?<![\w./-])(?:gpt-[0-9]+(?:\.[0-9]+)*(?:-[a-z][a-z0-9]*)*|o[0-9]+(?:-[a-z0-9]+)*)(?![\w/-]|\.[\w])"#
        let regex = try? NSRegularExpression(pattern: pattern)
        let names = regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        } ?? []
        return WatchedModels(provider: provider, models: Array(Set(names)).sorted(), source: url)
    }
}

protocol ModelCatalogReading: Sendable {
    func read() async -> [WatchedModels]
}

/// CLI control protocols list models without sending a user prompt or starting inference.
struct CLIModelCatalog: ModelCatalogReading {
    var discovery = ProviderDiscovery()
    var claudeResolver = ClaudeCLIResolver()
    func read() async -> [WatchedModels] {
        var result: [WatchedModels] = []
        if let cli = claudeResolver.resolveBundled() ?? claudeResolver.resolve() {
            let input = #"{"type":"control_request","request_id":"pulsar-models","request":{"subtype":"initialize"}}"# + "\n"
            let text = await ModelListProcess.read(cli, arguments: ["--print", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--setting-sources", "", "--settings", #"{"disableAllHooks":true}"#, "--no-session-persistence",
                "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#], input: input)
            result.append(.init(provider: .claude, models: ModelIdentifiers.list(text, provider: .claude), source: "Claude CLI initialize.models"))
        }
        if discovery.codexEnabled, let cli = discovery.binary("codex") {
            let input = """
            {"id":1,"method":"initialize","params":{"clientInfo":{"name":"pulsar-model-watch","version":"1"}}}
            {"method":"initialized"}
            {"id":2,"method":"model/list","params":{"includeHidden":false}}

            """
            let text = await ModelListProcess.read(cli, arguments: ["app-server"], input: input)
            result.append(.init(provider: .codex, models: ModelIdentifiers.list(text, provider: .codex), source: "Codex CLI model/list"))
        }
        for (provider, endpoint) in [(ModelProvider.ollama, "http://localhost:11434/api/tags"), (.lmstudio, "http://localhost:1234/v1/models")] {
            if let data = await discovery.http.get(URL(string: endpoint)!) {
                result.append(.init(provider: provider, models: ModelIdentifiers.list(String(decoding: data, as: UTF8.self), provider: provider), source: endpoint))
            }
        }
        return result
    }
}

private enum ModelListProcess {
    static func read(_ executable: URL, arguments: [String], input: String) async -> String {
        await Task.detached(priority: .utility) {
            let process = Process(), output = Pipe(), stdin = Pipe()
            process.executableURL = executable; process.arguments = arguments
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = stdin
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "CLAUDECODE"); process.environment = environment
            do { try process.run() } catch { return "" }
            // Keep stdin open until the bounded query ends; some CLIs exit before answering on EOF.
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            let pid = process.processIdentifier
            let terminate = DispatchWorkItem { if process.isRunning { process.terminate() } }
            let kill = DispatchWorkItem { if process.isRunning { Darwin.kill(pid, SIGKILL) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: terminate)
            DispatchQueue.global().asyncAfter(deadline: .now() + 7, execute: kill)
            var data = Data()
            while let chunk = try? output.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                if data.count < 1_048_576 { data.append(chunk.prefix(1_048_576 - data.count)) }
            }
            process.waitUntilExit(); terminate.cancel(); kill.cancel()
            try? stdin.fileHandleForWriting.close()
            return String(decoding: data, as: UTF8.self)
        }.value
    }
}

struct RoutingOutcome: Codable, Sendable {
    enum Result: String, Codable, Sendable { case pass, fail, rework }
    var at: Date
    var kind: RoutingTaskKind
    var model: String
    var outcome: Result
    var tests_passed: Bool?
    var gates_passed: Bool?
    var minutes: Double
    var tokens: Int?
    var session: String? = nil
    var good: Bool { outcome == .pass && tests_passed == true && gates_passed == true }
}

struct RoutingSuccess: Sendable {
    var kind: RoutingTaskKind
    var model: String
    var count: Int
    var passed: Int
    var good: Int
    var rate: Double { Double(passed) / Double(max(1, count)) }
}

enum RoutingLearning {
    static func append(_ outcome: RoutingOutcome, home: URL) throws {
        let url = home.appendingPathComponent(".claude/pulsar/routing-outcomes.jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              fchmod(fd, 0o600) == 0, flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { flock(fd, LOCK_UN) }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(outcome); data.append(0x0a)
        try handle.write(contentsOf: data); try handle.synchronize()
    }
    static func read(home: URL) -> [RoutingOutcome] {
        let path = home.appendingPathComponent(".claude/pulsar/routing-outcomes.jsonl")
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var sessions: [String: RoutingOutcome] = [:], anonymous: [RoutingOutcome] = []
        for line in text.split(separator: "\n") {
            guard let row = try? decoder.decode(RoutingOutcome.self, from: Data(line.utf8)),
                  row.minutes.isFinite, row.minutes >= 0, row.tokens.map({ $0 >= 0 }) ?? true else { continue }
            if let session = row.session { sessions[session] = row } else { anonymous.append(row) }
        }
        return anonymous + sessions.values
    }
    static func rates(_ rows: [RoutingOutcome], since: Date) -> [RoutingSuccess] {
        let groups = Dictionary(grouping: rows.filter { $0.at >= since }) { $0.kind.rawValue + "\n" + $0.model }
        return groups.values.compactMap { values in
            guard let first = values.first else { return nil }
            return RoutingSuccess(kind: first.kind, model: first.model, count: values.count,
                passed: values.filter { $0.outcome == .pass }.count, good: values.filter(\.good).count)
        }.sorted { ($0.kind.rawValue, $0.model) < ($1.kind.rawValue, $1.model) }
    }
}

struct RoutingFileChange: Codable, Sendable {
    var path: String
    var before: String?
    var after: String
    var diff: String {
        func lines(_ text: String) -> [String] {
            var rows = text.components(separatedBy: "\n")
            if rows.last == "" { rows.removeLast() }
            return rows
        }
        let old = lines(before ?? "")
        let new = lines(after)
        // A full-file unified hunk is deliberately simple and directly applicable by patch.
        return "--- \(before == nil ? "/dev/null" : path)\n+++ \(path)\n@@ -\(old.isEmpty ? 0 : 1),\(before == nil ? 0 : old.count) +1,\(new.count) @@\n"
            + (before == nil ? "" : old.map { "-" + $0 + "\n" }.joined()
                + (before!.hasSuffix("\n") || before!.isEmpty ? "" : "\\ No newline at end of file\n"))
            + new.map { "+" + $0 + "\n" }.joined()
            + (after.hasSuffix("\n") || after.isEmpty ? "" : "\\ No newline at end of file\n")
    }
}

struct RoutingProposal: Codable, Sendable, Identifiable {
    var id: String
    var at: Date
    var reason: String
    var evidence: [String]
    var changes: [RoutingFileChange]
    var testsPassed: Bool
    var diff: String { changes.map(\.diff).joined(separator: "\n") }
}

/// No fetched data is evaluated. Proposal generation and validation run in the app process.
struct RoutingReview: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    var trialGoodOutcomes = 5
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, trialGoodOutcomes: Int = 5) {
        self.home = home.resolvingSymlinksInPath(); self.trialGoodOutcomes = trialGoodOutcomes
    }
    var root: URL { home.appendingPathComponent(".claude/pulsar") }
    var managed: URL { root.appendingPathComponent("delegation") }
    var proposalURL: URL { root.appendingPathComponent("routing-proposal.json") }

    func loadProposal() -> RoutingProposal? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: proposalURL)).flatMap { try? decoder.decode(RoutingProposal.self, from: $0) }
    }
    func save(_ proposal: RoutingProposal) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(encoder.encode(proposal), to: proposalURL)
    }
    func dismiss() throws { if FileManager.default.fileExists(atPath: proposalURL.path) { try FileManager.default.removeItem(at: proposalURL) } }

    func makeProposal(policy original: RoutingPolicy, skill: String, catalogs: [WatchedModels],
                      outcomes: [RoutingOutcome], monthly: Bool, now: Date = Date()) throws -> RoutingProposal? {
        var policy = original, evidence: [String] = [], reasons: [String] = []
        for catalog in catalogs {
            let known = Set(policy.models.values.filter { $0.provider == catalog.provider }.map(\.model))
            let names = Set(catalog.models.filter { ModelIdentifiers.valid($0, provider: catalog.provider) })
            for name in names.subtracting(known).sorted() {
                let key = "watched-" + catalog.provider.rawValue + "-" + name
                policy.models[key] = .init(provider: catalog.provider, model: name, label: name, effort: "low", trial: true)
                let kinds: [RoutingTaskKind] = catalog.provider.isLocal ? [.summary] : [.summary, .lookup, .classify]
                for kind in kinds { policy.tasks[kind.rawValue]?.tiers.insert([key], at: 0) }
                reasons.append("Trial \(name) for low-risk tasks")
                evidence.append("\(catalog.source): offered \(name); absent from policy table; trial requires \(max(1, trialGoodOutcomes)) verified good outcomes before promotion.")
            }
            let missing = known.subtracting(names).filter { $0 != "*" }.sorted()
            if !names.isEmpty, !missing.isEmpty {
                reasons.append("Review models absent from the \(catalog.provider.rawValue) catalog")
                evidence.append("\(catalog.source): not listed: \(missing.joined(separator: ", ")). Existing routes retained; absence is not proof of retirement.")
            }
        }
        if monthly {
            let rates = RoutingLearning.rates(outcomes.filter { $0.at <= now }, since: now.addingTimeInterval(-31 * 86400))
            for rate in rates {
                evidence.append("Monthly \(rate.kind.rawValue)/\(rate.model): \(rate.passed)/\(rate.count) pass (\(Int(rate.rate * 100))%); \(rate.good) tests-and-gates verified.")
            }
            for key in policy.models.keys.sorted() {
                guard var model = policy.models[key], model.trial == true else { continue }
                let good = outcomes.filter { $0.at <= now && $0.model == model.model && $0.good }.count
                if good >= max(1, trialGoodOutcomes) {
                    model.trial = false; policy.models[key] = model
                    reasons.append("Promote \(model.model) after \(good) verified good outcomes")
                }
            }
            for kind in RoutingTaskKind.allCases {
                guard var rule = policy.tasks[kind.rawValue] else { continue }
                // Rank only within established equal-fit tiers; never infer cross-task fitness or outward fitness.
                for index in rule.tiers.indices {
                    let before = rule.tiers[index]
                    let scored = before.compactMap { key -> (String, Double)? in
                        guard let model = policy.models[key], model.trial != true,
                              let rate = rates.first(where: { $0.kind == kind && $0.model == model.model }), rate.count >= 5 else { return nil }
                        return (key, rate.rate)
                    }
                    if scored.count == before.count {
                        rule.tiers[index] = scored.sorted { $0.1 == $1.1 ? before.firstIndex(of: $0.0)! < before.firstIndex(of: $1.0)! : $0.1 > $1.1 }.map(\.0)
                    }
                    if rule.tiers[index] != before { reasons.append("Re-rank equal-fit \(kind.rawValue) tier using monthly success rates") }
                }
                // Applied evidence can revise fit between existing tiers for this exact kind.
                // Require every member of both tiers to have enough observations and a material gain.
                func score(_ tier: [String]) -> Double? {
                    let values = tier.compactMap { key -> Double? in
                        guard let model = policy.models[key], model.trial != true, model.explicitOnly != true,
                              let rate = rates.first(where: { $0.kind == kind && $0.model == model.model }), rate.count >= 5 else { return nil }
                        return rate.rate
                    }
                    return !values.isEmpty && values.count == tier.count ? values.reduce(0, +) / Double(values.count) : nil
                }
                for destination in rule.tiers.indices {
                    guard let current = score(rule.tiers[destination]) else { continue }
                    let better = rule.tiers.indices.filter { $0 > destination }.compactMap { index -> (Int, Double)? in
                        guard let value = score(rule.tiers[index]), value >= current + 0.20 else { return nil }
                        return (index, value)
                    }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }.first
                    if let better {
                        let tier = rule.tiers.remove(at: better.0); rule.tiers.insert(tier, at: destination)
                        reasons.append("Re-rank \(kind.rawValue): observed pass rate \(Int(better.1 * 100))% versus \(Int(current * 100))% with at least five observations per model")
                    }
                }
                policy.tasks[kind.rawValue] = rule
            }
            // Even if a tier has no equal fits, expose the monthly evidence for a human review.
            if !rates.isEmpty { reasons.append("Review monthly per-kind/model success rates; keep unproven fit boundaries") }
        }
        guard !reasons.isEmpty else { return nil }
        policy.version += 1
        try Self.validate(policy)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let policyText = String(decoding: try encoder.encode(policy), as: UTF8.self) + "\n"
        let reason = reasons.joined(separator: "; ")
        let table = "\n<!-- pulsar-routing-table -->\n## Reviewed routing models\n\n| Provider | Model | Status |\n|---|---|---|\n"
            + policy.models.keys.sorted().compactMap { key -> String? in
                guard let model = policy.models[key] else { return nil }
                return "| \(model.provider.rawValue) | \(model.model) | \(model.trial == true ? "trial: low risk only" : "approved") |"
            }.joined(separator: "\n")
            + "\n\n## Reviewed routing tiers\n\nThese reviewed tiers supersede the initial task table above. Trial restrictions and live-work boundaries always apply.\n\n| Task kind | Tiers, best first |\n|---|---|\n"
            + policy.tasks.keys.sorted().compactMap { kind -> String? in
                guard let rule = policy.tasks[kind] else { return nil }
                return "| \(kind) | " + rule.tiers.map { tier in tier.compactMap { policy.models[$0]?.label }.joined(separator: " / ") }.joined(separator: " → ") + " |"
            }.joined(separator: "\n") + "\n<!-- /pulsar-routing-table -->\n"
        let stamp = ISO8601DateFormatter().string(from: now)
        func revised(_ body: String) -> String {
            let stripped = body.replacingOccurrences(of: #"\n<!-- pulsar-routing-table -->[\s\S]*?<!-- /pulsar-routing-table -->\n"#, with: "", options: .regularExpression)
            var result = stripped + table
            if !result.contains("\n## Changelog\n") { result += "\n## Changelog\n" }
            return result.replacingOccurrences(of: "\n## Changelog\n", with: "\n## Changelog\n\n- \(stamp): \(reason). Evidence recorded in proposal.\n")
        }
        func change(_ url: URL, _ after: String) -> RoutingFileChange {
            .init(path: url.path, before: try? String(contentsOf: url, encoding: .utf8), after: after)
        }
        var changes = [change(managed.appendingPathComponent("policy.json"), policyText),
                       change(managed.appendingPathComponent("SKILL.md"), revised(skill))]
        let installed = home.appendingPathComponent(".claude/skills/orbit-delegation")
        if let existing = try? String(contentsOf: installed.appendingPathComponent("SKILL.md"), encoding: .utf8),
           existing.contains("name: orbit-delegation") {
            changes += [change(installed.appendingPathComponent("policy.json"), policyText),
                        change(installed.appendingPathComponent("SKILL.md"), revised(skill))]
        }
        let user = home.appendingPathComponent(".claude/skills/intelligent-delegation/SKILL.md")
        if let own = try? String(contentsOf: user, encoding: .utf8) { changes.append(change(user, revised(own))) }
        return RoutingProposal(id: UUID().uuidString, at: now, reason: reason, evidence: evidence,
            changes: changes, testsPassed: true)
    }

    /// The same checks gate both offering and applying a proposal, including hostile trial tiers.
    static func validate(_ policy: RoutingPolicy) throws {
        let health = ModelProvider.allCases.map { provider in
            ProviderHealth(id: provider, available: true, status: "routing self-test",
                models: Array(Set(policy.models.values.filter { $0.provider == provider && $0.model != "*" }.map(\.model))) + ["fixture-local"])
        }
        for kind in RoutingTaskKind.allCases {
            guard let rule = policy.tasks[kind.rawValue], !rule.tiers.isEmpty,
                  rule.tiers.flatMap({ $0 }).allSatisfy({ policy.models[$0] != nil }) else {
                throw RoutingPolicy.Failure.message("Routing self-test: incomplete task table.")
            }
            let route = try policy.resolve(kind: kind, providers: health)
            if policy.models.values.contains(where: { $0.model == route.model && $0.trial == true }), !RoutingPolicy.trialKinds.contains(kind) {
                throw RoutingPolicy.Failure.message("Routing self-test: trial escaped low-risk tasks.")
            }
            let outward = try policy.resolve(kind: kind, providers: health, outward: true)
            guard outward.provider == .claude, !policy.models.values.contains(where: { $0.model == outward.model && $0.trial == true }) else {
                throw RoutingPolicy.Failure.message("Routing self-test: outward boundary failed.")
            }
            let fallback = try policy.resolve(kind: kind, providers: [.init(id: .claude, available: true, status: "fixture")])
            guard fallback.provider == .claude else { throw RoutingPolicy.Failure.message("Claude fallback failed.") }
            for model in policy.models.values where model.trial == true {
                for outward in [true, false] where outward || !RoutingPolicy.trialKinds.contains(kind) {
                    if let selected = try? policy.resolve(kind: kind, providers: health, explicitModel: model.model, outward: outward), selected.model == model.model {
                        throw RoutingPolicy.Failure.message("Routing self-test: explicit trial escaped quarantine.")
                    }
                }
            }
        }
    }

    func apply(_ proposal: RoutingProposal) throws {
        // Stale previews must be rebuilt; never overwrite edits made after the card was offered.
        let allowed = Set([managed.appendingPathComponent("policy.json").path, managed.appendingPathComponent("SKILL.md").path,
            home.appendingPathComponent(".claude/skills/orbit-delegation/policy.json").path,
            home.appendingPathComponent(".claude/skills/orbit-delegation/SKILL.md").path,
            home.appendingPathComponent(".claude/skills/intelligent-delegation/SKILL.md").path])
        let required = Set([managed.appendingPathComponent("policy.json").path, managed.appendingPathComponent("SKILL.md").path])
        guard proposal.id.range(of: #"^[A-Za-z0-9-]{1,80}$"#, options: .regularExpression) != nil,
              required.isSubset(of: Set(proposal.changes.map(\.path))),
              Set(proposal.changes.map(\.path)).count == proposal.changes.count,
              proposal.testsPassed, !proposal.changes.isEmpty else { throw RoutingPolicy.Failure.message("Proposal did not pass routing tests.") }
        for change in proposal.changes {
            let target = URL(fileURLWithPath: change.path)
            guard allowed.contains(change.path), target.resolvingSymlinksInPath().path == target.standardizedFileURL.path,
                  change.before == (try? String(contentsOfFile: change.path, encoding: .utf8)) else {
                throw RoutingPolicy.Failure.message("Routing proposal is stale. Check models again to rebuild it.")
            }
            if change.path.hasSuffix("policy.json") {
                try Self.validate(JSONDecoder().decode(RoutingPolicy.self, from: Data(change.after.utf8)))
            }
        }
        // Each replacement is atomic. Back up every prior version before replacing any file, and roll back on error.
        for change in proposal.changes where change.before != nil {
            try write(Data(change.before!.utf8), to: URL(fileURLWithPath: change.path + ".backup-" + proposal.id))
        }
        var written: [RoutingFileChange] = []
        do {
            for change in proposal.changes {
                try write(Data(change.after.utf8), to: URL(fileURLWithPath: change.path)); written.append(change)
            }
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try write(encoder.encode(proposal), to: root.appendingPathComponent("routing-proposals/" + proposal.id + ".applied.json"))
        } catch {
            for change in written.reversed() {
                if let before = change.before { try? write(Data(before.utf8), to: URL(fileURLWithPath: change.path)) }
                else { try? FileManager.default.removeItem(atPath: change.path) }
            }
            throw error
        }
        try dismiss()
    }
    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
