import Foundation
import Darwin

/// Makes an account folder share the user's own Claude setup and session history.
/// Only individual symlinks are created inside Pulsar's account folders. The main
/// config directory is never edited, moved or deleted; the single exception is the
/// uniquely named probe file the history self-check writes and removes again.
struct AccountFolderSetup {
    struct Report: Equatable, Sendable {
        var account: String
        var added: [String] = []
        var alreadyPresent: [String] = []
        var conflicts: [String] = []
        var removed: [String] = []
        var probe: String?
        var error: String?

        /// Short "What changed" lines for Settings.
        var lines: [String] {
            var result: [String] = []
            if !added.isEmpty { result.append("Shared: " + added.joined(separator: ", ")) }
            if !alreadyPresent.isEmpty { result.append("Already shared: " + alreadyPresent.joined(separator: ", ")) }
            if !conflicts.isEmpty { result.append("Left as is (the account has its own): " + conflicts.joined(separator: ", ")) }
            if !removed.isEmpty { result.append("Removed links: " + removed.joined(separator: ", ")) }
            if let error { result.append(error) }
            if result.isEmpty { result.append("Nothing to share yet.") }
            return result
        }
    }

    enum SetupError: LocalizedError, Equatable {
        case history(account: String, reason: String)
        var errorDescription: String? {
            switch self {
            case let .history(account, reason): return "Couldn’t share session history with \(account): \(reason)"
            }
        }
    }

    /// Entries shared from the main config directory, only where they exist there.
    static let sharedEntries = ["settings.json", "CLAUDE.md", "skills", "agents", "commands", "plugins",
                                "hooks", "personas", "output-styles", "keybindings.json"]
    /// Sign-in and per-account state stay with each account. Never linked.
    static let privateEntries: Set<String> = [".credentials.json", "credentials.json", ".claude.json", "statsig", "todos",
                                              "sessions", "shell-snapshots", "history", "history.jsonl"]
    static let historyEntry = "projects"

    let home: URL
    let environment: [String: String]

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.home = home
        self.environment = environment
    }

    var accountsRoot: URL { home.appendingPathComponent("Library/Application Support/Pulsar/accounts", isDirectory: true) }
    var manifestFile: URL { home.appendingPathComponent("Library/Application Support/Pulsar/account-links.json") }

    /// CLAUDE_CONFIG_DIR when set and not one of Pulsar's own account folders, else <home>/.claude.
    var mainDirectory: URL {
        if var value = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespaces), !value.isEmpty {
            if value == "~" { value = home.path } else if value.hasPrefix("~/") { value = home.appendingPathComponent(String(value.dropFirst(2))).path }
            let candidate = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
            if value.hasPrefix("/"), !Self.isAccountFolder(candidate.path, root: accountsRoot.path) { return candidate }
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }

    private static func isAccountFolder(_ path: String, root: String) -> Bool {
        let value = path.hasSuffix("/") ? path : path + "/"
        return value.hasPrefix(root + "/") || value.contains("/Application Support/Pulsar/accounts/")
    }

    // MARK: Set up

    func setUp(account: ClaudeAccount) throws -> Report {
        guard let folder = account.configDirectory(home: home) else { return Report(account: account.label) }
        try ClaudeAccounts(home: home).prepare(account)
        let main = mainDirectory
        var report = Report(account: account.label)
        var manifest = loadManifest()
        defer { try? saveManifest(manifest) }
        for name in Self.sharedEntries + [Self.historyEntry] where !Self.privateEntries.contains(name) {
            let source = main.appendingPathComponent(name), link = folder.appendingPathComponent(name)
            guard exists(source.path) else { continue }
            switch entry(at: link.path, expecting: source.path) {
            case .missing:
                try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: source.path)
                manifest.links.removeAll { $0.path == link.path }
                manifest.links.append(Link(path: link.path, target: source.path))
                report.added.append(name)
            case .ours:
                report.alreadyPresent.append(name)
            case .other:
                report.conflicts.append(name)
            }
        }
        let history = folder.appendingPathComponent(Self.historyEntry)
        if report.added.contains(Self.historyEntry) || report.alreadyPresent.contains(Self.historyEntry) {
            do { report.probe = try probe(account: account, link: history, main: main.appendingPathComponent(Self.historyEntry)) }
            catch let error as SetupError { report.error = error.localizedDescription; try? saveManifest(manifest); throw error }
        }
        return report
    }

    /// Cheap and idempotent: runs for every account Pulsar knows. Failures land in each report.
    func setUpAll() -> [Report] {
        let names = (try? ClaudeAccounts(home: home).load().accounts) ?? []
        return names.compactMap(ClaudeAccount.init).map { account in
            do { return try setUp(account: account) }
            catch { return Report(account: account.label, error: error.localizedDescription) }
        }
    }

    /// Removes only links recorded in the manifest that are still symlinks to the recorded target.
    func undoAll() -> Report {
        var manifest = loadManifest(), report = Report(account: "All accounts")
        var kept: [Link] = []
        for link in manifest.links {
            switch entry(at: link.path, expecting: link.target) {
            case .ours:
                do { try FileManager.default.removeItem(atPath: link.path); report.removed.append(Self.display(link.path)) }
                catch { kept.append(link); report.conflicts.append(Self.display(link.path)) }
            case .other:
                report.conflicts.append(Self.display(link.path))
            case .missing:
                break
            }
        }
        manifest.links = kept
        try? saveManifest(manifest)
        return report
    }

    // MARK: History self-check

    private func probe(account: ClaudeAccount, link: URL, main: URL) throws -> String {
        func fail(_ reason: String) -> SetupError { .history(account: account.label, reason: reason) }
        let name = ".orbit-probe-" + UUID().uuidString.lowercased()
        let written = link.appendingPathComponent(name), read = main.appendingPathComponent(name)
        let payload = Data(("orbit history probe " + name).utf8)
        do { try payload.write(to: written, options: .withoutOverwriting) }
        catch { throw fail("the probe file could not be written (\(error.localizedDescription))") }
        defer { try? FileManager.default.removeItem(at: read) }
        guard let back = try? Data(contentsOf: read), back == payload else {
            throw fail("the probe file did not appear in the main projects folder")
        }
        var info = stat()
        guard lstat(link.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else {
            throw fail("the account’s projects entry is no longer a link")
        }
        try? FileManager.default.removeItem(at: read)
        guard !FileManager.default.fileExists(atPath: read.path) else { throw fail("the probe file could not be removed") }
        return "Probe self-check \(account.label): wrote \(name) through \(account.label)/projects, read back \(back.count) bytes from the main projects folder, projects is a symlink, probe removed"
    }

    // MARK: Entries

    private enum Entry { case missing, ours, other }

    private func entry(at path: String, expecting target: String) -> Entry {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        guard info.st_mode & S_IFMT == S_IFLNK,
              let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return .other }
        return destination == target ? .ours : .other
    }

    private func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    private static func display(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.suffix(2).joined(separator: "/")
    }

    // MARK: Manifest

    struct Link: Codable, Equatable, Sendable {
        var path: String
        var target: String
    }
    struct Manifest: Codable, Equatable, Sendable {
        var links: [Link] = []
    }

    func loadManifest() -> Manifest {
        guard let data = try? Data(contentsOf: manifestFile),
              let value = try? JSONDecoder().decode(Manifest.self, from: data) else { return Manifest() }
        // Only paths inside Pulsar's account folders are ever acted on.
        return Manifest(links: value.links.filter { $0.path.hasPrefix(accountsRoot.path + "/") && !$0.path.contains("/../") })
    }

    private func saveManifest(_ manifest: Manifest) throws {
        try FileManager.default.createDirectory(at: manifestFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestFile.path)
    }
}
