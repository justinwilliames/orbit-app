import Foundation
import Darwin

/// An account is only a CLI config directory. Pulsar owns names and selection metadata.
struct ClaudeAccount: Equatable, Sendable {
    let name: String
    static let `default` = ClaudeAccount("default")!
    init?(_ name: String) {
        guard name.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$", options: .regularExpression) != nil else { return nil }
        self.name = name
    }
    var label: String { name == "default" ? "Main" : name }
    func configDirectory(home: URL) -> URL? {
        name == "default" ? nil : home.appendingPathComponent("Library/Application Support/Pulsar/accounts/" + name)
    }
    func projects(home: URL) -> URL {
        (configDirectory(home: home) ?? home.appendingPathComponent(".claude")).appendingPathComponent("projects")
    }
    func environment(home: URL, source: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result = ChatEnvironment.clean(home: home, source: source)
        if let directory = configDirectory(home: home) { result["CLAUDE_CONFIG_DIR"] = directory.path }
        return result
    }
    func loginCommand(cli: URL, home: URL) -> String {
        (configDirectory(home: home).map { "CLAUDE_CONFIG_DIR=" + ClaudeCLIStatus.quote($0.path) + " " } ?? "") +
            ClaudeCLIStatus.quote(cli.path) + " auth login"
    }
}

struct ClaudeAccounts {
    var home = FileManager.default.homeDirectoryForCurrentUser
    struct State: Codable {
        var accounts: [String] = []
        var selected = "default"
        var orchestrator: String? = nil
        var mappings: [FolderAccountMapping] = []
        var overflow: [OverflowKind] = []
        var limitAction: LimitAction = .waitForReset
        enum CodingKeys: String, CodingKey { case accounts, selected, orchestrator, mappings, overflow, limitAction }
        init() {}
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            accounts = try values.decodeIfPresent([String].self, forKey: .accounts) ?? []
            selected = try values.decodeIfPresent(String.self, forKey: .selected) ?? "default"
            orchestrator = try values.decodeIfPresent(String.self, forKey: .orchestrator)
            mappings = try values.decodeIfPresent([FolderAccountMapping].self, forKey: .mappings) ?? []
            overflow = try values.decodeIfPresent([OverflowKind].self, forKey: .overflow) ?? []
            limitAction = try values.decodeIfPresent(LimitAction.self, forKey: .limitAction) ?? .waitForReset
        }
    }
    var file: URL { home.appendingPathComponent("Library/Application Support/Pulsar/workspace-account.json") }
    func load() throws -> State {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return State() }
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 65_536 else { throw POSIXError(.EPERM) }
        var state = try JSONDecoder().decode(State.self, from: handle.readToEnd() ?? Data())
        guard state.mappings.allSatisfy({ $0.prefix.hasPrefix("/") }) else { throw CocoaError(.fileReadCorruptFile) }
        state.mappings = state.mappings.map { FolderAccountMapping(prefix: Self.canonical($0.prefix, home: home), account: $0.account) }
        guard Set(state.accounts.map { $0.lowercased() }).count == state.accounts.count,
              ClaudeAccount(state.selected) != nil, state.accounts.allSatisfy({ $0 != "default" && ClaudeAccount($0) != nil }),
              state.selected == "default" || state.accounts.contains(state.selected) else { throw CocoaError(.fileReadCorruptFile) }
        let known = Set(["default"] + state.accounts)
        guard state.orchestrator.map({ known.contains($0) }) ?? true,
              state.mappings.allSatisfy({ known.contains($0.account) && $0.prefix.hasPrefix("/") }),
              Set(state.mappings.map(\.prefix)).count == state.mappings.count,
              Set(state.overflow).count == state.overflow.count else { throw CocoaError(.fileReadCorruptFile) }
        return state
    }
    func orchestrator() throws -> ClaudeAccount {
        let state = try load()
        return ClaudeAccount(state.orchestrator ?? state.selected)!
    }
    func assigned(to path: String) throws -> ClaudeAccount {
        let state = try load(), canonical = Self.canonical(path, home: home)
        let rule = state.mappings.filter { canonical == $0.prefix || canonical.hasPrefix($0.prefix == "/" ? "/" : $0.prefix + "/") }
            .max { $0.prefix.count < $1.prefix.count }
        return ClaudeAccount(rule?.account ?? state.selected)!
    }
    static func canonical(_ path: String, home: URL) -> String {
        let expanded = path == "~" ? home.path : path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))).path : path
        var ancestor = URL(fileURLWithPath: expanded).standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor.lastPathComponent); ancestor.deleteLastPathComponent()
        }
        // Darwin and Python must agree even when Foundation abbreviates /private/var to /var.
        let root = (try? ChatWorkspace.realPath(ancestor)) ?? ancestor.path
        return root + (missing.isEmpty ? "" : (root == "/" ? "" : "/") + missing.reversed().joined(separator: "/"))
    }
    func selected() throws -> ClaudeAccount { ClaudeAccount(try load().selected)! }
    private func ownedDirectory(_ directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              try ChatWorkspace.realPath(directory) == ChatWorkspace.realPath(home) + String(directory.path.dropFirst(home.path.count)) else { throw POSIXError(.EPERM) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    func prepare(_ account: ClaudeAccount) throws {
        guard let directory = account.configDirectory(home: home) else { return }
        try ownedDirectory(directory.deletingLastPathComponent())
        try ownedDirectory(directory)
    }
    private func save(_ state: State) throws {
        let before = try? load()
        try ownedDirectory(file.deletingLastPathComponent())
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let encoder = JSONEncoder()
        let previous = before.flatMap { try? encoder.encode($0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull()
        let next = (try? JSONSerialization.jsonObject(with: encoder.encode(state))) ?? NSNull()
        LocalEvents.shared.record("settings.change", surface: "settings", target: "workspace.account", props: ["before": previous, "after": next])
    }
    func add(_ name: String) throws -> ClaudeAccount {
        guard let account = ClaudeAccount(name), account != .default else { throw CocoaError(.fileWriteInvalidFileName) }
        var state = try load()
        guard !state.accounts.contains(where: { $0.lowercased() == name.lowercased() && $0 != name }) else { throw CocoaError(.fileWriteFileExists) }
        try prepare(account)
        if !state.accounts.contains(name) { state.accounts.append(name); try save(state) }
        return account
    }
    func select(_ account: ClaudeAccount) throws {
        var state = try load()
        guard account == .default || state.accounts.contains(account.name) else { throw CocoaError(.fileNoSuchFile) }
        try prepare(account)
        // Preserve the Orchestrator home when changing the worker default.
        if state.orchestrator == nil { state.orchestrator = state.selected }
        state.selected = account.name
        try save(state)
    }
    /// The one Settings choice: the CLI chat and new sessions both use this account.
    /// Folder-prefix rules still win for sessions started in a mapped folder.
    func setUsageAccount(_ account: ClaudeAccount) throws {
        var state = try load()
        guard account == .default || state.accounts.contains(account.name) else { throw CocoaError(.fileNoSuchFile) }
        try prepare(account)
        state.orchestrator = account.name
        state.selected = account.name
        try save(state)
    }
    /// A safe folder name for what the user typed: keeps letters, digits, _ and -,
    /// turns everything else into -, collapses runs, trims, caps at 64, starts with a letter or digit.
    static func folderName(for typed: String) -> String? {
        var result = "", lastDash = false
        for scalar in typed.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars {
            let keep = scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
            if keep && scalar != "-" { result.unicodeScalars.append(scalar); lastDash = false }
            else if !lastDash { result.append("-"); lastDash = true }
        }
        func trim(_ value: String) -> String {
            String(value.drop { !($0.isASCII && ($0.isLetter || $0.isNumber)) }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        result = trim(result)
        result = trim(String(result.prefix(64)))
        return ClaudeAccount(result)?.name
    }
    /// Case-insensitive: folder names must stay distinct on a case-insensitive disk.
    static func isTaken(_ folder: String, in state: State) -> Bool {
        (["default"] + state.accounts).contains { $0.lowercased() == folder.lowercased() }
    }
    func pinOrchestrator(_ account: ClaudeAccount) throws {
        var state = try load()
        guard account == .default || state.accounts.contains(account.name) else { throw CocoaError(.fileNoSuchFile) }
        try prepare(account); state.orchestrator = account.name; try save(state)
    }
    func map(_ path: String, to account: ClaudeAccount) throws {
        var state = try load()
        guard (path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")),
              account == .default || state.accounts.contains(account.name) else { throw CocoaError(.fileWriteInvalidFileName) }
        let prefix = Self.canonical(path, home: home)
        state.mappings.removeAll { $0.prefix == prefix }
        state.mappings.append(FolderAccountMapping(prefix: prefix, account: account.name))
        try save(state)
    }
    func unmap(_ prefix: String) throws {
        var state = try load(); state.mappings.removeAll { $0.prefix == prefix }; try save(state)
    }
    func configureOverflow(_ sources: [OverflowKind], action: LimitAction) throws {
        guard Set(sources).count == sources.count else { throw CocoaError(.fileWriteInvalidFileName) }
        var state = try load(); state.overflow = sources; state.limitAction = action; try save(state)
    }
    /// Call only after the user confirms folder deletion. The default CLI directory is never removable.
    func remove(_ account: ClaudeAccount, deleteFolder: Bool) throws {
        guard account != .default else { throw CocoaError(.fileWriteNoPermission) }
        var state = try load()
        guard state.accounts.contains(account.name) else { throw CocoaError(.fileNoSuchFile) }
        if deleteFolder, let folder = account.configDirectory(home: home), FileManager.default.fileExists(atPath: folder.path) {
            try prepare(account) // Reject links and directories outside Pulsar's account root.
            try FileManager.default.removeItem(at: folder)
        }
        state.accounts.removeAll { $0 == account.name }
        state.mappings.removeAll { $0.account == account.name }
        if state.orchestrator == nil { state.orchestrator = state.selected }
        if state.selected == account.name { state.selected = "default" }
        if state.orchestrator == account.name { state.orchestrator = "default" }
        try save(state)
    }
}

struct FolderAccountMapping: Codable, Equatable, Sendable {
    var prefix: String
    var account: String
}

extension ClaudeCLIStatus {
    var usesConfiguredAPI: Bool {
        ["api_key", "api-key", "apikey"].contains(authMethod?.lowercased() ?? "")
    }
}
