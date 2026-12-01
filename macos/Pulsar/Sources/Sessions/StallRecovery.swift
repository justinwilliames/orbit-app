import Foundation
import Combine
import Darwin

struct RecoveryProcess: Equatable, Sendable {
    var pid: Int
    var parent: Int
    var identity: String
    var cpu: Double

    static func descendants(of root: Int, in table: [RecoveryProcess]) -> [RecoveryProcess] {
        var found = Set([root]), result: [RecoveryProcess] = []
        while true {
            let children = table.filter { $0.pid > 1 && !found.contains($0.pid) && found.contains($0.parent) }
            if children.isEmpty { return result }
            for child in children { found.insert(child.pid); result.append(child) }
        }
    }
}

enum RecoveryCause: String, Codable, Sendable {
    case limit = "usage limit", crash = "CLI exited mid-task", hungTool = "hung tool"
    case permission = "permission prompt", backgroundJob = "background job pending", unfinishedPlan = "unfinished plan"
}

struct RecoveryCard: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var cause: RecoveryCause
    var detail: String
    var stuck: Bool
    var canResume: Bool
}

/// The daemon only resumes existing CLI IDs. Intent and retry budgets survive app restarts.
actor StallRecovery {
    static let nudge = "Continue from your plan. Check git status and your task list first; report what you resumed."
    static let setting = "sessionRecovery.enabled"
    private let home: URL
    private let cli: ClaudeCLI
    private let timeout: TimeInterval
    private let table: @Sendable () async -> [RecoveryProcess]
    private let terminate: @Sendable (RecoveryProcess) async -> Bool
    private let enabled: @Sendable () async -> Bool
    private let latestSessions: (@Sendable () async -> [LiveSession])?
    private var processing = Set<String>()
    private var workers: [String: Task<Void, Never>] = [:]
    private struct Budget: Codable {
        var lastResume: Date?
        var failures = 0
        var crashAttempted = false
        var cause: RecoveryCause?
        var detectedAt: Date?
        var due: Date?
        var detail = ""
        var awaitingProgress = false
        var resumeLimit: Date?
        var resumeLimitUnknown: Bool?
    }
    private struct Progress {
        var activity: Date
        var cpu: [Int: RecoveryProcess] = [:]
    }
    private var budgets: [String: Budget] = [:]
    private var progress: [String: Progress] = [:]
    private(set) var cards: [RecoveryCard] = []
    private(set) var labels: [String: String] = [:]
    private(set) var error: String?
    private var loaded = false
    private var ticking = false
    private var directory: URL { home.appendingPathComponent(".claude/pulsar") }
    private var stateURL: URL { directory.appendingPathComponent("recovery.json") }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, cli: ClaudeCLI = ClaudeCLI(), timeout: TimeInterval = 1200,
         latestSessions: (@Sendable () async -> [LiveSession])? = nil,
         enabled: @escaping @Sendable () async -> Bool = { await MainActor.run { UserDefaults.standard.bool(forKey: StallRecovery.setting) } },
         table: @escaping @Sendable () async -> [RecoveryProcess] = { await SessionProcessProbe.shared.recoveryProcesses(fresh: true) },
         terminate: @escaping @Sendable (RecoveryProcess) async -> Bool = { candidate in
             // Fresh ancestry and start identity are checked again by recover() before this call.
             await SessionProcessProbe.shared.terminateRecoveryProcess(candidate)
         }) {
        self.home = home; self.cli = cli; self.timeout = max(0.001, timeout)
        self.enabled = enabled; self.table = table; self.terminate = terminate; self.latestSessions = latestSessions
    }

    private func load() throws {
        guard !loaded else { return }
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            budgets = try decoder.decode([String: Budget].self, from: Data(contentsOf: stateURL))
        }
        loaded = true
    }
    private func save() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(budgets).write(to: stateURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
    }
    private func log(_ event: String, id: String, cause: RecoveryCause, detail: String, now: Date) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = try JSONSerialization.data(withJSONObject: ["event": "recovery_" + event, "session_id": id,
            "cause": cause.rawValue, "result": detail, "at": ISO8601DateFormatter().string(from: now)], options: [.sortedKeys])
        data.append(10)
        let fd = Darwin.open(directory.appendingPathComponent("actions.log").path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw InboxOutbox.Failure("Cannot append recovery actions.log") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, fchmod(fd, 0o600) == 0 else {
            throw InboxOutbox.Failure("Invalid recovery actions.log owner or type")
        }
        try handle.write(contentsOf: data); try handle.synchronize()
    }

    static func canResume(_ row: LiveSession, sessions: [LiveSession], launched: Set<String>, now: Date) -> Bool {
        guard row.modelRoute == nil || row.modelRoute?.provider == .claude,
              let cliID = row.cliSessionId, UUID(uuidString: cliID) != nil else { return false }
        return InboxOutbox.canResume(cliID: cliID, localID: !row.isHeadless || row.id.hasPrefix("local_") ? row.id : nil,
            sessions: sessions, launched: launched, now: now)
    }

    private func cause(_ row: LiveSession, evidence e: SessionRecoveryEvidence, idle: Bool) -> RecoveryCause? {
        if e.intentionallyStopped { return nil }
        if e.permissionPending || (row.state == .waiting_on_user && !e.turnEnded) { return .permission }
        if row.isRunning && !idle { return nil }
        if e.limitMessage != nil { return .limit }
        if e.exitStatus.map({ $0 != 0 }) == true || ((e.exited || row.state == .ended) && !e.openTools.isEmpty) { return .crash }
        guard idle else { return nil }
        if !e.openTools.isEmpty, row.cliPID != nil, row.isRunning { return .hungTool }
        if e.turnEnded, !e.backgroundJobs.isEmpty { return .backgroundJob }
        if e.turnEnded, e.unfinishedPlan || e.overnightPlan { return .unfinishedPlan }
        return nil
    }

    /// Called by the daemon and by a manual Resume click, with a fresh feed snapshot.
    func tick(sessions: [LiveSession], launched: Set<String>, now: Date = Date(), manualID: String? = nil) async {
        guard !ticking else { return }
        ticking = true; defer { ticking = false }
        do {
            try load()
            let processes = await table()
            var next: [RecoveryCard] = []
            // Workers share their owner's CLI ID; only the owning transcript can resume it.
            for row in sessions where !row.isAgent && !row.isArchived && !row.isExcluded
                && (row.modelRoute == nil || row.modelRoute?.provider == .claude) {
                guard let id = row.cliSessionId, UUID(uuidString: id) != nil else { continue }
                var e = row.recoveryEvidence ?? SessionRecoveryEvidence()
                if let last = budgets[id]?.lastResume,
                   max(row.lastActivityAt, e.lastGrowthAt ?? .distantPast) <= last,
                   budgets[id]?.resumeLimit != nil || budgets[id]?.resumeLimitUnknown == true {
                    e.limitMessage = "Usage limit"; e.resetAt = budgets[id]?.resumeLimit
                }
                let own = row.cliPID.flatMap { pid in processes.first { $0.pid == pid } }
                let tree = own.map { [$0] + RecoveryProcess.descendants(of: $0.pid, in: processes) } ?? []
                var p = progress[id] ?? Progress(activity: max(row.lastActivityAt, e.lastGrowthAt ?? .distantPast))
                let growth = max(row.lastActivityAt, e.lastGrowthAt ?? .distantPast)
                p.activity = max(p.activity, growth)
                // Cumulative CPU and process birth, not a zero instantaneous %CPU sample.
                let cpuProgress = tree.contains { item in
                    guard let previous = p.cpu[item.pid], previous.identity == item.identity else { return true }
                    return item.cpu > previous.cpu
                }
                if cpuProgress { p.activity = now }
                p.cpu = Dictionary(uniqueKeysWithValues: tree.map { ($0.pid, $0) }); progress[id] = p
                var budget = budgets[id] ?? Budget()
                if budget.awaitingProgress, let last = budget.lastResume, growth > last, !e.needsMonitoring {
                    budget.failures = 0; budget.crashAttempted = false; budget.awaitingProgress = false
                    budget.resumeLimit = nil; budget.resumeLimitUnknown = nil
                }
                let idle = (!row.isRunning || own != nil) && now.timeIntervalSince(p.activity) >= timeout
                guard let cause = cause(row, evidence: e, idle: idle) else {
                    budget.cause = nil; budget.due = nil; budgets[id] = budget
                    labels[id] = budget.detail.isEmpty ? nil : budget.detail
                    continue
                }
                if budget.cause != cause {
                    budget.cause = cause; budget.detectedAt = now
                    budget.due = cause == .limit ? e.resetAt?.addingTimeInterval(120) : nil
                    budget.detail = "Detected " + cause.rawValue
                    try log("detected", id: id, cause: cause, detail: budget.detail, now: now)
                }
                if cause == .limit, let reset = e.resetAt { budget.due = reset.addingTimeInterval(120) }
                budgets[id] = budget
                let stuck = budget.failures >= 3 || (cause == .crash && budget.crashAttempted)
                let cooldown = budget.lastResume.map { now.timeIntervalSince($0) < 900 } == true
                let due = cause != .limit || budget.due.map { now >= $0 } == true || (budget.due == nil && manualID == id)
                let allowed = Self.canResume(row, sessions: sessions, launched: launched, now: now)
                let canClick = cause != .permission && !stuck && !cooldown && allowed && !processing.contains(id)
                    && (cause != .limit || budget.due.map { now >= $0 } != false)
                let actionable = canClick && due
                let auto = await enabled()
                if actionable && (auto || manualID == id) {
                    processing.insert(id)
                    workers[id] = Task {
                        do { try await self.recover(row, cause: cause, processes: processes, launched: launched, manual: manualID == id, now: now) }
                        catch { self.recordFailure(id: id, cause: cause, error: error, now: now) }
                        self.finished(id)
                    }
                }
                let isStuck = budget.failures >= 3 || (cause == .crash && budget.crashAttempted)
                var detail = budget.detail
                if cause == .limit, let due = budget.due, now < due { detail = "Usage limit · resume after " + due.formatted(date: .omitted, time: .shortened) }
                if cause == .limit && budget.due == nil { detail = "Usage limit · reset time unknown; Resume when ready" }
                if !allowed && cause != .permission { detail += " · waiting for desktop session to be idle" }
                if isStuck { detail = "Stuck · " + cause.rawValue + " · " + detail }
                labels[id] = detail
                next.append(RecoveryCard(id: id, title: row.displayTitle, cause: cause, detail: detail,
                    stuck: isStuck, canResume: canClick && !processing.contains(id) && budget.lastResume != now))
            }
            cards = next.sorted { $0.id < $1.id }; try save(); error = nil
        } catch { self.error = error.localizedDescription; NSLog("[Pulsar] stall recovery failed: %@", error.localizedDescription) }
    }

    func waitForRecoveries() async {
        let pending = Array(workers.values)
        for worker in pending { await worker.value }
    }
    private func finished(_ id: String) { processing.remove(id); workers[id] = nil }
    private func recordFailure(id: String, cause: RecoveryCause, error: Error, now: Date) {
        self.error = error.localizedDescription
        budgets[id]?.awaitingProgress = false
        budgets[id]?.detail = "Recovery failed: " + error.localizedDescription
        try? save(); try? log("failed", id: id, cause: cause, detail: error.localizedDescription, now: now)
        NSLog("[Pulsar] stall recovery failed: %@", error.localizedDescription)
    }
    private func recover(_ row: LiveSession, cause: RecoveryCause, processes: [RecoveryProcess], launched: Set<String>, manual: Bool, now: Date) async throws {
        guard let id = row.cliSessionId else { return }
        if !manual, !(await enabled()) { return }
        if let latestSessions {
            let latest = await latestSessions()
            guard let current = latest.first(where: { $0.id == row.id && $0.cliSessionId == id }),
                  !current.isArchived, !current.isExcluded,
                  current.recoveryEvidence?.permissionPending != true,
                  current.recoveryEvidence?.intentionallyStopped != true,
                  !(current.state == .waiting_on_user && current.recoveryEvidence?.turnEnded != true),
                  current.lastActivityAt <= now,
                  (current.recoveryEvidence?.lastGrowthAt ?? .distantPast) <= now,
                  Self.canResume(current, sessions: latest, launched: launched, now: Date()) else {
                try log("deferred", id: id, cause: cause, detail: "Session changed before recovery", now: now); return
            }
        }
        guard let executable = cli.resolver.resolveBundled() ?? cli.resolver.resolve() else {
            throw InboxOutbox.Failure("Connect Claude Code to resume this session")
        }
        let accounts = ClaudeAccounts(home: home)
        let accountState = try accounts.load()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")))) ?? []
        let accountName = row.account ?? records.first(where: { $0.sessionId == id })?.account ?? "default"
        guard let account = ClaudeAccount(accountName), account == .default || accountState.accounts.contains(account.name) else {
            throw InboxOutbox.Failure("Owning account removed; check Settings")
        }
        try accounts.prepare(account)
        if let pid = row.cliPID, let expected = processes.first(where: { $0.pid == pid }) {
            let fresh = await table()
            guard let root = fresh.first(where: { $0.pid == pid && $0.identity == expected.identity }) else {
                try log("deferred", id: id, cause: cause, detail: "Owning CLI changed", now: now); return
            }
            let tree = [root] + RecoveryProcess.descendants(of: pid, in: fresh)
            let previous = progress[id]?.cpu ?? [:]
            if tree.contains(where: { current in
                guard let old = previous[current.pid], old.identity == current.identity else { return true }
                return current.cpu > old.cpu
            }) {
                progress[id]?.activity = now
                try log("deferred", id: id, cause: cause, detail: "Process progress resumed", now: now); return
            }
        }
        var budget = budgets[id] ?? Budget()
        // Claim before any process operation. A daemon crash consumes an attempt, never repeats it.
        budget.lastResume = now; budget.failures += 1; budget.awaitingProgress = true
        if cause == .crash { budget.crashAttempted = true }
        budget.detail = "Resuming after " + cause.rawValue
        budgets[id] = budget; try save(); try log("intent", id: id, cause: cause, detail: budget.detail, now: now)
        // Omitting a permission override preserves the mode stored in the resumed session.
        // If the feed knows the mode, pass it exactly; bypass modes are never accepted.
        var arguments = ["--resume", id, "-p", Self.nudge, "--output-format", "json"]
        if let mode = row.recoveryEvidence?.permissionMode {
            guard ["default", "acceptEdits", "plan"].contains(mode) else {
                budget.awaitingProgress = false; budget.detail = "Open session to review its permission mode"
                budgets[id] = budget; try save(); try log("refused", id: id, cause: cause, detail: budget.detail, now: now); return
            }
            arguments += ["--permission-mode", mode]
        }
        if cause == .hungTool, let pid = row.cliPID, let root = processes.first(where: { $0.pid == pid }) {
            let fresh = await table()
            guard fresh.contains(where: { $0.pid == pid && $0.identity == root.identity }) else {
                throw InboxOutbox.Failure("Owning CLI changed before recovery")
            }
            let descendants = RecoveryProcess.descendants(of: pid, in: fresh)
            // Leaves first. Never terminate the owning CLI, siblings, ancestors, or unrelated jobs.
            for child in descendants.reversed() {
                let latest = await table()
                guard latest.contains(where: { $0.pid == pid && $0.identity == root.identity }),
                      RecoveryProcess.descendants(of: pid, in: latest).contains(where: { $0.pid == child.pid && $0.identity == child.identity }) else { continue }
                let killed = await terminate(child)
                try log("terminate", id: id, cause: cause, detail: "pid \(child.pid): \(killed ? "terminated" : "unchanged")", now: now)
            }
        }
        let result = await cli.runner.run(executable: executable, arguments: arguments,
            cwd: row.recoveryEvidence?.cwd.map { URL(fileURLWithPath: $0) }, timeout: 3600, environment: account.environment(home: home))
        budget = budgets[id] ?? budget
        var output = SessionRecoveryEvidence(); output.observeOutput(result.output, at: now)
        if output.limitMessage != nil {
            budget.cause = .limit; budget.due = output.resetAt?.addingTimeInterval(120)
            budget.resumeLimit = output.resetAt; budget.resumeLimitUnknown = output.resetAt == nil
            budget.detail = "Usage limit after resume"
        } else if result.status == 0 {
            budget.resumeLimit = nil; budget.resumeLimitUnknown = nil
            let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
            budget.detail = "Resumed \(formatter.string(from: now)) after \(cause.rawValue)"
            // A successful exit still needs evidence of completed work before resetting failures.
        } else {
            budget.awaitingProgress = false
            budget.detail = "Resume failed (exit \(result.status)) after " + cause.rawValue
        }
        budgets[id] = budget; try save()
        try log("result", id: id, cause: cause, detail: budget.detail, now: now)
    }
}

@MainActor
final class StallRecoveryService: ObservableObject {
    static let shared = StallRecoveryService()
    @Published private(set) var cards: [RecoveryCard] = []
    @Published private(set) var labels: [String: String] = [:]
    @Published private(set) var error: String?
    private let engine = StallRecovery(latestSessions: { await LiveSessions.shared.snapshot().sessions })
    private var task: Task<Void, Never>?
    func start() {
        guard task == nil, !UISnapshotMode.enabled else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await refresh()
                do { try await SafeSleep.sleep(.seconds(10)) } catch { return }
            }
        }
    }
    func refresh(manualID: String? = nil) async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")))) ?? []
        await engine.tick(sessions: LiveSessions.shared.snapshot().sessions,
            launched: Set(records.filter { $0.confirmed && !$0.ended }.map(\.sessionId)), manualID: manualID)
        cards = await engine.cards; labels = await engine.labels; error = await engine.error
    }
}
