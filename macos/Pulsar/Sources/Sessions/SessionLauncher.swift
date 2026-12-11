import Foundation
import CryptoKit
import Darwin
import Combine

struct SessionLaunchRequest: Codable, Sendable {
    var id: String
    var title: String
    var brief: String?
    var briefPath: String?
    var cwd: String
    var worktree: Bool
    var model: String?
    var requested_by: String
    var mission: String? = nil
    var parent: String? = nil
    var permissionMode: String? = nil
    var account: String? = nil
    var taskKind: RoutingTaskKind? = nil
    var triage: DelegationTriage? = nil
    var outward: Bool? = nil
}

struct SessionLaunchResult: Codable, Equatable, Sendable {
    enum Status: String, Codable { case launching, started, completed, queued, queued_cap, queued_guard, needs_login, rejected, failed }
    struct Open: Codable, Equatable, Sendable { var attach: String; var desktop: String }
    var status: Status
    var sessionId: String?
    var route: String? = nil
    var pid: Int32?
    var reason: String?
    var open: Open?
    var account: String? = nil
    var output: String? = nil
    var modelRoute: ModelRoute? = nil
}

struct SessionLaunchQueueEntry: Identifiable, Sendable {
    var request: SessionLaunchRequest
    var result: SessionLaunchResult
    var parentTitle: String? = nil
    var id: String { request.id }
    var needsApproval: Bool { result.status == .queued }
    var parentLabel: String { parentTitle ?? request.parent ?? request.requested_by }
    var firstLine: String { (request.brief ?? "").split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? "" }
}

struct LaunchedSession: Codable, Sendable {
    var requestId: String
    var sessionId: String
    var title: String
    var startedAt: Date
    var ended = false
    var confirmed = true
    var mission: String? = nil
    var parent: String? = nil
    var account: String? = nil
    var modelRoute: ModelRoute? = nil
    var pid: Int32? = nil
    var permissionMode: String? = nil
}

/// Serial, durable request consumption. The result is the acknowledgement; requests are never deleted.
actor SessionLauncher {
    static let allowedModels: Set<String> = {
        let table = (try? RoutingPolicy.bundled())?.models.values.map(\.model).filter { $0 != "*" } ?? []
        return Set(table).union(["sonnet", "opus", "haiku", "fable", "sonnet[1m]", "opus[1m]"])
    }()
    private let providers: (any RoutingProviderDiscovering)?
    private let home: URL
    private let cli: ClaudeCLI
    private let overflowRouter: OverflowRouter
    private let fileUID: uid_t
    private let started: @Sendable (LaunchedSession) async -> Void
    private let standingApproval: (@Sendable () async -> Bool)?
    private let connectionChanged: @Sendable (ClaudeCLIStatus) async -> Void
    private var processing = false
    private(set) var lastError: String?
    var directory: URL { home.appendingPathComponent(".claude/pulsar/session-requests") }
    private var registryURL: URL { directory.appendingPathComponent("launches.json") }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, cli: ClaudeCLI = ClaudeCLI(), fileUID: uid_t = getuid(),
         overflowRouter: OverflowRouter? = nil, providers: (any RoutingProviderDiscovering)? = nil, standingApproval: (@Sendable () async -> Bool)? = nil,
         started: @escaping @Sendable (LaunchedSession) async -> Void = { _ in },
         connectionChanged: @escaping @Sendable (ClaudeCLIStatus) async -> Void = { _ in }) {
        self.home = home.resolvingSymlinksInPath(); self.cli = cli; self.fileUID = fileUID
        self.overflowRouter = overflowRouter ?? OverflowRouter(cli: cli)
        self.providers = providers
        self.standingApproval = standingApproval
        self.started = started; self.connectionChanged = connectionChanged
    }

    private struct OverflowFinished: Error { var completion: OverflowCompletion }
    private struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }
    private func insideHome(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        return path == home.path || path.hasPrefix(home.path + "/")
    }
    func prepare() throws {
        guard insideHome(directory) else { throw Invalid("Request directory must be inside your home.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR else {
            throw Invalid("Request directory must be a directory owned by the current user.")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    /// Open without following links and validate the opened inode, avoiding check/read races.
    private func secureRead(_ url: URL, limit: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Invalid("Cannot read request or brief (links are not accepted).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Invalid("Only regular files are accepted.") }
        guard info.st_uid == fileUID else { throw Invalid("File must be owned by the current user.") }
        guard info.st_mode & 0o7777 & ~mode_t(0o644) == 0 else { throw Invalid("File mode must be at most 0644 (no executable or writable group/other bits).") }
        guard info.st_size <= limit else { throw Invalid("File is too large (limit \(limit) bytes).") }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Invalid("File is too large.") }
        return data
    }
    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        // Secure the inode before publishing it: the shell consumer validates mode
        // on every read and can observe a write/chmod gap in an atomic Data write.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".launch-" + UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try encoder.encode(value).write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw Invalid("Cannot publish launch acknowledgement.") }
    }
    private func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? secureRead(url, limit: 4_194_304) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }
    /// stop() can finish while a background launch is awaiting the CLI. Keep its ended flags.
    private func persistLaunches(_ records: [LaunchedSession]) throws -> [LaunchedSession] {
        var merged = records
        if FileManager.default.fileExists(atPath: registryURL.path) {
            guard let saved = read([LaunchedSession].self, at: registryURL) else { throw Invalid("Cannot read launch history.") }
            let ended = Set(saved.filter(\.ended).map(\.sessionId))
            for index in merged.indices where ended.contains(merged[index].sessionId) { merged[index].ended = true }
        }
        try write(merged, to: registryURL)
        return merged
    }

    private struct Audit: Encodable {
        var mission: String?; var parent: String?
        var event: String; var id: String; var who: String; var title: String
        var briefHash: String; var briefPreview: String; var time: Date
        var outcome: SessionLaunchResult?
    }
    private func log(event: String, id: String, request: SessionLaunchRequest?, brief: String, result: SessionLaunchResult?, now: Date) throws {
        LocalEvents.shared.record("spawn." + event, surface: "launcher", target: id, props: ["status": result?.status.rawValue ?? "requested", "session_id": result?.sessionId ?? "", "route": result?.route ?? "", "parent": request?.parent ?? ""])
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(Audit(mission: request?.mission, parent: request?.parent, event: event, id: id, who: request?.requested_by ?? "unknown",
            title: request.map { SessionTitle.plain($0.title) } ?? "Invalid request",
            briefHash: SHA256.hash(data: Data(brief.utf8)).map { String(format: "%02x", $0) }.joined(),
            briefPreview: String(brief.prefix(200)), time: now, outcome: result))
        data.append(10)
        let fd = Darwin.open(directory.appendingPathComponent("log.jsonl").path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Invalid("Cannot open the session audit log.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { throw Invalid("Invalid audit log owner or type.") }
        guard fchmod(fd, 0o600) == 0 else { throw Invalid("Cannot secure audit log.") }
        try handle.write(contentsOf: data); try handle.synchronize()
        let actions = home.appendingPathComponent(".claude/pulsar/actions.log")
        let actionFD = Darwin.open(actions.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard actionFD >= 0 else { throw Invalid("Cannot open actions.log.") }
        let actionHandle = FileHandle(fileDescriptor: actionFD, closeOnDealloc: true)
        defer { try? actionHandle.close() }
        var actionInfo = stat()
        guard fstat(actionFD, &actionInfo) == 0, actionInfo.st_uid == getuid(), actionInfo.st_mode & S_IFMT == S_IFREG,
              fchmod(actionFD, 0o600) == 0 else { throw Invalid("Invalid actions.log owner or type.") }
        try actionHandle.write(contentsOf: data)
        try actionHandle.synchronize()
    }
    static func safeID(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$"#, options: .regularExpression) != nil
    }
    private func validate(_ request: SessionLaunchRequest, filename: String) throws -> String {
        guard Self.safeID(request.id), request.id == filename else { throw Invalid("Request id must match its filename.") }
        guard request.title.count <= 80, SessionTitle.isMeaningful(request.title) else { throw Invalid("Use a plain descriptive title of at most 80 characters.") }
        guard !request.requested_by.isEmpty, request.requested_by.count <= 200 else { throw Invalid("requested_by is required (at most 200 characters).") }
        for link in [request.mission, request.parent].compactMap({ $0 }) {
            guard Self.safeID(link) else { throw Invalid("Mission and parent must be safe identifiers.") }
        }
        let cwd = URL(fileURLWithPath: request.cwd).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard request.cwd.hasPrefix("/"), insideHome(cwd), FileManager.default.fileExists(atPath: cwd.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Invalid("cwd must be an existing directory inside your home.")
        }
        guard ["default", "acceptEdits", "plan"].contains(request.permissionMode ?? "default") else {
            throw Invalid("Permission mode must be default, acceptEdits or plan. Bypass permissions are not supported.")
        }
        let currentModels = Set((try? RoutingPolicy.bundled(home: home))?.models.values.map(\.model) ?? [])
        if let model = request.model, !Self.allowedModels.union(currentModels).contains(model) { throw Invalid("Model is not in the allowed list.") }
        guard (request.brief == nil) != (request.briefPath == nil) else { throw Invalid("Supply exactly one of brief or briefPath.") }
        let brief: String
        if let path = request.briefPath {
            let url = URL(fileURLWithPath: path)
            guard path.hasPrefix("/"), insideHome(url) else { throw Invalid("briefPath must be inside your home.") }
            let data = try secureRead(url, limit: 20_480)
            guard let text = String(data: data, encoding: .utf8) else { throw Invalid("Brief must be UTF-8.") }
            brief = text
        } else { brief = request.brief ?? "" }
        guard !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, brief.utf8.count <= 20_480 else { throw Invalid("Brief must be nonempty and at most 20 KB.") }
        return brief
    }
    static func arguments(request: SessionLaunchRequest, sessionID: String, allowedTools: [String] = [], effort: String? = nil) -> [String] {
        var args = ["-p", "Reply with exactly: READY", "--output-format", "json", "--name", SessionTitle.plain(request.title)] + permissionArguments(request: request, allowedTools: allowedTools) + ["--session-id", sessionID]
        if request.worktree {
            let slug = SessionTitle.plain(request.title).lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: "-")
            args += ["-w", String(slug.prefix(48)) + "-" + sessionID.prefix(8)]
        }
        if let effort { args += ["--effort", effort] }
        if let model = request.model { args += ["--model", model] }
        return args
    }
    /// Claude Code's own default mode unless the user opted in to acceptEdits in Settings.
    /// A request may ask for acceptEdits, but without the opt-in it starts in default mode.
    static func effectivePermissionMode(_ requested: String?, allowAcceptEdits: Bool) -> String {
        guard let requested else { return "default" }
        if requested == "acceptEdits" && !allowAcceptEdits { return "default" }
        return requested
    }
    static func permissionArguments(request: SessionLaunchRequest, allowedTools: [String]) -> [String] {
        // validate() rejects unsupported modes before either CLI invocation.
        ["--permission-mode", request.permissionMode ?? "default"] + (allowedTools.isEmpty ? [] : ["--allowedTools"] + allowedTools)
    }
    private func projectAllowedTools(cwd: URL) throws -> [String] {
        let file = cwd.appendingPathComponent(".claude/pulsar-allow.json")
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw Invalid("Cannot inspect pulsar-allow.json.")
        }
        struct Allowlist: Decodable { var allowedTools: [String] }
        let rules = try JSONDecoder().decode(Allowlist.self, from: secureRead(file, limit: 65_536)).allowedTools
        guard rules.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.hasPrefix("-") && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) }) else {
            throw Invalid("pulsar-allow.json must contain nonempty tool rules.")
        }
        return rules
    }
    static func printedID(_ output: String) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              let id = json["session_id"] as? String, UUID(uuidString: id) != nil else { return nil }
        return id.lowercased()
    }
    static let headlessReason = "Desktop handoff disabled: Claude deep links activate the app; resumed headlessly to preserve focus."
    /// A manual hint only, never run by Pulsar: opening in the desktop app brings it to the front.
    /// Links into the Claude app go through SessionLink (the explicit exit), never from here.
    static func desktopCommand(_ id: String) -> String { "claude --desktop --resume \(id)" }
    private func transcriptURL(_ id: String, account: ClaudeAccount) -> URL? {
        let root = account.projects(home: home)
        let projects = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return projects.map { $0.appendingPathComponent(id + ".jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// A brief can hit its limit after the READY seed succeeded. Inspect only a finished child's bounded log tail.
    private func finishedLimit(_ record: LaunchedSession, previous: SessionLaunchResult?, requestURL: URL,
                               resultURL: URL, now: Date) async throws -> SessionLaunchResult? {
        guard record.confirmed, !record.ended, previous?.status == .started, let pid = previous?.pid, pid > 0,
              Darwin.kill(pid, 0) != 0, errno == ESRCH else { return nil }
        let fd = Darwin.open(directory.appendingPathComponent(record.requestId + ".cli.log").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == fileUID else { return nil }
        try handle.seek(toOffset: UInt64(max(0, info.st_size - 65_536)))
        let text = String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        let limited = text.split(separator: "\n").contains { line in
            if let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                return ClaudeUsageLimit.isLimit(json)
            }
            return ClaudeUsageLimit.isLimit(String(line))
        }
        guard limited, let request = read(SessionLaunchRequest.self, at: requestURL) else { return nil }
        let brief = try validate(request, filename: record.requestId)
        let policy = try ClaudeAccounts(home: home).load()
        guard let account = ClaudeAccount(record.account ?? request.account ?? "default"),
              account == .default || policy.accounts.contains(account.name) else { return nil }
        var result = SessionLaunchResult(status: .failed, sessionId: record.sessionId,
            reason: "Usage limit reached for Claude account \(account.label). Waiting for reset.", account: account.name)
        // Claim before awaiting a provider, so a crash cannot replay the overflow task.
        try write(result, to: resultURL)
        try log(event: "usage_limit", id: record.requestId, request: request, brief: brief, result: result, now: now)
        if let completion = await overflowRouter.use(.init(prompt: brief, cwd: URL(fileURLWithPath: request.cwd), account: account, taskKind: request.taskKind ?? .reasoning, triage: request.triage ?? .init(), outward: request.outward == true, permissionMode: request.permissionMode ?? "default"),
            order: policy.overflow, action: policy.limitAction) {
            result = SessionLaunchResult(status: completion.succeeded ? .completed : .failed,
                route: completion.source.rawValue, reason: "Overflow: " + completion.source.label, account: account.name, output: completion.output)
        }
        try log(event: "outcome", id: record.requestId, request: request, brief: brief, result: result, now: now)
        return result
    }

    /// A queued request can be approved once in Missions without enabling automatic starts.
    func processPending(enabled: Bool = true, hourlyCap: Int = 5, retryLogin: Bool = false, now: Date? = nil, approvedRequestID: String? = nil,
                        allowAcceptEdits: Bool = false) async {
        guard !processing else { return }; processing = true
        defer { processing = false }
        do {
            try prepare()
            // Shared with pulsar-spawn's offline consumer. Never start the same request twice.
            let lockFD = Darwin.open(directory.appendingPathComponent(".consumer.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else { throw Invalid("Cannot open queue lock.") }
            defer { Darwin.close(lockFD) }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { return }
            defer { flock(lockFD, LOCK_UN) }
            let approvalsURL = directory.appendingPathComponent(".approvals.json")
            var approvals = read([String].self, at: approvalsURL) ?? []
            if let approvedRequestID, Self.safeID(approvedRequestID), !approvals.contains(approvedRequestID) {
                approvals.append(approvedRequestID)
                try write(approvals, to: approvalsURL)
            }
            var launches: [LaunchedSession] = []
            if FileManager.default.fileExists(atPath: registryURL.path) {
                guard let saved = read([LaunchedSession].self, at: registryURL) else { throw Invalid("Cannot read launch history. Repair launches.json before starting sessions.") }
                launches = saved
            }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".result.json") && !$0.lastPathComponent.hasSuffix(".cli.log.exit.json") && $0.lastPathComponent != "launches.json" && !$0.lastPathComponent.hasPrefix(".") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            let fixedTime = now
            for file in files {
                let now = fixedTime ?? Date()
                let id = String(file.lastPathComponent.dropLast(5))
                let resultURL = directory.appendingPathComponent(id + ".result.json")
                let previous = read(SessionLaunchResult.self, at: resultURL)
                if FileManager.default.fileExists(atPath: resultURL.path), previous == nil {
                    throw Invalid("Cannot read acknowledgement for \(id). Repair its result file before starting sessions.")
                }
                if let record = launches.first(where: { $0.requestId == id }) {
                    if let result = try await finishedLimit(record, previous: previous, requestURL: file, resultURL: resultURL, now: now) {
                        if let index = launches.firstIndex(where: { $0.requestId == id }) { launches[index].ended = true }
                        launches = try persistLaunches(launches)
                        try write(result, to: resultURL)
                        continue
                    }
                    if previous == nil || previous?.status == .launching {
                        let recovered = record.confirmed
                            ? SessionLaunchResult(status: .started, sessionId: record.sessionId, route: record.modelRoute?.provider == .claude || record.modelRoute == nil ? "headless" : record.modelRoute?.provider.rawValue,
                                pid: record.pid, reason: record.modelRoute?.line ?? Self.headlessReason,
                                open: record.modelRoute == nil || record.modelRoute?.provider == .claude
                                    ? .init(attach: "claude attach \(record.sessionId)", desktop: Self.desktopCommand(record.sessionId)) : nil,
                                account: record.account, modelRoute: record.modelRoute)
                            : SessionLaunchResult(status: .failed, sessionId: record.sessionId, reason: "Launch interrupted. Check Claude before submitting a new request.")
                        try write(recovered, to: resultURL)
                    }
                    continue
                }
                if let previous, previous.status != .queued && previous.status != .queued_cap && previous.status != .queued_guard && !(previous.status == .needs_login && retryLogin) { continue }
                var request: SessionLaunchRequest?, brief = ""
                var attemptedLaunch = false
                do {
                    let data = try secureRead(file, limit: 262_144)
                    var validated = try JSONDecoder().decode(SessionLaunchRequest.self, from: data)
                    let accountName = try validated.account ?? ClaudeAccounts(home: home).assigned(to: validated.cwd).name
                    let accountState = try ClaudeAccounts(home: home).load()
                    guard let account = ClaudeAccount(accountName), account == .default || accountState.accounts.contains(accountName) else {
                        throw Invalid("Account removed or invalid. Assign the workspace in Settings and submit a new request.")
                    }
                    try ClaudeAccounts(home: home).prepare(account)
                    // Pin even a legacy/manual request before it waits for approval or login.
                    validated.account = account.name
                    var environment = account.environment(home: home)
                    environment["PULSAR_SPAWN_INTERNAL"] = "1"
                    if let parent = validated.parent { environment["PULSAR_PARENT_SESSION_ID"] = parent }
                    request = validated
                    brief = validated.brief ?? ""
                    brief = try validate(validated, filename: id)
                    // Pin the effective mode in the stored request, so approval, audit and resume all see it.
                    validated.permissionMode = Self.effectivePermissionMode(validated.permissionMode, allowAcceptEdits: allowAcceptEdits)
                    // Snapshot legacy briefPath requests now: the model receives text, never a sandbox-external path.
                    validated.brief = brief
                    validated.briefPath = nil
                    try write(validated, to: file)
                    if validated.mission == "new" { validated.mission = id }
                    request = validated
                    validated.cwd = URL(fileURLWithPath: validated.cwd).resolvingSymlinksInPath().path
                    if previous == nil { try log(event: "request", id: id, request: request, brief: brief, result: nil, now: now) }
                    let result: SessionLaunchResult
                    let atCap = launches.filter { now.timeIntervalSince($0.startedAt) < 3600 }.count >= max(1, hourlyCap)
                    if atCap {
                        result = SessionLaunchResult(status: .queued_cap, reason: "Rolling-hour cap reached. Orbit will retry automatically.")
                    } else {
                        let auth = await cli.status(account: account, now: now)
                        if account == (try ClaudeAccounts(home: home).orchestrator()) { await connectionChanged(auth) }
                        if !auth.loggedIn || auth.path == nil {
                            result = SessionLaunchResult(status: .needs_login, reason: auth.reason ?? "Connect Claude Code in Settings.")
                        } else {
                            guard let executable = cli.resolver.resolveBundled() ?? auth.path else { throw Invalid("Connect Claude Code before starting sessions.") }
                            let policy = try RoutingPolicy.bundled(home: home)
                            let health = await providers?.discover(claude: auth) ?? [ProviderHealth(id: .claude,
                                available: true, status: "Connected", executable: executable.path)]
                            let selected = try policy.resolve(kind: validated.taskKind ?? .reasoning,
                                triage: validated.triage ?? .init(), providers: health,
                                explicitModel: validated.model, outward: validated.outward == true)
                            let explicit = validated.model
                            validated.model = selected.model
                            // Preserve supported aliases on explicit Claude requests.
                            if selected.provider == .claude, let explicit,
                               let alias = policy.models[explicit.replacingOccurrences(of: "[1m]", with: "")], alias.model == selected.model {
                                validated.model = explicit
                            }
                            let workingDirectory = URL(fileURLWithPath: validated.cwd).resolvingSymlinksInPath()
                            var isDirectory: ObjCBool = false
                            guard insideHome(workingDirectory), FileManager.default.fileExists(atPath: workingDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                                throw Invalid("cwd changed or moved outside your home before launch.")
                            }
                            let allowedTools = try projectAllowedTools(cwd: workingDirectory)
                            if selected.provider != .claude {
                                let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
                                guard FileManager.default.isExecutableFile(atPath: worker.path) else { throw Invalid("Run Orbit Setup to install the model worker.") }
                            }
                            let stillAutomatic = await standingApproval?() ?? enabled
                            guard approvals.contains(id) || stillAutomatic else {
                                let waiting = SessionLaunchResult(status: .queued, reason: "Waiting for approval in Needs you.")
                                if previous != waiting {
                                    try log(event: "outcome", id: id, request: request, brief: brief, result: waiting, now: now)
                                    try write(waiting, to: resultURL)
                                }
                                continue
                            }
                            let sessionID = UUID().uuidString.lowercased()
                            // Persist an intent BEFORE spawning. A crash cannot cause the same request to start twice.
                            let intent = SessionLaunchResult(status: .launching, sessionId: sessionID,
                                reason: "Launch interrupted. Check Claude before submitting a new request.")
                            try write(intent, to: resultURL)
                            try log(event: "launch_intent", id: id, request: request, brief: brief, result: intent, now: now)
                            let record = LaunchedSession(requestId: id, sessionId: sessionID, title: SessionTitle.plain(validated.title), startedAt: fixedTime ?? Date(), confirmed: false,
                                mission: validated.mission == "new" ? id : validated.mission, parent: validated.parent, account: account.name, modelRoute: selected, permissionMode: validated.permissionMode ?? "default")
                            launches.append(record); launches = try persistLaunches(launches)
                            attemptedLaunch = true
                            if selected.provider != .claude {
                                let worker = home.appendingPathComponent(".claude/skills/pulsar/scripts/pulsar-worker.py")
                                guard FileManager.default.isExecutableFile(atPath: worker.path) else { throw Invalid("Run Orbit Setup to install the model worker.") }
                                let briefURL = directory.appendingPathComponent(id + ".brief.txt")
                                try Data(brief.utf8).write(to: briefURL, options: .atomic)
                                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: briefURL.path)
                                var args = ["--provider", selected.provider.rawValue, "--model", selected.model,
                                    "--effort", selected.effort, "--brief-file", briefURL.path,
                                    "--permission-mode", validated.permissionMode ?? "default", "--name", validated.title,
                                    "--cwd", workingDirectory.path, "--id", sessionID, "--home", home.path,
                                    "--kind", validated.outward == true ? "outward" : (validated.taskKind ?? .reasoning).rawValue]
                                if validated.worktree { args.append("--worktree") }
                                if let local = health.first(where: { $0.id == selected.provider })?.localProvider {
                                    args += ["--local-provider", local.rawValue]
                                }
                                if let executable = health.first(where: { $0.id == selected.provider })?.executable {
                                    args += ["--executable", executable]
                                }
                                let delivery = await cli.runner.start(executable: worker, arguments: args, cwd: workingDirectory,
                                    log: directory.appendingPathComponent(id + ".cli.log"), environment: environment)
                                guard delivery.status == 0 else { throw Invalid("Model worker failed to start. Check its CLI log.") }
                                launches[launches.count - 1].confirmed = true
                                launches[launches.count - 1].pid = delivery.pid
                                launches = try persistLaunches(launches)
                                let result = SessionLaunchResult(status: .started, sessionId: sessionID, route: selected.provider.rawValue,
                                    pid: delivery.pid, reason: selected.line, account: account.name, modelRoute: selected)
                                try log(event: "outcome", id: id, request: request, brief: brief, result: result, now: now)
                                try write(result, to: resultURL)
                                await started(launches.last!)
                                continue
                            }
                            let output = await cli.runner.run(executable: executable, arguments: Self.arguments(request: validated, sessionID: sessionID, allowedTools: allowedTools, effort: explicit == nil ? selected.effort : nil) + PermissionBridge.arguments(session: sessionID, name: validated.title, cwd: workingDirectory, home: home),
                                cwd: workingDirectory, timeout: 60, environment: environment)
                            if ClaudeUsageLimit.isLimit(output.output) {
                                let policy = try ClaudeAccounts(home: home).load()
                                if let completion = await overflowRouter.use(OverflowWork(prompt: brief, cwd: workingDirectory, account: account, taskKind: validated.taskKind ?? .reasoning, triage: validated.triage ?? .init(), outward: validated.outward == true, permissionMode: validated.permissionMode ?? "default"),
                                    order: policy.overflow, action: policy.limitAction) {
                                    throw OverflowFinished(completion: completion)
                                }
                                throw Invalid("Usage limit reached for Claude account \(account.label). Waiting for reset.")
                            }
                            guard output.status == 0, let captured = Self.printedID(output.output) else {
                                throw Invalid("READY seed failed or did not return a JSON session_id. Check Claude before retrying.")
                            }
                            launches[launches.count - 1].sessionId = captured
                            launches = try persistLaunches(launches)
                            let deadline = Date().addingTimeInterval(5)
                            while transcriptURL(captured, account: account) == nil, Date() < deadline {
                                try await SafeSleep.sleep(.milliseconds(100))
                            }
                            guard let transcript = transcriptURL(captured, account: account) else { throw Invalid("No transcript after READY seed. Check Claude before retrying.") }
                            // Claude's installed open-url handler calls show()/focus() even
                            // for the Claude app's resume link. Neither it nor a
                            // PTY --desktop handoff meets the no-focus-change contract.
                            let desktopRoot = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
                            let desktopFiles = FileManager.default.enumerator(at: desktopRoot, includingPropertiesForKeys: nil)
                            while let file = desktopFiles?.nextObject() as? URL {
                                guard file.lastPathComponent != "local_" + captured + ".json" else {
                                    throw Invalid("Desktop already owns this session. Deliver the brief there; headless resume was skipped.")
                                }
                            }
                            // Worktree creation happens in the seed. Resume in its recorded cwd.
                            var resumeDirectory = workingDirectory
                            let source = try FileHandle(forReadingFrom: transcript)
                            let prefix = try source.read(upToCount: 262_144) ?? Data()
                            try source.close()
                            for line in String(decoding: prefix, as: UTF8.self).split(separator: "\n") {
                                if let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                                   let cwd = row["cwd"] as? String {
                                    let recorded = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
                                    var directory: ObjCBool = false
                                    guard cwd.hasPrefix("/"), insideHome(recorded),
                                          FileManager.default.fileExists(atPath: recorded.path, isDirectory: &directory), directory.boolValue else {
                                        throw Invalid("Seed transcript cwd must be an existing directory inside your home.")
                                    }
                                    resumeDirectory = recorded
                                    break
                                }
                            }
                            var resume = ["-p", "--resume", captured] + Self.permissionArguments(request: validated, allowedTools: allowedTools)
                                + PermissionBridge.arguments(session: captured, name: validated.title, cwd: resumeDirectory, home: home)
                            if explicit == nil { resume += ["--effort", selected.effort] }
                            if let model = validated.model { resume += ["--model", model] }
                            let delivery = await cli.runner.startRouted(executable: executable,
                                arguments: resume + ["--", brief], cwd: resumeDirectory,
                                log: directory.appendingPathComponent(id + ".cli.log"), home: home,
                                kind: validated.outward == true ? .outward : (validated.taskKind ?? .reasoning), route: selected, session: captured, environment: environment)
                            if delivery.status != 0 {
                                let logData = try? secureRead(directory.appendingPathComponent(id + ".cli.log"), limit: 1_048_576)
                                if ClaudeUsageLimit.isLimit(delivery.output + String(decoding: logData ?? Data(), as: UTF8.self)) {
                                    let policy = try ClaudeAccounts(home: home).load()
                                    if let completion = await overflowRouter.use(.init(prompt: brief, cwd: resumeDirectory, account: account, taskKind: validated.taskKind ?? .reasoning, triage: validated.triage ?? .init(), outward: validated.outward == true, permissionMode: validated.permissionMode ?? "default"),
                                        order: policy.overflow, action: policy.limitAction) { throw OverflowFinished(completion: completion) }
                                    throw Invalid("Usage limit reached for Claude account \(account.label). Waiting for reset.")
                                }
                            }
                            guard delivery.status == 0 else { throw Invalid("Headless resume failed (exit \(delivery.status)). Check Claude before retrying.") }
                            launches[launches.count - 1].confirmed = true
                            launches[launches.count - 1].pid = delivery.pid
                            launches = try persistLaunches(launches)
                            result = SessionLaunchResult(status: .started, sessionId: captured, route: "headless", pid: delivery.pid,
                                reason: Self.headlessReason,
                                open: .init(attach: "claude attach \(captured)", desktop: Self.desktopCommand(captured)), account: account.name, modelRoute: selected)
                            await started(launches.last!)
                        }
                    }
                    if previous != result {
                        try log(event: "outcome", id: id, request: request, brief: brief, result: result, now: now)
                        try write(result, to: resultURL)
                    }
                } catch let overflow as OverflowFinished {
                    // Close the unused seed intent; overflow is a separate execution, never a subscription rotation.
                    if let index = launches.firstIndex(where: { $0.requestId == id }) { launches[index].ended = true }
                    launches = try persistLaunches(launches)
                    let completion = overflow.completion
                    let result = SessionLaunchResult(status: completion.succeeded ? .completed : .failed,
                        route: completion.source.rawValue, reason: "Overflow: " + completion.source.label,
                        account: request?.account, output: completion.output)
                    try log(event: "outcome", id: id, request: request, brief: brief, result: result, now: now)
                    try write(result, to: resultURL)
                } catch {
                    if attemptedLaunch, let record = launches.first(where: { $0.requestId == id }), let route = record.modelRoute {
                        try? RoutingLearning.append(RoutingOutcome(at: Date(), kind: request?.outward == true ? .outward : (request?.taskKind ?? .reasoning),
                            model: route.model, outcome: .fail, minutes: max(0, Date().timeIntervalSince(record.startedAt) / 60), session: record.sessionId), home: home)
                    }
                    let result = SessionLaunchResult(status: attemptedLaunch ? .failed : .queued_guard,
                        sessionId: launches.first { $0.requestId == id }?.sessionId, reason: error.localizedDescription, account: request?.account)
                    if previous == nil { try log(event: "request", id: id, request: request, brief: brief, result: nil, now: now) }
                    if previous != result {
                        try log(event: "outcome", id: id, request: request, brief: brief, result: result, now: now)
                        try write(result, to: resultURL)
                    }
                }
            }
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    func queueEntries() -> [SessionLaunchQueueEntry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".result.json") && !$0.lastPathComponent.hasSuffix(".cli.log.exit.json") && $0.lastPathComponent != "launches.json" && !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { file in
                let id = file.deletingPathExtension().lastPathComponent
                guard let result = read(SessionLaunchResult.self, at: directory.appendingPathComponent(id + ".result.json")),
                      [.queued, .queued_cap, .queued_guard, .needs_login].contains(result.status),
                      let request = read(SessionLaunchRequest.self, at: file) else { return nil }
                return SessionLaunchQueueEntry(request: request, result: result)
            }.sorted { $0.id < $1.id }
    }

    func queuedRequests() -> [SessionLaunchRequest] { queueEntries().map(\.request) }

    func startedNotices(now: Date = Date()) -> [LaunchedSession] {
        (read([LaunchedSession].self, at: registryURL) ?? []).filter {
            $0.confirmed && now.timeIntervalSince($0.startedAt) < 86_400
        }.sorted { $0.startedAt > $1.startedAt }
    }

    func stop(sessionID: String) async -> String? {
        guard UUID(uuidString: sessionID) != nil else { return "Invalid CLI session id." }
        if let record = read([LaunchedSession].self, at: registryURL)?.first(where: { $0.sessionId == sessionID }),
           let route = record.modelRoute, route.provider != .claude {
            guard !record.ended, let pid = record.pid, pid > 1 else { return "Worker is already stopped or has no process handle." }
            let identity = await cli.runner.run(executable: URL(fileURLWithPath: "/bin/ps"),
                arguments: ["-p", String(pid), "-o", "command="], cwd: nil, timeout: 5)
            guard identity.status == 0, identity.output.contains("pulsar-worker.py"),
                  identity.output.contains("--id " + sessionID) else { return "Worker has exited; its process handle is no longer valid." }
            let output = await cli.runner.run(executable: URL(fileURLWithPath: "/bin/kill"), arguments: ["-TERM", String(pid)], cwd: nil, timeout: 5)
            guard output.status == 0 else { return "Worker has exited or could not be stopped." }
            var records = read([LaunchedSession].self, at: registryURL) ?? []
            if let i = records.firstIndex(where: { $0.sessionId == sessionID }) { records[i].ended = true; try? write(records, to: registryURL) }
            return nil
        }
        var records = read([LaunchedSession].self, at: registryURL) ?? []
        guard let account = ClaudeAccount(records.first(where: { $0.sessionId == sessionID })?.account ?? "default") else { return "Invalid Claude account." }
        guard let state = try? ClaudeAccounts(home: home).load(), account == .default || state.accounts.contains(account.name) else {
            return "Owning account removed; check Settings."
        }
        let status = await cli.status(account: account)
        if account == (try? ClaudeAccounts(home: home).orchestrator()) { await connectionChanged(status) }
        guard status.loggedIn, let path = status.path else { return status.reason ?? "Connect Claude Code." }
        let output = await cli.runner.run(executable: path, arguments: ["stop", sessionID], cwd: nil, timeout: 15,
            environment: account.environment(home: home))
        guard output.status == 0 else { return "Claude could not stop this session. Check again." }
        if let index = records.firstIndex(where: { $0.sessionId == sessionID }) { records[index].ended = true; try? write(records, to: registryURL) }
        return nil
    }
}

@MainActor
final class SessionLauncherService: ObservableObject {
    static let shared = SessionLauncherService()
    @Published private(set) var error: String?
    @Published private(set) var queued: [SessionLaunchRequest] = []
    @Published private(set) var entries: [SessionLaunchQueueEntry] = []
    @Published private(set) var notices: [LaunchedSession] = []
    static let approvalSetting = "sessionLauncher.askBeforeStarting"
    /// Opt-in, off by default: let started sessions use acceptEdits when a request asks for it.
    static let acceptEditsSetting = "sessionLauncher.allowAcceptEdits"
    /// Asking is the default. Sessions start without a click only after the user turns asking off.
    static func automaticStarts(defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: approvalSetting) as? Bool) == false
    }
    static func allowAcceptEdits(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: acceptEditsSetting)
    }
    let launcher: SessionLauncher
    private var task: Task<Void, Never>?
    private let snapshotMode: Bool
    init(snapshotMode: Bool = UISnapshotMode.enabled, snapshotHome: URL = UISnapshotMode.isolatedHome) {
        self.snapshotMode = snapshotMode
        let home = snapshotMode ? snapshotHome : FileManager.default.homeDirectoryForCurrentUser
        launcher = SessionLauncher(home: home, providers: ProviderDiscovery(home: home), standingApproval: {
            await MainActor.run { SessionLauncherService.automaticStarts() }
        }, started: { record in await LiveSessions.shared.recordLaunched(record) },
            connectionChanged: { status in await ClaudeConnection.shared.accept(status) })
    }
    func start() {
        guard !snapshotMode, task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let defaults = UserDefaults.standard
                await launcher.processPending(enabled: Self.automaticStarts(defaults: defaults),
                    hourlyCap: defaults.object(forKey: "sessionLauncher.hourlyCap") as? Int ?? 5,
                    retryLogin: ClaudeConnection.shared.connected, allowAcceptEdits: Self.allowAcceptEdits(defaults: defaults))
                error = await launcher.lastError
                await refreshRows()
                do { try await SafeSleep.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
        }
    }
    func approve(_ id: String) async {
        guard !snapshotMode else { return }
        await launcher.processPending(enabled: SessionLauncherService.automaticStarts(),
            hourlyCap: UserDefaults.standard.object(forKey: "sessionLauncher.hourlyCap") as? Int ?? 5,
            retryLogin: true, approvedRequestID: id, allowAcceptEdits: SessionLauncherService.allowAcceptEdits())
        await refreshRows()
        error = await launcher.lastError
    }
    func refreshRows() async {
        guard !snapshotMode else { return }
        entries = await launcher.queueEntries()
        queued = entries.map(\.request)
        let dismissed = Set(UISnapshotMode.defaults.stringArray(forKey: "sessionLauncher.dismissedStarts") ?? [])
        notices = await launcher.startedNotices().filter { !dismissed.contains($0.requestId) }
    }
    func dismissStarted(_ id: String) {
        if snapshotMode { notices.removeAll { $0.requestId == id }; return }
        var dismissed = Set(UISnapshotMode.defaults.stringArray(forKey: "sessionLauncher.dismissedStarts") ?? [])
        dismissed.insert(id)
        UISnapshotMode.defaults.set(Array(dismissed).sorted(), forKey: "sessionLauncher.dismissedStarts")
        notices.removeAll { $0.requestId == id }
    }
    func stop(_ row: LiveSession) async -> String? {
        guard !snapshotMode else { return "Session controls are unavailable in snapshots." }
        guard row.modelRoute.map({ $0.provider != .claude }) == true || ClaudeConnection.shared.connected else {
            return "Connect Claude Code to stop this session."
        }
        let id = row.cliSessionId ?? row.id
        let error = await launcher.stop(sessionID: id)
        if error == nil { await LiveSessions.shared.markStopped(id) }
        return error
    }
}
