import Foundation

protocol RoutingHTTPReading: Sendable {
    func get(_ url: URL) async -> Data?
}

private final class LoopbackOnlyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

struct LoopbackModelReader: RoutingHTTPReading {
    func get(_ url: URL) async -> Data? {
        guard url.scheme == "http", ["localhost", "127.0.0.1"].contains(url.host ?? ""),
              [11434, 1234].contains(url.port ?? 0) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1; config.timeoutIntervalForResource = 2
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: LoopbackOnlyDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576 else { return nil }
        return data
    }
}

protocol RoutingProviderDiscovering: Sendable {
    func discover(claude: ClaudeCLIStatus) async -> [ProviderHealth]
}

struct ProviderDiscovery: RoutingProviderDiscovering {
    var home = FileManager.default.homeDirectoryForCurrentUser
    /// The app's PATH plus the folders Codex installs into: a Finder-launched app only gets
    /// launchd's PATH, which holds none of them. Tests pass their own path.
    var path = CodexCLI.searchPath(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin")
    var runner: any ClaudeCLIRunning = ClaudeProcessRunner()
    var http: any RoutingHTTPReading = LoopbackModelReader()
    /// Explicit non-secret configuration; Pulsar never reads either tool's auth store.
    var codexEnabled = ProcessInfo.processInfo.environment["PULSAR_CODEX"] != "off"
    var ossModel = ProcessInfo.processInfo.environment["PULSAR_OSS_MODEL"]
    var ossProvider = ProcessInfo.processInfo.environment["PULSAR_OSS_PROVIDER"] ?? "ollama"

    func binary(_ name: String) -> URL? {
        path.split(separator: ":").filter { $0.hasPrefix("/") }.map {
            URL(fileURLWithPath: String($0)).appendingPathComponent(name)
        }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func discover(claude: ClaudeCLIStatus) async -> [ProviderHealth] {
        async let codex = codexHealth()
        async let ollama = localHealth(.ollama, endpoint: "http://localhost:11434/api/tags")
        async let studio = localHealth(.lmstudio, endpoint: "http://localhost:1234/v1/models")
        let c = ProviderHealth(id: .claude, available: claude.loggedIn,
            status: claude.loggedIn ? "Connected" + (claude.authMethod == "api_key" ? " · tool-configured API overflow" : "") : "Connect Claude Code",
            executable: claude.path?.path, connectCommand: claude.loginCommand)
        var result = await [c, codex, ollama, studio]
        if let model = ossModel, !model.isEmpty, let executable = binary("codex"),
           let local = result.first(where: { $0.id.rawValue == ossProvider }), local.available,
           local.models?.contains(model) == true {
            result.append(ProviderHealth(id: .codexOSS, available: true, status: "Configured · local", executable: executable.path, models: [model], localProvider: local.id))
        } else {
            result.append(ProviderHealth(id: .codexOSS, available: false, status: "Optional · set PULSAR_OSS_MODEL and PULSAR_OSS_PROVIDER"))
        }
        // An optional non-secret snapshot can be exported by a tool. Stale quotas never gate work.
        let usageURL = home.appendingPathComponent(".claude/pulsar/provider-usage.json")
        if let data = try? Data(contentsOf: usageURL), data.count <= 65_536 {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            if let usage = try? decoder.decode([ProviderHealth].self, from: data) {
                for i in result.indices {
                    if let snapshot = usage.first(where: { $0.id == result[i].id }),
                       Date().timeIntervalSince(snapshot.checkedAt) >= 0, Date().timeIntervalSince(snapshot.checkedAt) < 300 {
                        result[i].remaining = snapshot.remaining
                        result[i].modelRemaining = snapshot.modelRemaining
                    }
                }
            }
        }
        return result
    }

    func codexHealth() async -> ProviderHealth {
        guard codexEnabled, let executable = binary("codex") else { return ProviderHealth(id: .codex, available: false, status: codexEnabled ? "Not installed" : "Disabled") }
        let output = await runner.run(executable: executable, arguments: ["login", "status"], cwd: nil, timeout: 5)
        let status = output.output.lowercased()
        let connected = output.status == 0 && status.contains("logged in") && !status.contains("not logged in")
        // Never retain or display login output: it may contain account details.
        var health = ProviderHealth(id: .codex, available: connected,
            status: connected ? "Connected" : "Not connected", executable: executable.path,
            connectCommand: ClaudeCLIStatus.quote(executable.path) + " login")
        let cache = home.appendingPathComponent(".codex/models_cache.json")
        if FileManager.default.fileExists(atPath: cache.path) {
            struct Cache: Decodable { struct Entry: Decodable { var slug: String }; var models: [Entry] }
            health.models = (try? Data(contentsOf: cache)).flatMap { try? JSONDecoder().decode(Cache.self, from: $0).models.map(\.slug) } ?? []
        }
        health.remaining = codexUsageLeft()
        HealthUsageCache.shared.record(key: "Codex", at: Date(), text: health.status + " · Limit: " + (health.remaining.map { String(format: "%.0f%% remaining", $0 * 100) } ?? "unknown"))
        return health
    }

    /// Codex publishes rate limits in its session JSONL; this reads telemetry, never auth.json.
    func codexUsageLeft() -> Double? {
        let root = home.appendingPathComponent(".codex/sessions")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
        var newest: (URL, Date)?
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "jsonl", let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(date) < 300 else { continue }
            if date > (newest?.1 ?? .distantPast) { newest = (file, date) }
        }
        guard let file = newest?.0, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 262_144 ? end - 262_144 : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let payload = row["payload"] as? [String: Any], let limits = payload["rate_limits"] as? [String: Any] else { continue }
            let values = ["primary", "secondary"].compactMap { key -> Double? in
                guard let window = limits[key] as? [String: Any], let used = window["used_percent"] as? Double else { return nil }
                if let reset = window["resets_at"] as? Double, reset <= Date().timeIntervalSince1970 { return nil }
                return max(0, min(1, 1 - used / 100))
            }
            return values.min()
        }
        return nil
    }

    func localHealth(_ provider: ModelProvider, endpoint: String) async -> ProviderHealth {
        let data = await http.get(URL(string: endpoint)!)
        let json = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        let rows = json?[provider == .ollama ? "models" : "data"] as? [[String: Any]]
        let models = rows?.compactMap { $0[provider == .ollama ? "name" : "id"] as? String }.filter { !$0.isEmpty }.sorted()
        return ProviderHealth(id: provider, available: models?.isEmpty == false,
            status: models?.isEmpty == false ? "Ready · local" : "Offline or no models loaded", models: models,
            connectCommand: provider == .ollama ? "ollama serve" : "lms server start")
    }
}
