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
    case spinning = "Spinning"
    case endedSession = "Session ended; ask Orchestrator"
    case permission = "permission prompt", backgroundJob = "background job pending", unfinishedPlan = "unfinished plan"
}

struct RecoveryCard: Identifiable, Equatable, Sendable {
    var id: String
    var title: String
    var cause: RecoveryCause
    var detail: String
    var stuck: Bool
    var canResume: Bool
    var canStop = false
    var history: [String] = []
}

/// Recovery is fail-closed: completed turns are idle; only a witnessed mid-turn death can resume.
actor StallRecovery {
    static let nudge = "Continue from your plan. Check git status and your task list first; report what you resumed."
    static let setting = "sessionRecovery.enabled"
    private let home: URL
    private let cli: ClaudeCLI
    private let eligibilityWindow: TimeInterval
    private let timeout: TimeInterval
    private let table: @Sendable () async -> [RecoveryProcess]
    private let usesDefaultTable: Bool
    private let owners: @Sendable () async -> [SessionProcess]?
    private let terminate: @Sendable (RecoveryProcess) async -> Bool
    private let interrupt: @Sendable (RecoveryProcess) async -> Bool
    private let enabled: @Sendable () async -> Bool
    private let latestSessions: (@Sendable () async -> [LiveSession])?
    private var processing = Set<String>()
    private var workers: [String: Task<Void, Never>] = [:]
    private struct SpinBudget: Codable {
        var fingerprint = ""
        var progressAt: Date?
        var lastJudge: Date?
        var verdict: String?
        var confirmation: String?
        var nudgeDetail: String?
        var history: [String]?
        var lastNudge: Date?
        var nudgeCount = 0
        var detail = ""
        var continuedUntil: Date?
        var stopped = false
    }
    private struct Budget: Codable {
        var spin: SpinBudget?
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
    private var budgets: [String: Budget] = [:]
    private(set) var cards: [RecoveryCard] = []
    private(set) var labels: [String: String] = [:]
    private(set) var error: String?
    private var loaded = false
    private var lastSaved: Data?
    private var ticking = false
    private var directory: URL { home.appendingPathComponent(".claude/pulsar") }
    private var stateURL: URL { directory.appendingPathComponent("recovery.json") }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, cli: ClaudeCLI = ClaudeCLI(), timeout: TimeInterval = 600,
         eligibilityWindow: TimeInterval = SessionRecoveryEvidence.eligibilityWindow,
         latestSessions: (@Sendable () async -> [LiveSession])? = nil,
         enabled: @escaping @Sendable () async -> Bool = { await MainActor.run { UserDefaults.standard.bool(forKey: StallRecovery.setting) } },
         table: (@Sendable () async -> [RecoveryProcess])? = nil,
         owners: @escaping @Sendable () async -> [SessionProcess]? = { await SessionProcessProbe.shared.recoveryOwners() },
         interrupt: @escaping @Sendable (RecoveryProcess) async -> Bool = { candidate in
             await SessionProcessProbe.shared.interruptRecoveryProcess(candidate)
         },
         terminate: @escaping @Sendable (RecoveryProcess) async -> Bool = { candidate in
             // Retained as an injectable test trap; automatic recovery never terminates live processes.
             await SessionProcessProbe.shared.terminateRecoveryProcess(candidate)
         }) {
        self.home = home; self.cli = cli; self.timeout = max(600, timeout)
        self.eligibilityWindow = SessionRecoveryEvidence.boundedWindow(eligibilityWindow)
        self.owners = owners
        self.interrupt = interrupt
        self.enabled = enabled; usesDefaultTable = table == nil
        self.table = table ?? { await SessionProcessProbe.shared.recoveryProcesses(fresh: true) }
        self.terminate = terminate; self.latestSessions = latestSessions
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
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(budgets)
        guard data != lastSaved else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: stateURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        lastSaved = data
    }
    private var reportedCards: [String: String] = [:]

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
        OrchestratorFeed.append(["event": "recovery_" + event, "session_id": id, "cause": cause.rawValue, "evidence": detail], home: home)
    }

    /// Shared by all automatic and card action paths, including aliases of a CLI.
    static func protected(_ row: LiveSession, sessions: [LiveSession], now: Date,
                          home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let seats = Set(SetupStatus.seatIDs(home: home).values)
        let matches = sessions.filter { $0.id == row.id || ($0.cliSessionId != nil && $0.cliSessionId == row.cliSessionId) } + [row]
        return matches.contains { candidate in
            let refs = [candidate.id, candidate.cliSessionId].compactMap { $0 }
            let aliases = Set(refs.flatMap { [$0, $0.hasPrefix("local_") ? String($0.dropFirst(6)) : $0,
                                               $0.hasPrefix("code:") ? String($0.dropFirst(5)) : $0] })
            return candidate.recoverySeat?.isEmpty == false || candidate.remoteControl
                || !aliases.isDisjoint(with: Set(seats.map { $0.hasPrefix("local_") ? String($0.dropFirst(6)) : ($0.hasPrefix("code:") ? String($0.dropFirst(5)) : $0) }))
                || candidate.recoveryEvidence?.lastUserTurnAt.map { now.timeIntervalSince($0) < 1800 } == true
        }
    }

    static func canResume(_ row: LiveSession, sessions: [LiveSession], launched: Set<String>, now: Date) -> Bool {
        guard let e = row.recoveryEvidence, e.midTurn, !e.intentionallyStopped, !e.permissionPending,
              SessionRecoveryEvidence.recent(e.processDiedAt, now: now, window: 3600),
              !row.isRunning, row.cliPID == nil, !row.isAgent, !row.isArchived, !row.isExcluded,
              row.modelRoute == nil || row.modelRoute?.provider == .claude,
              let id = row.cliSessionId, UUID(uuidString: id) != nil,
              !sessions.contains(where: { ($0.cliSessionId == id || $0.id == row.id) && ($0.isRunning || $0.cliPID != nil) }),
              !protected(row, sessions: sessions, now: now) else { return false }
        return InboxOutbox.canResume(cliID: id, localID: !row.isHeadless || row.id.hasPrefix("local_") ? row.id : nil,
            sessions: sessions, launched: launched, now: now)
    }

    /// Called by the daemon and by a manual Resume click, with a fresh feed snapshot.
    func tick(sessions: [LiveSession], launched: Set<String>, now: Date = Date(), manualID: String? = nil) async {
        guard !ticking else { return }
        ticking = true; defer { ticking = false }
        do {
            try load()
            let needsProcesses = sessions.contains { row in
                guard !row.isAgent, !row.isArchived, !row.isExcluded, row.cliPID != nil,
                      let evidence = row.recoveryEvidence, !evidence.intentionallyStopped, !evidence.cleanlyEnded else { return false }
                return evidence.needsMonitoring || evidence.midTurn
            }
            let processes: [RecoveryProcess]
            if !needsProcesses { processes = [] }
            else if usesDefaultTable {
                // A monitoring tick only needs the known owners, not discovery of
                // unrelated processes. Action paths below still read a fresh table.
                processes = Set(sessions.compactMap(\.cliPID)).compactMap { pid in
                    guard let reading = ProcessTable.read(pid: Int32(pid), identityOnly: true) else { return nil }
                    return RecoveryProcess(pid: pid, parent: reading.parent, identity: reading.identity, cpu: 0)
                }
            } else { processes = await table() }
            var next: [RecoveryCard] = [], visited = Set<String>()
            labels = [:]
            let requests = launchRequests()
            for row in sessions where !row.isAgent && !row.isArchived && !row.isExcluded
                && (row.modelRoute == nil || row.modelRoute?.provider == .claude) {
                guard let id = row.cliSessionId, visited.insert(id).inserted,
                      var e = row.recoveryEvidence, !e.intentionallyStopped, !e.cleanlyEnded else { continue }
                guard row.cliPID != nil || e.eligible(now: now, window: eligibilityWindow, liveProcess: false)
                    || SessionRecoveryEvidence.recent(e.processDiedAt, now: now, window: 3600) else { continue }
                guard UUID(uuidString: id) != nil else { continue }
                let own = row.cliPID.flatMap { pid in processes.first { $0.pid == pid } }
                guard e.eligible(now: now, window: eligibilityWindow, liveProcess: own != nil)
                    || SessionRecoveryEvidence.recent(e.processDiedAt, now: now, window: 3600) else { continue }
                if e.realPermissionPrompt {
                    next.append(RecoveryCard(id: id, title: row.displayTitle, cause: .permission,
                        detail: "Detected permission prompt", stuck: false, canResume: false))
                    continue
                }
                // An absent process is insufficient: discovery must have witnessed it die mid-turn.
                if own == nil {
                    guard e.midTurn, SessionRecoveryEvidence.recent(e.processDiedAt, now: now, window: 3600) else { continue }
                    // Protection reads seat configuration and resolves aliases. Only a
                    // witnessed death can reach recovery; healthy/history rows need no I/O.
                    let blocked = Self.protected(row, sessions: sessions, now: now, home: home)
                    let cooldown = budgets[id]?.lastResume.map { now.timeIntervalSince($0) < 3600 } == true
                    let allowed = !blocked && !cooldown && Self.canResume(row, sessions: sessions, launched: launched, now: now)
                    next.append(RecoveryCard(id: id, title: row.displayTitle, cause: .crash,
                        detail: "CLI died mid-turn", stuck: false, canResume: allowed && !processing.contains(id)))
                    if allowed && !processing.contains(id), await enabled() || manualID == id {
                        processing.insert(id)
                        workers[id] = Task {
                            do { try await self.recover(row, cause: .crash, launched: launched, manual: manualID == id, now: now) }
                            catch { self.recordFailure(id: id, cause: .crash, error: error, now: now) }
                            self.finished(id)
                        }
                    }
                    continue
                }
                if let requestID = requests[id], let brief = launchBrief(requestID) {
                    if e.loop == nil { e.loop = SessionLoopEvidence() }
                    e.loop?.setBrief(brief)
                }
                if let loop = e.loop, !e.turnEnded {
                    let signals = loop.signals(now: now, window: eligibilityWindow)
                    if signals.contains(where: \.isPositive) {
                        if let card = try await detectSpin(row, loop: loop, signals: signals, sessions: sessions,
                            processes: processes, launched: launched, now: now) { next.append(card); labels[id] = card.detail }
                        continue
                    }
                }
                if !e.pendingTranscriptTools.isEmpty, let growth = e.lastGrowthAt, now.timeIntervalSince(growth) >= timeout {
                    next.append(RecoveryCard(id: id, title: row.displayTitle, cause: .hungTool,
                        detail: "Pending tool has no transcript write for at least 10 minutes", stuck: false, canResume: false))
                }
            }
            for card in next where reportedCards[card.id] != card.detail {
                OrchestratorFeed.append(["event": "session_health", "session_id": card.id, "cause": card.cause.rawValue, "evidence": card.detail], home: home)
            }
            reportedCards = Dictionary(next.map { ($0.id, $0.detail) }, uniquingKeysWith: { _, last in last })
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
        if cause == .spinning { budgets[id]?.spin?.detail = "Course correction failed: " + error.localizedDescription; publishSpinDetail(id) }
        try? save(); try? log("failed", id: id, cause: cause, detail: error.localizedDescription, now: now)
        NSLog("[Pulsar] stall recovery failed: %@", error.localizedDescription)
    }
    /// Judge and resume use the same pinned session account, never the current UI selection.
    private func recoveryAccount(_ row: LiveSession) throws -> ClaudeAccount {
        let accounts = ClaudeAccounts(home: home)
        let accountState = try accounts.load()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")))) ?? []
        let accountName = row.account ?? records.first(where: { $0.sessionId == row.cliSessionId })?.account ?? "default"
        guard let account = ClaudeAccount(accountName), account == .default || accountState.accounts.contains(account.name) else {
            throw InboxOutbox.Failure("Owning account removed; check Settings")
        }
        try accounts.prepare(account)
        return account
    }
    private func recover(_ row: LiveSession, cause: RecoveryCause, launched: Set<String>, manual: Bool, now: Date) async throws {
        // Spinning/hung/permission cards must never launch a second CLI against a live owner.
        guard cause == .crash, let id = row.cliSessionId,
              Self.canResume(row, sessions: [row], launched: launched, now: now),
              !Self.protected(row, sessions: [row], now: now, home: home),
              budgets[id]?.lastResume.map({ now.timeIntervalSince($0) >= 3600 }) != false else { return }
        if !manual, !(await enabled()) { return }
        guard let directoryPath = row.recoveryEvidence?.cwd ?? row.cwd, directoryPath.hasPrefix("/"),
              FileManager.default.fileExists(atPath: directoryPath) else {
            throw InboxOutbox.Failure("Ask Orchestrator to confirm its working directory")
        }
        guard let executable = cli.resolver.resolveBundled() ?? cli.resolver.resolve() else {
            throw InboxOutbox.Failure("Connect Claude Code to resume this session")
        }
        var arguments = ["--resume", id, "-p", Self.nudge, "--output-format", "json"]
        if let mode = row.recoveryEvidence?.permissionMode {
            guard ["default", "acceptEdits", "plan"].contains(mode) else { return }
            arguments += ["--permission-mode", mode]
        }
        let account = try recoveryAccount(row)
        // Failure to read process telemetry cannot prove that the owner is dead.
        guard let currentOwners = await owners(), !currentOwners.contains(where: { $0.sessionID == id }),
              !Self.protected(row, sessions: [row], now: now, home: home) else { return }
        if !manual, !(await enabled()) { return }
        if let latestSessions {
            let latest = await latestSessions()
            guard let current = latest.first(where: { $0.id == row.id && $0.cliSessionId == id }),
                  !current.isArchived, !current.isExcluded,
                  !Self.protected(current, sessions: latest, now: now, home: home),
                  current.recoveryEvidence?.lastGrowthAt == row.recoveryEvidence?.lastGrowthAt,
                  current.recoveryEvidence?.processDiedAt == row.recoveryEvidence?.processDiedAt,
                  (current.recoveryEvidence?.cwd ?? current.cwd) == directoryPath,
                  Self.canResume(current, sessions: latest, launched: launched, now: now) else {
                try log("deferred", id: id, cause: cause, detail: "Session changed before recovery", now: now); return
            }
        }
        var budget = budgets[id] ?? Budget()
        // Durable hourly claim before launching: failures and daemon restarts consume the attempt.
        budget.lastResume = now; budget.detail = "Resuming after " + cause.rawValue
        budgets[id] = budget; try save(); try log("intent", id: id, cause: cause, detail: budget.detail, now: now)
        let result = await cli.runner.run(executable: executable, arguments: arguments,
            cwd: URL(fileURLWithPath: directoryPath), timeout: 3600, environment: account.environment(home: home))
        budget.detail = result.status == 0 ? "Resumed after " + cause.rawValue : "Resume failed (exit \(result.status))"
        budgets[id] = budget; try save()
        try log("result", id: id, cause: cause, detail: budget.detail, now: now)
    }

    // Launch requests are retained by lane R, including pulsar-spawn's briefPath requests.
    private func launchRequests() -> [String: String] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: directory.appendingPathComponent("session-requests/launches.json")))) ?? []
        return Dictionary(records.map { ($0.sessionId, $0.requestId) }, uniquingKeysWith: { _, last in last })
    }
    private func launchBrief(_ requestID: String) -> String? {
        guard requestID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { return nil }
        func read(_ url: URL, limit: Int) -> Data? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_size <= limit else { return nil }
            return try? handle.read(upToCount: limit)
        }
        guard let data = read(directory.appendingPathComponent("session-requests/" + requestID + ".json"), limit: 32_768),
              let request = try? JSONDecoder().decode(SessionLaunchRequest.self, from: data) else { return nil }
        if let brief = request.brief { return SessionLoopEvidence.clip(brief, bytes: 20_480) }
        guard let path = request.briefPath else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(home.standardizedFileURL.resolvingSymlinksInPath().path + "/"),
              let data = read(url, limit: 20_480), let text = String(data: data, encoding: .utf8) else { return nil }
        return SessionLoopEvidence.clip(text, bytes: 20_480)
    }

    static func canCorrect(_ row: LiveSession, sessions: [LiveSession], launched: Set<String>, now: Date) -> Bool {
        row.cliPID != nil && row.state != .ended && row.recoveryEvidence?.exited != true
            && row.recoveryEvidence?.cleanlyEnded != true && row.recoveryEvidence?.realPermissionPrompt != true
            && !protected(row, sessions: sessions, now: now)
            && (row.modelRoute == nil || row.modelRoute?.provider == .claude)
            && row.cliSessionId.flatMap { UUID(uuidString: $0) } != nil
            && !sessions.contains { ($0.cliSessionId == row.cliSessionId || $0.id == row.id) && !$0.isHeadless && $0.isRunning }
            && !(row.isRunning && !row.isHeadless)
    }
    private func publishSpinDetail(_ id: String) {
        guard let spin = budgets[id]?.spin else { return }
        labels[id] = spin.detail
        if let index = cards.firstIndex(where: { $0.id == id && $0.cause == .spinning }) {
            cards[index].detail = spin.detail; cards[index].stuck = spin.nudgeCount >= 2
            cards[index].history = spin.history ?? []
        }
    }
    private func detectSpin(_ row: LiveSession, loop: SessionLoopEvidence, signals: [LoopSignal], sessions: [LiveSession],
                            processes: [RecoveryProcess], launched: Set<String>, now: Date) async throws -> RecoveryCard? {
        guard let id = row.cliSessionId, signals.contains(where: \.isPositive) else { return nil }
        var budget = budgets[id] ?? Budget(), spin = budget.spin ?? SpinBudget()
        if loop.lastMarkerAt.map({ $0 > max(spin.progressAt ?? .distantPast, spin.lastNudge ?? .distantPast) }) == true {
            // A concrete progress marker starts a new episode; the 20-minute clock survives.
            spin.nudgeCount = 0; spin.verdict = nil; spin.confirmation = nil; spin.nudgeDetail = nil; spin.fingerprint = ""
        }
        spin.progressAt = loop.lastMarkerAt ?? spin.progressAt
        if spin.stopped || spin.continuedUntil.map({ now < $0 }) == true { return nil }
        let evidence = signals.map(\.evidence).joined(separator: "; ")
        if spin.fingerprint != evidence {
            spin.fingerprint = evidence
            let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
            let detection = "Detected \(formatter.string(from: now)): " + evidence + " · ~\(loop.estimatedTokensSaved) tokens saved (projected)"
            spin.history = Array(((spin.history ?? []) + [detection]).suffix(50))
            try log("detected", id: id, cause: .spinning, detail: detection, now: now)
        }
        spin.detail = (spin.nudgeDetail ?? "Spinning suspected") + " · " + evidence
        if spin.nudgeDetail == nil { spin.detail += " · ~\(loop.estimatedTokensSaved) tokens saved (projected)" }
        if let confirmation = spin.confirmation { spin.detail += " · " + confirmation }
        budget.spin = spin; budgets[id] = budget
        let cooldown = [spin.lastNudge, budget.lastResume].compactMap { $0 }.contains { now.timeIntervalSince($0) < 1200 }
        let fresh = spin.lastNudge.map { (loop.lastObservedAt ?? .distantPast) > $0 } ?? true
        let judgeDue = spin.lastJudge.map { now.timeIntervalSince($0) >= 1200 } ?? true
        let allowed = !Self.protected(row, sessions: sessions, now: now, home: home)
            && Self.canCorrect(row, sessions: sessions, launched: launched, now: now)
        if await enabled(), allowed, !processing.contains(id), !cooldown, fresh, judgeDue, spin.nudgeCount < 2 {
            processing.insert(id)
            budgets[id]?.spin?.lastJudge = now
            workers[id] = Task {
                let freshProcesses = await self.table()
                guard await self.enabled(), let pid = row.cliPID,
                      let expected = processes.first(where: { $0.pid == pid }),
                      freshProcesses.contains(where: { $0.pid == pid && $0.identity == expected.identity }) else { self.finished(id); return }
                do {
                    let account = try self.recoveryAccount(row)
                    let verdict = await LoopVerdict.judge(loop, signals: signals, cli: self.cli, account: account, home: self.home)
                    guard var current = self.budgets[id]?.spin else { self.finished(id); return }
                    current.verdict = verdict?.state.rawValue ?? "unavailable"
                    let reason = verdict.map { "\($0.state.rawValue): \($0.reason)" } ?? "Confirmation unavailable; no automatic nudge"
                    current.confirmation = reason
                    current.detail += " · " + reason
                    self.budgets[id]?.spin = current
                    try self.log("judged", id: id, cause: .spinning, detail: reason, now: now)
                    if verdict?.state == .spinning {
                        // A model verdict cannot authorize --resume against a live process.
                        self.budgets[id]?.spin?.confirmation = reason + " · Re-read the brief and try a different approach, or report blocked."
                    }
                    self.publishSpinDetail(id); try self.save()
                } catch { self.recordFailure(id: id, cause: .spinning, error: error, now: now) }
                self.finished(id)
            }
        }
        return RecoveryCard(id: id, title: row.displayTitle, cause: .spinning, detail: spin.detail,
            stuck: spin.nudgeCount >= 2, canResume: false, canStop: row.isRunning && row.cliPID != nil && allowed, history: spin.history ?? [])
    }

    /// Only the card's explicit user action calls these methods. The detector never interrupts.
    func letContinue(_ id: String, now: Date = Date()) throws {
        try load()
        guard budgets[id]?.spin != nil else { return }
        budgets[id]?.spin?.stopped = false
        budgets[id]?.spin?.continuedUntil = now.addingTimeInterval(1200)
        try log("continue", id: id, cause: .spinning, detail: "User chose Let it continue for 20 minutes", now: now)
        cards.removeAll { $0.id == id && $0.cause == .spinning }; labels[id] = "Letting it continue for 20 minutes"; try save()
    }
    func stopSpinning(_ id: String, sessions: [LiveSession], launched: Set<String>, now: Date = Date()) async throws -> Bool {
        try load()
        guard let card = cards.first(where: { $0.id == id && $0.cause == .spinning }), card.canStop,
              let row = sessions.first(where: { $0.cliSessionId == id }), row.isRunning,
              !Self.protected(row, sessions: sessions, now: now, home: home),
              Self.canCorrect(row, sessions: sessions, launched: launched, now: now), let pid = row.cliPID else { return false }
        // Claim the user's stop before awaiting telemetry, so a pending confirmation cannot nudge.
        budgets[id]?.spin?.stopped = true; try save()
        let before = await table()
        guard let expected = before.first(where: { $0.pid == pid }) else { return false }
        if let latestSessions {
            let latest = await latestSessions()
            guard let current = latest.first(where: { $0.id == row.id }), current.cliPID == pid,
                  current.isRunning, !Self.protected(current, sessions: latest, now: now, home: home),
                  Self.canCorrect(current, sessions: latest, launched: launched, now: now) else { return false }
        }
        let fresh = await table()
        guard fresh.contains(where: { $0.pid == pid && $0.identity == expected.identity }) else { return false }
        try log("stop_intent", id: id, cause: .spinning, detail: "User clicked Stop it; interrupt pid \(pid)", now: now)
        let stopped = await interrupt(expected)
        try log("stop_result", id: id, cause: .spinning, detail: stopped ? "Gracefully interrupted" : "Process unchanged", now: now)
        if stopped { budgets[id]?.spin?.stopped = true; cards.removeAll { $0.id == id }; try save() }
        return stopped
    }
}

@MainActor
final class StallRecoveryService: ObservableObject {
    static let shared = StallRecoveryService()
    @Published private(set) var cards: [RecoveryCard] = []
    @Published private(set) var labels: [String: String] = [:]
    @Published private(set) var error: String?
    @Published private(set) var actionStatus: [String: String] = [:]
    private let engine = StallRecovery(home: UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser,
        latestSessions: { await LiveSessions.shared.publishedSnapshot().sessions })
    private var task: Task<Void, Never>?
    func start() {
        guard task == nil, !UISnapshotMode.enabled else { return }
        task = Task { [weak self] in
            for await _ in await LiveLayerClock.shared.ticks(every: 10) {
                guard !Task.isCancelled, let self else { return }
                await self.refresh()
            }
        }
    }
    func installUISnapshot(_ cards: [RecoveryCard]) {
        precondition(UISnapshotMode.enabled)
        self.cards = cards; labels = [:]; error = nil; actionStatus = [:]
    }
    func continueFromCard(_ id: String) {
        actionStatus[id] = "Letting it continue…"
        Task { await letContinue(id) }
    }
    func stopFromCard(_ id: String) {
        actionStatus[id] = "Stopping…"
        Task { await stopSpinning(id) }
    }
    func resumeFromCard(_ id: String) {
        actionStatus[id] = "Reviewing recovery…"
        Task {
            if UISnapshotMode.enabled { actionStatus[id] = "Recovery actions are disabled in previews."; return }
            await refresh(manualID: id)
            actionStatus[id] = error ?? "Recovery checked. Waiting for the next session update."
        }
    }
    func letContinue(_ id: String) async {
        if UISnapshotMode.enabled { actionStatus[id] = "Recovery actions are disabled in previews."; return }
        do { try await engine.letContinue(id); await refresh() } catch { self.error = error.localizedDescription }
    }
    func stopSpinning(_ id: String) async {
        if UISnapshotMode.enabled { actionStatus[id] = "Recovery actions are disabled in previews."; return }
        do {
            let records = launchRecords()
            let stopped = try await engine.stopSpinning(id, sessions: LiveSessions.shared.publishedSnapshot().sessions,
                launched: Set(records.filter { $0.confirmed && !$0.ended }.map(\.sessionId)))
            if stopped { await LiveSessions.shared.markStopped(id) }
            else { error = "Session changed or is owned by Desktop; ask Orchestrator to review it."; return }
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
    private func launchRecords() -> [LaunchedSession] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let url = (UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser).appendingPathComponent(".claude/pulsar/session-requests/launches.json")
        return (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: url))) ?? []
    }
    func refresh(manualID: String? = nil) async {
        guard !UISnapshotMode.enabled else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let records = (try? decoder.decode([LaunchedSession].self, from: Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")))) ?? []
        await engine.tick(sessions: LiveSessions.shared.publishedSnapshot().sessions,
            launched: Set(records.filter { $0.confirmed && !$0.ended }.map(\.sessionId)), manualID: manualID)
        let nextCards = await engine.cards, nextLabels = await engine.labels, nextError = await engine.error
        if cards != nextCards { cards = nextCards }
        if labels != nextLabels { labels = nextLabels }
        if error != nextError { error = nextError }
    }
}
