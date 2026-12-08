import Foundation

// Drone toolkits and connectors.
//
// A toolkit gives one drone a skill pack, an allow-list of engine tools and the
// connectors whose keys reach the engine. Connectors are the services the engine
// can call (Braze, Klaviyo, Segment and so on). Both are declared as data in
// claude-integration/toolkits/{toolkits,connectors}.json, so adding one needs no
// new Swift or UI code. See docs/toolkits.md.
//
// Secrets live only in the macOS Keychain. The app writes them, checks whether
// they exist and deletes them; it never reads a value back. toolkit-proxy.mjs
// reads them at engine launch and passes them in the engine's environment.

struct ConnectorField: Decodable, Equatable {
    let key: String
    let label: String
    let env: String
    let secret: Bool
    let required: Bool
}

struct ConnectorTest: Decodable, Equatable {
    let tool: String
}

struct Connector: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    let drones: [String]
    let fields: [ConnectorField]
    let test: ConnectorTest?

    func account(_ field: ConnectorField) -> String { "\(id).\(field.key)" }
}

struct DroneToolkit: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let drone: String
    let pack: String
    let server: String
    let connectors: [String]
    let tools: [String]
    let briefLine: String

    /// A toolkit with no tools is a skill pack only: it has no server to register.
    var hasServer: Bool { !tools.isEmpty }
}

struct ToolkitCatalog: Equatable {
    let toolkits: [DroneToolkit]
    let connectors: [Connector]
    let keychainService: String

    private struct ToolkitsFile: Decodable { let toolkits: [DroneToolkit] }
    private struct ConnectorsFile: Decodable { let keychainService: String; let connectors: [Connector] }

    static func load(from folder: URL) throws -> ToolkitCatalog {
        let decoder = JSONDecoder()
        let kits = try decoder.decode(ToolkitsFile.self, from: Data(contentsOf: folder.appendingPathComponent("toolkits.json")))
        let conns = try decoder.decode(ConnectorsFile.self, from: Data(contentsOf: folder.appendingPathComponent("connectors.json")))
        return ToolkitCatalog(toolkits: kits.toolkits, connectors: conns.connectors, keychainService: conns.keychainService)
    }

    /// The toolkits folder inside the app bundle's Claude payload.
    static var bundledFolder: URL? {
        let roots = [Bundle.main.resourceURL].compactMap { $0 }
            + [Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("Pulsar_Pulsar.bundle")].compactMap { $0 }
        for root in roots {
            for base in [root, root.appendingPathComponent("Contents/Resources")] {
                let folder = base.appendingPathComponent("claude-integration/toolkits", isDirectory: true)
                if FileManager.default.fileExists(atPath: folder.appendingPathComponent("toolkits.json").path) { return folder }
            }
        }
        return nil
    }

    static func bundled() -> ToolkitCatalog? {
        bundledFolder.flatMap { try? load(from: $0) }
    }

    func connectors(for toolkit: DroneToolkit) -> [Connector] {
        connectors.filter { toolkit.connectors.contains($0.id) }
    }
}

// MARK: - Secret store

/// Where connector values live. The live store is the macOS Keychain; tests use
/// an in-memory stand-in. There is deliberately no read method.
protocol ConnectorSecretStore {
    func contains(service: String, account: String) -> Bool
    func save(service: String, account: String, value: String) throws
    func remove(service: String, account: String) throws
}

enum ConnectorStoreError: LocalizedError, Equatable {
    case invalidValue(String)
    case keychain(String)

    var errorDescription: String? {
        switch self {
        case .invalidValue(let field): return "\(field) can't contain quotes, backslashes or line breaks."
        case .keychain(let detail): return "The Keychain refused the change: \(detail)"
        }
    }
}

/// The macOS Keychain, through /usr/bin/security. Items are created by
/// `security`, so toolkit-proxy.mjs can read them with the same tool at engine
/// launch without a Keychain prompt. Values go in on stdin (`security -i`),
/// never on a command line where other processes could see them.
struct KeychainSecretStore: ConnectorSecretStore {
    var securityPath = "/usr/bin/security"
    /// A keychain file to use instead of the default one (verification only).
    var keychain: String? = nil

    private var target: [String] { keychain.map { [$0] } ?? [] }

    func contains(service: String, account: String) -> Bool {
        run(["find-generic-password", "-s", service, "-a", account] + target, stdin: nil) == 0
    }

    func save(service: String, account: String, value: String) throws {
        guard !value.contains("\""), !value.contains("\\"), !value.contains("\n"), !value.contains("\r") else {
            throw ConnectorStoreError.invalidValue(account)
        }
        let suffix = keychain.map { " \"\($0)\"" } ?? ""
        let line = "add-generic-password -U -s \"\(service)\" -a \"\(account)\" -l \"\(service)\" -w \"\(value)\"\(suffix)\n"
        let status = run(["-i"], stdin: line)
        guard status == 0, contains(service: service, account: account) else {
            throw ConnectorStoreError.keychain("status \(status)")
        }
    }

    func remove(service: String, account: String) throws {
        guard contains(service: service, account: account) else { return }
        let status = run(["delete-generic-password", "-s", service, "-a", account] + target, stdin: nil)
        guard status == 0 else { throw ConnectorStoreError.keychain("status \(status)") }
    }

    /// Output is discarded: nothing `security` prints is ever logged or shown.
    private func run(_ args: [String], stdin: String?) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: securityPath)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let input = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : input
        do { try process.run() } catch { return 127 }
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

// MARK: - Settings rows

/// One row in Settings, Connectors. Built from the declaration plus whether each
/// field has a Keychain item; never holds a stored value.
struct ConnectorRow: Equatable, Identifiable {
    struct Field: Equatable {
        let key: String
        let label: String
        let secret: Bool
        let required: Bool
        let isSaved: Bool
    }
    let id: String
    let name: String
    let drones: [String]
    let fields: [Field]
    let testable: Bool

    var connected: Bool {
        let required = fields.filter(\.required)
        return required.isEmpty ? fields.contains(where: \.isSaved) : required.allSatisfy(\.isSaved)
    }
    var hasAnySaved: Bool { fields.contains(where: \.isSaved) }
}

struct ConnectorsModel {
    let catalog: ToolkitCatalog
    let store: ConnectorSecretStore

    func rows() -> [ConnectorRow] {
        catalog.connectors.map { connector in
            ConnectorRow(id: connector.id, name: connector.name, drones: connector.drones,
                         fields: connector.fields.map {
                             .init(key: $0.key, label: $0.label, secret: $0.secret, required: $0.required,
                                   isSaved: store.contains(service: catalog.keychainService, account: connector.account($0)))
                         },
                         testable: connector.test != nil)
        }
    }

    /// Save the non-empty values the user typed. Blank fields keep what is saved.
    func save(_ connectorID: String, values: [String: String]) throws {
        guard let connector = catalog.connectors.first(where: { $0.id == connectorID }) else { return }
        for field in connector.fields {
            let value = (values[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            try store.save(service: catalog.keychainService, account: connector.account(field), value: value)
        }
    }

    func remove(_ connectorID: String) throws {
        guard let connector = catalog.connectors.first(where: { $0.id == connectorID }) else { return }
        for field in connector.fields {
            try store.remove(service: catalog.keychainService, account: connector.account(field))
        }
    }
}

// MARK: - Registration with Claude Code and Codex

/// Runs a command and returns its exit status and output. Injected so tests
/// never start a real `claude` or `codex`.
protocol ToolkitCommandRunner {
    func run(_ executable: URL, _ args: [String], home: URL) -> (status: Int32, output: String)
}

struct ProcessToolkitRunner: ToolkitCommandRunner {
    func run(_ executable: URL, _ args: [String], home: URL) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        process.environment = env
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (127, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}

/// Registers each toolkit's engine with Claude Code (`claude mcp add --scope user`)
/// and, when Codex is installed, with Codex (`codex mcp add`). The registered
/// command is the app's bundled Node running toolkit-proxy.mjs; no key is ever
/// part of the registration, because the proxy reads them at launch.
struct ToolkitRegistrar {
    let catalog: ToolkitCatalog
    let node: URL
    let proxy: URL
    let home: URL
    let claude: URL?
    let codex: URL?
    var runner: ToolkitCommandRunner = ProcessToolkitRunner()

    /// The live registrar, or nil when this build carries no engine (a
    /// development build that skipped scripts/stage-mcp-engine.sh).
    static func live(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ToolkitRegistrar? {
        guard let folder = ToolkitCatalog.bundledFolder,
              let catalog = try? ToolkitCatalog.load(from: folder) else { return nil }
        let resources = folder.deletingLastPathComponent().deletingLastPathComponent()
        let node = resources.appendingPathComponent("engine/bin/node")
        guard FileManager.default.isExecutableFile(atPath: node.path) else { return nil }
        return ToolkitRegistrar(catalog: catalog, node: node,
                                proxy: folder.appendingPathComponent("toolkit-proxy.mjs"), home: home,
                                claude: ClaudeAddOns.claudeCLI(home: home), codex: codexCLI(home: home))
    }

    static func codexCLI(home: URL) -> URL? {
        var candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("codex") }
        candidates += [home.appendingPathComponent(".local/bin/codex"),
                       URL(fileURLWithPath: "/opt/homebrew/bin/codex"), URL(fileURLWithPath: "/usr/local/bin/codex"),
                       URL(fileURLWithPath: "/Applications/Codex.app/Contents/Resources/codex")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func launchArguments(for toolkit: DroneToolkit) -> [String] {
        [node.path, proxy.path, "--toolkit", toolkit.id]
    }

    /// Remove then add, so a moved app or a changed toolkit always ends with
    /// exactly one current entry. Returns one plain line per toolkit and client.
    /// Toolkits with no tools are skipped: they are skill packs only.
    @discardableResult
    func register() -> [String] {
        var lines: [String] = []
        for kit in catalog.toolkits where kit.hasServer {
            if let claude {
                _ = runner.run(claude, ["mcp", "remove", "--scope", "user", kit.server], home: home)
                let r = runner.run(claude, ["mcp", "add", "--scope", "user", kit.server, "--"] + launchArguments(for: kit), home: home)
                lines.append(r.status == 0 ? "\(kit.title) tools are ready in Claude Code." : "\(kit.title) tools could not be added to Claude Code.")
            }
            if let codex {
                _ = runner.run(codex, ["mcp", "remove", kit.server], home: home)
                let r = runner.run(codex, ["mcp", "add", kit.server, "--"] + launchArguments(for: kit), home: home)
                lines.append(r.status == 0 ? "\(kit.title) tools are ready in Codex." : "\(kit.title) tools could not be added to Codex.")
            }
        }
        return lines
    }

    func unregister() {
        for kit in catalog.toolkits where kit.hasServer {
            if let claude { _ = runner.run(claude, ["mcp", "remove", "--scope", "user", kit.server], home: home) }
            if let codex { _ = runner.run(codex, ["mcp", "remove", kit.server], home: home) }
        }
    }

    /// Run a connector's check through the engine. The engine reads the keys
    /// from the Keychain itself; this side only sees the redacted verdict.
    func probe(_ connector: Connector, toolkit: DroneToolkit) -> ConnectorProbeResult {
        let r = runner.run(node, [proxy.path, "--toolkit", toolkit.id, "--probe", connector.id], home: home)
        return ConnectorProbeResult.parse(r.output)
    }
}

struct ConnectorProbeResult: Equatable {
    let ok: Bool
    let status: String

    var message: String {
        switch status {
        case "ok": return "Connected."
        case "needs_setup": return "Missing a value. Add it and test again."
        case "auth_failed": return "The service rejected the key."
        case "permission_denied": return "The key works but lacks permission for this check."
        case "rate_limited": return "The service is rate limiting. Try again shortly."
        case "timeout": return "The check did not answer in time."
        default: return "The check did not give a clear answer."
        }
    }

    static func parse(_ output: String) -> ConnectorProbeResult {
        let line = output.split(separator: "\n").last(where: { $0.hasPrefix("{") }).map(String.init) ?? ""
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ConnectorProbeResult(ok: false, status: "unknown")
        }
        return ConnectorProbeResult(ok: object["ok"] as? Bool ?? false, status: object["status"] as? String ?? "unknown")
    }
}
