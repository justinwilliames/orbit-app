import XCTest
@testable import Pulsar

private struct FakeRoutingHTTP: RoutingHTTPReading {
    var responses: [String: Data] = [:]
    func get(_ url: URL) async -> Data? { responses[url.absoluteString] }
}

private struct FakeRoutingProviders: RoutingProviderDiscovering {
    var values: [ProviderHealth]
    func discover(claude: ClaudeCLIStatus) async -> [ProviderHealth] { values }
}

final class RoutingPolicyTests: XCTestCase {
    private func fixtureHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("routing-policy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        return home
    }

    /// Never read a developer's reviewed policy or live provider/account state.
    private func fixturePolicy() throws -> RoutingPolicy {
        try RoutingPolicy.bundled(home: fixtureHome())
    }

    private var claude: ProviderHealth { .init(id: .claude, available: true, status: "Connected") }
    private var full: [ProviderHealth] { [claude,
        .init(id: .codex, available: true, status: "Connected", models: ["gpt-6.1-sol", "gpt-6-astra", "gpt-6-luna"]),
        .init(id: .ollama, available: true, status: "Ready", models: ["local-code"]),
        .init(id: .lmstudio, available: true, status: "Ready", models: ["local-text"])] }

    func testEveryKindWithAllProvidersAndClaudeOnly() throws {
        let policy = try fixturePolicy()
        for kind in RoutingTaskKind.allCases {
            let route = try policy.resolve(kind: kind, providers: full)
            let expected: String
            switch kind {
            case .coding, .tests: expected = "gpt-6.1-sol"
            case .review: expected = "gpt-6-astra"
            case .summary: expected = "local-code"
            case .mechanical, .lint, .rename: expected = "claude-sonnet-5-5"
            case .lookup, .classify: expected = "claude-haiku-5-5"
            default: expected = "claude-opus-5-5"
            }
            XCTAssertEqual(route.model, expected, kind.rawValue)
            let fallback = try policy.resolve(kind: kind, providers: [claude])
            XCTAssertEqual(fallback.provider, .claude, kind.rawValue)
            XCTAssertNotEqual(fallback.model, "claude-fable-5-1")
            XCTAssertTrue(fallback.line.contains(": "))
            switch kind {
            case .coding, .tests, .mechanical, .lint, .rename, .summary: XCTAssertEqual(fallback.model, "claude-sonnet-5-5")
            case .lookup, .classify: XCTAssertEqual(fallback.model, "claude-haiku-5-5")
            default: XCTAssertEqual(fallback.model, "claude-opus-5-5")
            }
        }
    }

    func testFitBeatsQuotaAndExhaustionFallsBackWithoutLocalOrFable() throws {
        let policy = try fixturePolicy()
        var health = full
        health[0].remaining = 0.01; health[1].remaining = 1
        XCTAssertEqual(try policy.resolve(kind: .architecture, providers: health).provider, .claude)
        health[1].remaining = 0.01; health[0].remaining = 1
        XCTAssertEqual(try policy.resolve(kind: .coding, providers: health).provider, .codex)
        health[1].remaining = 0
        XCTAssertEqual(try policy.resolve(kind: .coding, providers: health).model, "claude-sonnet-5-5")
        health[0].modelRemaining = ["claude-opus-5-5": 0, "claude-fable-5-1": 1]
        XCTAssertEqual(try policy.resolve(kind: .architecture, providers: health).model, "claude-sonnet-5-5")
        health[0].remaining = 0
        XCTAssertThrowsError(try policy.resolve(kind: .outward, providers: health))
    }

    func testUsageBreaksOnlyEqualFitTiesAndUnknownIsUsable() throws {
        let policy = try fixturePolicy()
        var health = full
        health[0].remaining = 0.2; health[2].remaining = 0.1; health[3].remaining = 0.8
        XCTAssertEqual(try policy.resolve(kind: .summary, providers: health).provider, .lmstudio)
        health[2].remaining = nil
        XCTAssertEqual(try policy.resolve(kind: .summary, providers: health).provider, .ollama)
        var withOSS = health
        withOSS.append(.init(id: .codexOSS, available: true, status: "Configured", models: ["local-code"]))
        XCTAssertEqual(try policy.resolve(kind: .lint, providers: withOSS).provider, .codexOSS)
        health[2].available = false; health[3].available = false
        XCTAssertEqual(try policy.resolve(kind: .rename, providers: health).provider, .claude)
    }

    func testLocalNeverServesOutwardEvenUnderMislabelOrExhaustion() throws {
        let policy = try fixturePolicy()
        for kind in RoutingTaskKind.allCases {
            XCTAssertEqual(try policy.resolve(kind: kind, providers: full, outward: true).provider, .claude)
        }
        for kind in [RoutingTaskKind.outward, .browser, .messaging, .crm, .copy] {
            XCTAssertEqual(try policy.resolve(kind: kind, providers: full).provider, .claude)
            XCTAssertThrowsError(try policy.resolve(kind: kind, providers: Array(full.dropFirst())))
            XCTAssertThrowsError(try policy.resolve(kind: kind, providers: full, explicitModel: "gpt-6.1-sol"))
        }
    }

    func testFableRequiresExplicitRequestAndFallsBackWhenMeterEmpty() throws {
        let policy = try fixturePolicy()
        XCTAssertEqual(try policy.resolve(kind: .reasoning, providers: full, explicitModel: "fable").model, "claude-fable-5-1")
        var health = full; health[0].modelRemaining = ["claude-fable-5-1": 0]
        XCTAssertEqual(try policy.resolve(kind: .reasoning, providers: health, explicitModel: "fable").model, "claude-opus-5-5")
        for kind in RoutingTaskKind.allCases { XCTAssertFalse(try policy.resolve(kind: kind, providers: full).model.contains("fable")) }
    }

    func testSixQuestionTriageAndFreshLargeWindow() throws {
        let policy = try fixturePolicy()
        XCTAssertFalse(DelegationTriage().delegate)
        for triage in [DelegationTriage(independentUnits: 2), .init(expectedContextFraction: 0.31),
                       .init(needsFreshWindow: true), .init(parallelUnits: 2), .init(requiredReadTokens: 150_001),
                       .init(needsOpusReasoning: false)] { XCTAssertTrue(triage.delegate) }
        let triage = DelegationTriage(requiredReadTokens: 280_000)
        let route = try policy.resolve(kind: .review, triage: triage, providers: full)
        XCTAssertTrue(route.largeContext); XCTAssertEqual(route.label, "Opus 1M")
        XCTAssertThrowsError(try policy.resolve(kind: .coding, triage: triage, providers: full, explicitModel: "gpt-6.1-sol"))
        XCTAssertEqual(try policy.resolve(kind: .coding, triage: .init(requiredReadTokens: 280_000, irreducibleReadSurface: false), providers: full).provider, .codex)
    }

    func testClaudeOnlyDiscoveryUsesFakeProvidersNoNetworkNoCodexBinary() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let discovery = ProviderDiscovery(home: home, path: "", http: FakeRoutingHTTP(), ossModel: nil)
        let health = await discovery.discover(claude: ClaudeCLIStatus(loggedIn: true))
        XCTAssertEqual(health.filter(\.available).map(\.id), [.claude])
        let policy = try fixturePolicy()
        for kind in RoutingTaskKind.allCases { XCTAssertEqual(try policy.resolve(kind: kind, providers: health).provider, .claude) }
    }

    func testLocalDiscoveryAndNonSecretCodexUsageTelemetry() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex/sessions/day/session.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"payload\":{\"rate_limits\":{\"primary\":{\"used_percent\":75},\"secondary\":{\"used_percent\":20}}}}\n".utf8).write(to: file)
        let http = FakeRoutingHTTP(responses: [
            "http://localhost:11434/api/tags": Data("{\"models\":[{\"name\":\"local-code\"}]}".utf8),
            "http://localhost:1234/v1/models": Data("{\"data\":[{\"id\":\"local-text\"}]}".utf8)])
        let discovery = ProviderDiscovery(home: home, path: "", http: http, ossModel: nil)
        let health = await discovery.discover(claude: ClaudeCLIStatus(loggedIn: true))
        XCTAssertEqual(health.first { $0.id == .ollama }?.models, ["local-code"])
        XCTAssertEqual(health.first { $0.id == .lmstudio }?.models, ["local-text"])
        XCTAssertEqual(discovery.codexUsageLeft(), 0.25)
        // Malformed telemetry is unknown; it must never manufacture exhaustion.
        try Data("{}\n".utf8).write(to: file)
        XCTAssertNil(discovery.codexUsageLeft())
    }
    func testSwiftAndOfflinePolicyAgreeForEveryKind() async throws {
        let home = try fixtureHome()
        let policy = try RoutingPolicy.bundled(home: home)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let encoder = JSONEncoder()
        var cases: [[String: Any]] = []
        var expected: [ModelRoute] = []
        for providers in [[claude], full] {
            let health = try JSONSerialization.jsonObject(with: encoder.encode(providers))
            for kind in RoutingTaskKind.allCases {
                cases.append(["kind": kind.rawValue, "providers": health])
                expected.append(try policy.resolve(kind: kind, providers: providers))
            }
        }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: input) }
        try JSONSerialization.data(withJSONObject: cases).write(to: input)
        let script = """
        import importlib.util,json,sys
        spec=importlib.util.spec_from_file_location('routing',sys.argv[1])
        m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
        print(json.dumps([m.resolve(c['kind'],c['providers']) for c in json.load(open(sys.argv[2]))]))
        """
        // Preserve Darwin's TMPDIR/developer-tool environment: /usr/bin/python3
        // otherwise writes a confstr warning to stderr, merged into the JSON stream.
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        let result = await ClaudeProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: ["-B", "-c", script, repo.appendingPathComponent("scripts/pulsar-routing.py").path, input.path], cwd: nil, timeout: 10,
            environment: environment)
        XCTAssertEqual(result.status, 0, result.output)
        let actual = try JSONDecoder().decode([ModelRoute].self, from: Data(result.output.utf8))
        XCTAssertEqual(actual, expected)
    }

    @MainActor
    func testSettingsRefreshUsesInjectedHealthAndNoLoginAction() async {
        let health = full
        let store = RoutingProviders(discovery: RoutingFixtureProviders(values: health))
        await store.refresh(claude: ClaudeCLIStatus(loggedIn: true))
        XCTAssertEqual(store.providers, health)
        XCTAssertFalse(store.checking)
        XCTAssertNil(store.error)
    }

}


private struct RoutingStatusRunner: ClaudeCLIRunning {
    var output: String
    func run(executable: URL, arguments: [String], cwd: URL?, timeout: TimeInterval, environment: [String: String]) async -> ClaudeCLIOutput {
        ClaudeCLIOutput(status: 0, output: output)
    }
    func start(executable: URL, arguments: [String], cwd: URL, log: URL, environment: [String: String]) async -> ClaudeCLIOutput {
        ClaudeCLIOutput(status: 1, output: "Unexpected launch")
    }
}

extension RoutingPolicyTests {
    func testCodexHealthChecksLoginAndEntitlementWithoutRetainingAccountOutput() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let executable = home.appendingPathComponent("bin/codex")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let cache = home.appendingPathComponent(".codex/models_cache.json")
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"models\":[{\"slug\":\"gpt-6-astra\"}]}".utf8).write(to: cache)
        var discovery = ProviderDiscovery(home: home, path: executable.deletingLastPathComponent().path,
            runner: RoutingStatusRunner(output: "Logged in using tool-managed subscription: private-account-marker"), http: FakeRoutingHTTP(), codexEnabled: true, ossModel: nil)
        let connected = await discovery.codexHealth()
        XCTAssertTrue(connected.available)
        XCTAssertEqual(connected.models, ["gpt-6-astra"])
        XCTAssertEqual(connected.status, "Connected")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(connected), as: UTF8.self).contains("private-account-marker"))
        XCTAssertEqual(connected.connectCommand, ClaudeCLIStatus.quote(executable.path) + " login")
        discovery.runner = RoutingStatusRunner(output: "Not logged in")
        let disconnected = await discovery.codexHealth()
        XCTAssertFalse(disconnected.available)
        discovery.runner = RoutingStatusRunner(output: "Logged in")
        try Data("malformed".utf8).write(to: cache)
        let malformed = await discovery.codexHealth()
        XCTAssertEqual(malformed.models, [])
        XCTAssertEqual(try fixturePolicy().resolve(kind: .coding, providers: [claude, malformed]).provider, .claude)
    }
}


extension RoutingPolicyTests {
    func testOverflowAdaptersExecuteFitRoutesAndRejectOutwardWork() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
        try FileManager.default.createDirectory(at: worker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: worker)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let source = RoutedOverflowSource(kind: .codex, home: home,
            discovery: FakeRoutingProviders(values: full), runner: RoutingStatusRunner(output: "Scoped coding completed"))
        var work = OverflowWork(prompt: "Fix pagination", cwd: home, account: .default, taskKind: .coding)
        let available = await source.availability(for: work)
        XCTAssertTrue(available.available)
        XCTAssertTrue(available.reason.contains("Sol"))
        let completed = await source.run(work)
        XCTAssertTrue(completed.succeeded)
        XCTAssertEqual(completed.source, .codex)
        XCTAssertEqual(completed.output, "Scoped coding completed")
        work.outward = true
        let outward = await source.availability(for: work)
        XCTAssertFalse(outward.available)
        let local = RoutedOverflowSource(kind: .local, home: home,
            discovery: FakeRoutingProviders(values: full), runner: RoutingStatusRunner(output: "Summary"))
        work.outward = false; work.taskKind = .summary
        let localAvailable = await local.availability(for: work)
        XCTAssertTrue(localAvailable.available)
        work.outward = true
        let localOutward = await local.availability(for: work)
        XCTAssertFalse(localOutward.available)
    }
}
