import SwiftUI
import Foundation
import CoreServices
import Darwin
import Combine

enum ActiveSessionRule {
    static let lifetime: TimeInterval = 600
    static func isActive(lastActivity: Date?, running: Bool = false, now: Date) -> Bool {
        // Epoch-millisecond records can round a current timestamp slightly into the future.
        running || lastActivity.map { let age = now.timeIntervalSince($0); return age >= -0.001 && age < lifetime } == true
    }
}

struct LiveSession: Codable, Hashable, Identifiable, Sendable {
    enum State: String, Codable, Sendable { case thinking, tool, waiting_on_user, idle, ended }
    var id: String
    var cliSessionId: String?
    var parentId: String?
    var mission: String? = nil
    var modelRoute: ModelRoute? = nil
    var model: String? = nil
    var lastAction: String? = nil
    var title: String
    var droneCategory: String?
    var state: State = .idle
    var tool: String?
    struct ToolCall: Codable, Hashable, Sendable {
        var tool: String
        var command: String?
        var failureSentence: String? = nil
        init(tool: String, input: [String: Any] = [:]) {
            self.tool = String(tool.prefix(200))
            failureSentence = SessionStatusSentence.make(tool: tool, input: input, failed: true)
            command = (input["command"] as? String ?? input["file_path"] as? String ?? input["path"] as? String).map { String($0.prefix(200)) }
        }
        var label: String { tool + (command.map { ": " + $0 } ?? "") }
    }
    // Retain only the bounded tool/command, never the full hook input.
    var pendingToolCall: ToolCall? = nil
    var permissionRequested: Bool? = nil
    var desktopNeedsUser: Bool? = nil
    var hasPendingAttention: Bool { permissionRequested == true || desktopNeedsUser == true }
    /// The desktop app stopped mid-turn to ask. Its summary of a finished turn is not a question.
    var desktopQuestion: Bool? = nil
    /// A question or permission prompt is open right now.
    var asksNow: Bool {
        permissionRequested == true || desktopQuestion == true || tool == "AskUserQuestion" || pendingToolCall?.tool == "AskUserQuestion"
            || recoveryEvidence?.realPermissionPrompt == true || recoveryEvidence?.toolNames.values.contains("AskUserQuestion") == true
    }
    /// Its process was seen, and has since gone. Not every session has a process listed.
    var processGone: Bool? = nil
    /// Open and able to be answered. A permission hook comes from a session that was alive to send
    /// it, so it stands until the process is known to be gone. Anything read from a file needs a
    /// running process: what a dead session last asked, or a finished turn's summary, is no wait.
    var hasOpenQuestion: Bool {
        guard state != .ended, !isArchived, !isExcluded, waitingOn == nil else { return false }
        return permissionRequested == true && processGone != true || isRunning && asksNow
    }
    /// The turn ended and its own work goes on: what it waits for, which is not the user.
    var waitingOn: String? = nil
    /// Set as rows are published. The actor's own state, which the permission path reads, is untouched.
    static func waitingOn(_ row: LiveSession, agents: Int) -> String? {
        guard !row.isAgent, row.processBusy != true, !row.asksNow, [.waiting_on_user, .idle, .ended].contains(row.state) else { return nil }
        if agents > 0 { return "Waiting on " + plural(agents, "agent") }
        return row.runsCommand == true && row.state == .waiting_on_user ? row.actionSentence : nil
    }
    /// Agents only: when its owner's last message reached it, and when it last handed work back.
    var briefedAt: Date? = nil
    var handedBackAt: Date? = nil
    private static let restingWords: Set<String> = ["idle", "ready", "done", "stopped", "running", "completed", "stale", "ended", "waiting on you", "review_ready", "blocked", "thinking", "working", "running a command"]
    /// What a working row says it does, or nil when it isn't working. A status is the last record's
    /// word and can be older than the process's own: resting words never describe work.
    static func workingWords(_ row: LiveSession, now: Date) -> String? {
        guard row.activity(now: now) == .working else { return nil }
        if let waitingOn = row.waitingOn { return waitingOn }
        if let lastAction = row.lastAction { return lastAction }
        guard !restingWords.contains(row.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
              row.status != "Thinking", row.status != row.tool else { return row.actionSentence }
        return row.status
    }
    var agentTaskTitle: String {
        let brief = DroneRegistry.strippingName(UserFacingText.task((taskBrief ?? title).split(whereSeparator: \.isWhitespace).joined(separator: " ")))
        let short = SessionStatusSentence.shortened(brief, limit: 40)
        return short.count > 41 ? String(short.prefix(40)) + "…" : short
    }
    var actionSentence: String { lastAction ?? (isAgent ? agentTaskTitle : SessionStatusSentence.shortened(displayTitle, limit: 80)) }
    func activityLine(_ activity: Activity, now: Date) -> String {
        if presenceWorking == true, activity != .stale { return Self.workingWords(self, now: now) ?? actionSentence }
        return activity == .working ? (Self.workingWords(self, now: now) ?? actionSentence) : mapLabel(activity)
    }

    var permissionClearedAt: Date? = nil
    var waitingDetail: String {
        pendingToolCall.map { $0.label } ?? (tool.map { $0 + ": " + status } ?? status)
    }
    var status = "Ready"
    var startedAt: Date
    var lastActivityAt: Date
    var lastTurnEndedAt: Date? = nil
    /// The process's own busy/idle word; nil without a registry record.
    var processBusy: Bool? = nil
    /// Not mid-turn, but a command it started is making progress.
    var runsCommand: Bool? = nil
    var taskBrief: String? = nil
    var externalWorker: Bool? = nil
    /// A Claude Code agent whose `.meta.json` exists and is not yet marked finished. A background
    /// agent inside one long command (a full test run, a CI wait) writes nothing for many minutes;
    /// this keeps it on the map until the harness marks it finished.
    var agentOpen: Bool? = nil
    /// Set by the snapshot from `MapPresence`: true while the map counts the row as working, else
    /// the words for what it waits on. Neither set: the row's own activity decides, as before.
    var presenceWorking: Bool? = nil
    var presenceReason: String? = nil
    var isArchived = false
    var isExcluded = false
    var isRetired = false
    var isRunning = false
    var isHeadless = false
    var elapsed: Double = 0
    var live = false
    var cliPID: Int? = nil
    var recoverySeat: String? = nil
    var remoteControl = false
    var bridgeSessionId: String? = nil
    var recoveryEvidence: SessionRecoveryEvidence? = nil
    var account: String? = nil
    var cwd: String? = nil
    var accountLabel: String { ClaudeAccount(account ?? "default")?.label ?? "unknown" }

    var routeLine: String? {
        if let route = modelRoute, route.provider != .claude { return route.line }
        return Self.modelName(modelRoute?.model ?? model)
    }
    static func modelName(_ model: String?) -> String? {
        guard let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let identifier = model.hasPrefix("claude-") ? String(model.dropFirst(7)) : model
        let parts = identifier.split(separator: "-")
        guard let family = parts.first, parts.count > 1,
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return identifier }
        return family.capitalized + " " + parts.dropFirst().joined(separator: ".")
    }

    /// Named by the person for this session, not guessed from its work.
    var castSeat: String? = nil
    var castCategory: String {
        guard isAgent else { return DroneRegistry.assignedCategory(id: id, title: title, explicit: droneCategory) }
        return droneCategory.flatMap { WorkerCasting.generalists.contains($0) ? $0 : nil } ?? DroneRegistry.namedDrone(in: taskBrief) ?? WorkerCasting.category(of: taskBrief ?? title)
    }
    var displayTitle: String {
        isAgent ? agentTaskTitle : SessionTitle.display(title)
    }
    func updatedLabel(now: Date) -> String {
        "updated " + RelativeAge.label(since: lastActivityAt, now: now)
    }
    var sortRank: Int {
        if state == .waiting_on_user { return 0 }
        return activity(now: Date()) == .working ? 1 : 2
    }

    var isAgent: Bool { externalWorker == true || id.contains("/agent-") || id.hasPrefix("worker-") || id.hasPrefix("codex-") }
    var openSessionId: String { isAgent ? (parentId ?? id) : id }

    enum Activity: String {
        case working = "Working", waiting = "Waiting on you", idle = "Idle", done = "Done", stale = "Stale"
        var colour: Color {
            switch self {
            case .working: return DesignTokens.working
            case .waiting: return DesignTokens.waiting
            case .idle: return DesignTokens.idle
            case .done: return DesignTokens.done
            case .stale: return DesignTokens.stale
            }
        }
        /// Inbox answers and hook waiting signals share one presentation state.
        func resolving(waitingOnYou: Bool) -> Activity { self == .stale ? .stale : waitingOnYou ? .waiting : self }
        var symbol: String {
            switch self {
            case .working: return "circle.fill"
            case .waiting: return "pause.circle.fill"
            case .idle: return "circle"
            case .done: return "checkmark.circle"
            case .stale: return "exclamationmark.triangle"
            }
        }
    }
    func activity(now: Date, stale: Bool = false) -> Activity {
        if stale { return .stale }
        // Mid-turn by the process's own word, however long the transcript is silent.
        if (processBusy == true || runsCommand == true) && state != .waiting_on_user { return .working }
        // Its agents or command carry the turn on, whatever its own last state was.
        if waitingOn != nil { return .working }
        if state == .ended { return .done }
        if state == .waiting_on_user { return hasOpenQuestion ? .waiting : .idle }
        // Recent activity is a guess, for when the process says nothing.
        return now.timeIntervalSince(lastActivityAt) < 90 && (state == .thinking || state == .tool || (isRunning && processBusy != false)) ? .working : .idle
    }

    /// An agent mid-thought writes nothing. Without an end marker it stays this long, and says
    /// how long it has been quiet rather than claiming to work.
    static let quietAfter: TimeInterval = 600, quietLimit: TimeInterval = 1800
    func quietLabel(now: Date) -> String? {
        let age = now.timeIntervalSince(lastActivityAt)
        guard isAgent, externalWorker != true, agentOpen != true, state == .thinking, age >= Self.quietAfter else { return nil }
        return "Quiet \(Int(age / 60)) min"
    }
    /// The map's word for this row. A command left running is not the agent working.
    func mapLabel(_ activity: Activity) -> String {
        if activity != .stale {
            if presenceWorking == true { return actionSentence }
            if let presenceReason { return presenceReason }
        }
        if let quiet = quietLabel(now: Date()) { return quiet }
        if let waitingOn, activity != .stale, activity != .waiting { return waitingOn }
        if activity == .done { return "Finished" }
        if activity == .working { return actionSentence }
        // Justin, 8 Dec 2026: never a bare "idle"; say plainly that nothing explains the wait.
        return activity == .idle ? MapPresence.noReason : activity.rawValue
    }
    static let liveWindow: TimeInterval = 600

    func isLive(at now: Date) -> Bool {
        if isUnnamedOneShot && now.timeIntervalSince(lastActivityAt) >= Self.oneShotLinger { return false }
        return !isExcluded && !isArchived && (state != .ended || isRunning) && (hasOpenQuestion || ActiveSessionRule.isActive(lastActivity: lastActivityAt, running: isRunning || isOpenAgent(at: now), now: now))
    }
    /// The longest an unfinished agent stays without writing, in case its process died without
    /// the harness marking it finished.
    static let openAgentLimit: TimeInterval = 3 * 3600
    /// An agent the harness has not marked finished, quiet for less than `openAgentLimit`.
    func isOpenAgent(at now: Date) -> Bool {
        agentOpen == true && state != .ended && now.timeIntervalSince(lastActivityAt) < Self.openAgentLimit
    }
    /// How long an exited one-shot process stays on the map before it leaves.
    static let oneShotLinger: TimeInterval = 120
    /// Titles a process row gets when nothing names its work.
    static let unnamedProcessTitles: Set<String> = ["Claude CLI", "Codex exec"]
    /// A headless process (`claude -p`, a test harness, a helper call) that has exited,
    /// had no parent, no transcript title and no question. It did no work worth keeping on the map.
    var isUnnamedOneShot: Bool {
        processGone == true && !isRunning && isHeadless && parentId == nil && !isAgent
            && externalWorker != true && !hasOpenQuestion && Self.unnamedProcessTitles.contains(title)
    }
}

/// Shared last-known state for the sidebar, map cards and map list.
struct SessionActivityPresentation {
    var activity: LiveSession.Activity
    var lastActivityAt: Date?
    func timeLabel(now: Date) -> String {
        guard let lastActivityAt else { return "last seen time unknown" }
        return (activity == .stale ? "last seen " : "updated ") + RelativeAge.label(since: lastActivityAt, now: now)
    }
}

/// Public presentation data only. Recovery/loop evidence and raw observations stay in process.
struct SessionWireRow: Codable, Equatable, Sendable {
    var id: String
    var version: UInt64 = 0
    // Compatibility field. Clients derive age from startedAt without invalidating the cache.
    var elapsed: Double = 0
    var cliSessionId: String?
    var parentId: String?
    var mission: String?
    var modelRoute: ModelRoute?
    var model: String?
    var lastAction: String?
    var title: String
    var droneCategory: String?
    var state: LiveSession.State
    var tool: String?
    var pendingToolCall: LiveSession.ToolCall?
    var permissionRequested: Bool?
    var desktopNeedsUser: Bool?
    var permissionClearedAt: Date?
    var status: String
    var startedAt: Date
    var lastActivityAt: Date
    var isArchived: Bool
    var isExcluded: Bool
    var isRetired: Bool
    var isRunning: Bool
    var isHeadless: Bool
    var live: Bool
    var cliPID: Int?
    var recoverySeat: String?
    var remoteControl: Bool
    var bridgeSessionId: String?
    var account: String?
    var cwd: String?
    init(_ row: LiveSession) {
        id = row.id
        cliSessionId = row.cliSessionId
        parentId = row.parentId
        mission = row.mission
        modelRoute = row.modelRoute
        model = row.model
        lastAction = row.lastAction
        title = row.title
        droneCategory = row.isAgent ? row.castCategory : row.droneCategory
        state = row.state != .waiting_on_user || row.hasOpenQuestion ? row.state : row.waitingOn != nil ? .thinking : .idle
        tool = row.tool
        pendingToolCall = row.pendingToolCall
        permissionRequested = row.permissionRequested
        desktopNeedsUser = row.desktopNeedsUser == true ? row.hasOpenQuestion : row.desktopNeedsUser
        permissionClearedAt = row.permissionClearedAt
        status = row.status
        startedAt = row.startedAt
        lastActivityAt = row.lastActivityAt
        isArchived = row.isArchived
        isExcluded = row.isExcluded
        isRetired = row.isRetired
        isRunning = row.isRunning
        isHeadless = row.isHeadless
        live = row.live
        cliPID = row.cliPID
        recoverySeat = row.recoverySeat
        remoteControl = row.remoteControl
        bridgeSessionId = row.bridgeSessionId
        account = row.account
        cwd = row.cwd
    }
}

/// A reset replaces the client's map; subsequent events upsert by id/version and remove ids.
/// Clients discard envelopes older than their current version. Reconnect always starts at a reset.
struct SessionsWireSnapshot: Encodable, Sendable {
    var sessions: [SessionWireRow]
    var removed: [String] = []
    var version: UInt64 = 0
    var reset = true
    var castWork: [CastWorkEvent]?
    var readerError: String?
    private struct Metadata: Encodable {
        var removed: [String]
        var version: UInt64
        var reset: Bool
        var castWork: [CastWorkEvent]?
        var readerError: String?
    }
    func json(encodedSessions: [String]? = nil) throws -> String {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let rows = try encodedSessions ?? sessions.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        let metadata = Metadata(removed: removed, version: version, reset: reset, castWork: castWork, readerError: readerError)
        let tail = String(decoding: try encoder.encode(metadata), as: UTF8.self)
        // Fragments come only from JSONEncoder above or the actor's id/version cache.
        // Compose the array without re-encoding hundreds of unchanged ISO dates.
        return "{\"sessions\":[" + rows.joined(separator: ",") + "]," + tail.dropFirst()
    }
}

struct LiveSessionsSnapshot: Codable, Equatable, Sendable {
    var sessions: [LiveSession] = [] { didSet { if !replacingProgress { rebuildHierarchy() } } }
    private var replacingProgress = false
    private(set) var depths: [String: Int] = [:]
    private(set) var parentIDs: Set<String> = []
    private(set) var processOwners: [Int: String] = [:]
    private(set) var workingIDs = Set<String>()
    /// The map state of every row still shown. Dead rows are absent (MapPresence).
    private(set) var presence: [String: MapPresence.State] = [:]
    private var orderedLiveRows: [LiveSession] = []
    var castWork: [CastWorkEvent]? = nil
    var readerError: String? = nil
    var eventObservedAt: Date? = nil
    var live: [LiveSession] { sessions.filter(\.live) }
    func accountName(local: String?, cli: String?) -> String? {
        sessions.first { row in
            local.map { row.id == $0 } == true || cli.map { row.cliSessionId == $0 || row.id == $0 } == true
        }?.account
    }
    var breakdown: AgentBreakdown { AgentBreakdown(rows: rows) }
    var sessionCount: Int { breakdown.sessionCount }
    var agentCount: Int { breakdown.agentCount }
    var countLabel: String { breakdown.countLabel }
    enum CodingKeys: String, CodingKey { case sessions, castWork, readerError, eventObservedAt }
    init(sessions: [LiveSession] = [], castWork: [CastWorkEvent]? = nil, readerError: String? = nil, eventObservedAt: Date? = nil) {
        self.sessions = sessions; self.castWork = castWork; self.readerError = readerError; self.eventObservedAt = eventObservedAt
        rebuildHierarchy()
    }
    /// Removing internal evidence does not change ordering, liveness or ancestry.
    /// Reuse the prepared hierarchy instead of rebuilding it for every UI delivery.
    init(presentationOf source: Self) {
        func light(_ value: LiveSession) -> LiveSession {
            var row = value; row.recoveryEvidence = value.recoveryEvidence?.presentation; return row
        }
        sessions = source.sessions.map(light)
        orderedLiveRows = source.orderedLiveRows.map(light)
        depths = source.depths; parentIDs = source.parentIDs
        processOwners = source.processOwners; workingIDs = source.workingIDs; presence = source.presence
        castWork = source.castWork; readerError = source.readerError
    }
    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sessions: try value.decode([LiveSession].self, forKey: .sessions),
            castWork: try value.decodeIfPresent([CastWorkEvent].self, forKey: .castWork),
            readerError: try value.decodeIfPresent(String.self, forKey: .readerError),
            eventObservedAt: try value.decodeIfPresent(Date.self, forKey: .eventObservedAt))
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessions == rhs.sessions && lhs.castWork == rhs.castWork
            && lhs.readerError == rhs.readerError && lhs.eventObservedAt == rhs.eventObservedAt
            && lhs.workingIDs == rhs.workingIDs
    }
    private mutating func rebuildHierarchy() {
        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        parentIDs = Set(sessions.lazy.filter(\.live).compactMap(\.parentId))
        processOwners = Dictionary(sessions.compactMap { row in row.cliPID.map { ($0, row.id) } }, uniquingKeysWith: { first, _ in first })
        depths = [:]
        for row in sessions {
            var parent = row.parentId, seen: Set<String> = [row.id], depth = 0
            while let id = parent, seen.insert(id).inserted, let owner = byID[id], owner.live {
                depth += 1; parent = owner.parentId
            }
            depths[row.id] = depth
        }
        rebuildLiveRows(live, now: Date())
    }

    /// A progress append preserves ancestry and membership. Keep the prepared
    /// indices and only reorder the live rows whose activity can have changed.
    mutating func replaceProgress(_ updated: [LiveSession], ids: Set<String>, now: Date) {
        guard updated.count == sessions.count,
              !zip(sessions, updated).contains(where: { old, new in
                  old.id != new.id || (ids.contains(old.id) && (old.parentId != new.parentId || old.live != new.live || old.cliPID != new.cliPID))
              }) else { sessions = updated; return }
        // Presence rewrites rows and drops dead ones, so judge again from the published rows.
        replacingProgress = true; sessions = updated; replacingProgress = false
        rebuildLiveRows(live, now: now)
    }

    private mutating func rebuildLiveRows(_ candidates: [LiveSession], now: Date) {
        presence = MapPresence.states(candidates, now: now)
        let reasons = MapPresence.reasons(candidates, states: presence)
        let live: [LiveSession] = candidates.compactMap { value in
            guard let state = presence[value.id] else { return nil }
            var row = value
            row.presenceWorking = state == .working ? true : nil
            row.presenceReason = reasons[row.id]
            switch state {
            case .working, .waitingOnYou: break
            case .finished: row.state = .ended; row.waitingOn = nil
            default: row.waitingOn = reasons[row.id] ?? state.words; row.status = row.waitingOn ?? state.words
            }
            return row
        }
        workingIDs = Set(live.filter { $0.activity(now: now) == .working }.map(\.id))
        func rank(_ row: LiveSession) -> Int { row.state == .waiting_on_user ? 0 : row.activity(now: now) == .working ? 1 : 2 }
        let active = live.sorted {
            let left = rank($0), right = rank($1)
            if left != right { return left < right }
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.id < $1.id
        }
        let ids = Set(active.map(\.id))
        let children = Dictionary(grouping: active.filter { $0.parentId != nil }, by: { $0.parentId! })
        var result: [LiveSession] = [], seen = Set<String>()
        func walk(_ row: LiveSession) {
            guard seen.insert(row.id).inserted else { return }
            result.append(row)
            (children[row.id] ?? []).forEach(walk)
        }
        active.filter { $0.parentId == nil || !ids.contains($0.parentId!) }.forEach(walk)
        orderedLiveRows = result
    }
    var rows: [LiveSession] { orderedLiveRows }
    func rows(collapsed: Set<String>) -> [LiveSession] {
        guard !collapsed.isEmpty else { return orderedLiveRows }
        var hidden = Set<String>(), result: [LiveSession] = []
        for row in orderedLiveRows {
            if let parent = row.parentId, hidden.contains(parent) { hidden.insert(row.id); continue }
            result.append(row)
            if collapsed.contains(row.id) { hidden.insert(row.id) }
        }
        return result
    }
    func depth(of row: LiveSession) -> Int { depths[row.id] ?? 0 }
    var visibleRows: [LiveSession] { rows }
    var overflow: Int { 0 }

    func json() throws -> String {
        try SessionsWireSnapshot(sessions: sessions.map { SessionWireRow($0) }, castWork: castWork, readerError: readerError).json()
    }

    /// Membership and activity come only from LiveSessions. Routing enriches the fixed seats/hops.
    func applying(to flow: RoutingFlowSnapshot) -> RoutingFlowSnapshot {
        var result = flow
        result.sources = Dictionary(uniqueKeysWithValues: live.map { row in
            var source = flow.sources[row.id] ?? SessionSource(id: row.id, title: row.title, section: nil)
            source.title = row.displayTitle
            source.isRunning = row.isRunning || row.activity(now: Date()) == .working
            source.lastActivityAt = row.lastActivityAt
            source.status = row.waitingOn ?? (row.hasOpenQuestion ? "Waiting on you" : (row.isRetired ? "retired seat · " + row.status : row.status))
            source.isRetired = row.isRetired
            source.isArchived = false
            source.isHeadless = row.isHeadless
            source.account = row.account
            source.parentID = row.parentId
            source.droneCategory = row.isAgent ? row.castCategory : row.droneCategory
            return (row.id, source)
        })
        result.hops = result.hops.filter { $0.partyID.map { result.sources[$0] != nil } == true }
        return result
    }
}

/// The Agents hierarchy is the sole membership and count source for both surfaces.
struct AgentBreakdown {
    let rows: [LiveSession]
    var sessionCount: Int { rows.filter { $0.parentId == nil }.count }
    var agentCount: Int { rows.count - sessionCount }
    /// "3 working · 1 waiting on you · 2 waiting", by the same rules that decide who is shown.
    var countLabel: String {
        let now = Date(), states = MapPresence.states(rows, now: now)
        return MapPresence.countLabel(rows.compactMap { states[$0.id] })
    }
    static func activity(_ row: LiveSession, now: Date, stale: Bool = false, waiting: Bool = false) -> LiveSession.Activity {
        row.activity(now: now, stale: stale).resolving(waitingOnYou: waiting)
    }
}

enum SessionStatusSentence {
    /// Whole words, IDs and numbers survive shortening intact.
    static func shortened(_ sentence: String, limit: Int) -> String {
        let words = sentence.split(whereSeparator: \.isWhitespace)
        var result = ""
        for word in words {
            let next = result.isEmpty ? String(word) : result + " " + word
            if next.count > limit { return result.isEmpty ? String(word) : result + "…" }
            result = next
        }
        return result
    }

    static func make(tool: String?, input: [String: Any] = [:], assistant: String = "", fallback: String = "", failed: Bool = false) -> String {
        func value(_ key: String) -> String? {
            (input[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        let file = (value("file_path") ?? value("path")).map { ($0 as NSString).lastPathComponent }
        if failed {
            // A connector's tool name carries its id; name the service instead.
            let name = tool.map { $0.hasPrefix("mcp__") ? connector($0, input: [:]) : $0 } ?? "Tool"
            if let file { return shortened(name + " failed on " + file, limit: 80) }
            // Shell arguments and result bodies may contain credentials; report only the program.
            let program = (value("command") ?? "").split(whereSeparator: \.isWhitespace)
                .first(where: { !$0.contains("=") }).map { ($0 as NSString).lastPathComponent }
            let safe = program.flatMap { word in
                word.count <= 24 && word.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) }
                    && !["token", "secret", "password", "key"].contains(where: word.lowercased().contains) ? word : nil
            }
            return name + " failed" + (safe.map { ": " + $0 } ?? "")
        }
        let fallbackAction = fallback.isEmpty ? (assistant.isEmpty ? "Thinking" : assistant) : fallback
        let sentence: String
        if let description = value("description") { sentence = description }
        else {
            switch tool {
            case "Bash": sentence = bash(value("command") ?? "") ?? fallbackAction
            case "Edit", "Write", "MultiEdit": sentence = file.map { "Editing " + $0 } ?? fallbackAction
            case "Read": sentence = file.map { "Reading " + $0 } ?? fallbackAction
            case "Grep": sentence = value("pattern").map { "Searching for " + $0 } ?? fallbackAction
            case "Glob": sentence = value("pattern").map { "Finding " + $0 } ?? fallbackAction
            case "SendMessage":
                let recipient = input["to"] as? [String: Any] ?? input["recipient"] as? [String: Any]
                let name = recipient?["name"] as? String ?? value("recipient_name") ?? value("name")
                let target = value("to") ?? value("recipient")
                sentence = "Messaging " + (name ?? target.flatMap { $0.count <= 12 ? $0 : nil } ?? "another session")
            case "Agent", "Task": sentence = fallbackAction
            case "WebFetch": sentence = value("url").flatMap { URL(string: $0)?.host }.map { "Reading " + $0 } ?? fallbackAction
            case "WebSearch": sentence = value("query").map { "Searching the web for " + $0 } ?? fallbackAction
            case let name? where name.hasPrefix("mcp__"): sentence = connector(name, input: input)
            default:
                sentence = UserFacingText.task(assistant).split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? (fallback.isEmpty ? "Thinking" : fallback)
            }
        }
        // Justin, 8 Dec 2026: no codes in statuses. Ids, hashes and connector UUIDs never show.
        let clean = sentence.split(whereSeparator: \.isWhitespace).filter { !isCode(String($0)) }.joined(separator: " ")
        return shortened(clean.isEmpty ? "Thinking" : clean, limit: 80)
    }
    /// A UUID, a hash, a long id or a Slack-style channel id: never words a person reads.
    static func isCode(_ word: String) -> Bool {
        let core = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard core.count >= 8 else { return false }
        if core.range(of: "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}", options: .regularExpression) != nil { return true }
        let digits = core.filter(\.isNumber).count, letters = core.filter(\.isLetter).count
        if core.allSatisfy(\.isHexDigit) && digits > 0 && core.count >= 12 { return true }
        if digits >= 2 && letters >= 2 && !core.contains(where: { $0 == " " }) {
            // Mixed letters and digits with no lower-case word shape: C01ABC2DEF3, abc123def456gh.
            if core == core.uppercased() && core.count >= 9 { return true }
            if core.count >= 16 { return true }
        }
        return false
    }
    /// An MCP tool as a verb and a service, plus the human target when the input names one.
    /// "mcp__<uuid>__notion-fetch" reads "Reading Notion", never the connector's id.
    static func connector(_ tool: String, input: [String: Any]) -> String {
        let parts = tool.components(separatedBy: "__")
        let action = (parts.last ?? "").lowercased(), server = parts.dropFirst().first?.lowercased() ?? ""
        let words = Set(action.components(separatedBy: CharacterSet(charactersIn: "-_.")).filter { !$0.isEmpty })
        let has: (String...) -> Bool = { keys in keys.contains { key in words.contains(key) || action.contains(key) } }
        let service: String
        if has("notion") { service = "Notion" }
        else if has("slack") { service = "Slack" }
        else if has("hubspot", "crm") { service = "HubSpot" }
        else if has("canvas") { service = "a Braze canvas" }
        else if has("campaign") && !has("hubspot") { service = "a Braze campaign" }
        else if has("segment", "content_block", "email_template", "catalog") { service = "Braze" }
        else if server.contains("braze") { service = "Braze" }
        else if server == "orbit" || action.hasPrefix("orbit_") { service = "Orbit" }
        else if server.contains("chrome") || server.contains("browser") { service = "the browser" }
        else if server.contains("computer-use") { service = "an app" }
        else if has("linear", "issue") { service = "Linear" }
        else if has("stripe") { service = "Stripe" }
        else if has("figma", "figjam") { service = "Figma" }
        else if has("datadog") { service = "Datadog" }
        else if has("cell", "notebook") { service = "Hex" }
        else if has("calendar", "event") { service = "the calendar" }
        else if has("thread", "draft", "gmail") { service = "Gmail" }
        else if has("file", "drive") { service = "Google Drive" }
        else if !server.isEmpty && !isCode(server) && server.count <= 20 && server.allSatisfy({ $0.isLetter || $0 == "-" }) { service = server.replacingOccurrences(of: "-", with: " ").capitalized }
        else { service = "" }
        let verb: String
        if has("search", "query", "find") { verb = "Searching" }
        else if has("get", "read", "fetch", "list", "view", "export", "download") { verb = "Reading" }
        else if has("create", "update", "edit", "write", "upsert", "add", "save", "set", "replace", "upload", "publish") { verb = "Updating" }
        else if has("send", "post", "reply", "schedule") { verb = "Sending to" }
        else if has("run", "execute", "trigger") { verb = "Running" }
        else { verb = "Using" }
        guard !service.isEmpty else { return "Using a connector" }
        var sentence = verb + " " + service
        // The human target, when the input names one; a raw id never counts.
        for key in ["title", "page_title", "name", "canvas_name", "channel_name", "file_name", "filename", "subject", "query"] {
            guard let raw = input[key] as? String else { continue }
            let target = raw.split(whereSeparator: \.isWhitespace).filter { !isCode(String($0)) }.joined(separator: " ")
            guard target.count >= 2, target.count <= 60, !target.contains("://") else { continue }
            sentence += ": " + target
            break
        }
        return sentence
    }
    static let plumbing: Set<String> = ["cd", "ls", "cat", "echo", "pwd", "source", ".", "export", "set", "true", "false", "sleep", "head", "tail", "wc", "printf", "pushd", "popd", "builtin", "unset", "test", "[", "grep", "sed", "awk", "sort", "uniq", "cut", "tr", "xargs", "tee", "which", "command", "env", "date"]
    /// A shell step that only moves around or prints: it never describes the work.
    static func isPlumbing(_ step: String) -> Bool {
        guard let first = step.split(whereSeparator: \.isWhitespace).first(where: { !$0.contains("=") }) else { return true }
        if first.first?.isNumber == true || first.hasPrefix(">") || first.hasPrefix("<") { return true }
        return plumbing.contains((String(first) as NSString).lastPathComponent)
    }
    /// Read only a small, unquoted command prefix. Arguments never become activity text.
    static func bash(_ command: String) -> String? {
        // "cd repo && swift test" is about the test, not the cd. Skip shell plumbing to the first
        // step that says something; a line that is only plumbing says nothing (8 Dec: "Running cd").
        let steps = command.components(separatedBy: CharacterSet(charactersIn: ";|&\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if steps.count > 1 || steps.first.map(isPlumbing) == true {
            guard let step = steps.first(where: { !isPlumbing($0) }) else { return nil }
            return bash(step)
        }
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        func safe(_ word: String) -> Bool {
            let lower = word.lowercased()
            return word.count <= 24 && !word.contains("=") && !word.contains(":")
                && !word.contains(where: { "\"'`;|&$()<>".contains($0) })
                && !["token", "key", "secret", "password", "bearer"].contains(where: lower.contains)
        }
        guard let start = words.firstIndex(where: { !$0.contains("=") }) else { return nil }
        let program = (words[start] as NSString).lastPathComponent
        guard safe(program), !program.hasPrefix("-") else { return nil }
        if program == "say.sh" { return "Speaking" }
        let arguments = Array(words.dropFirst(start + 1))
        // A visible test selector is useful, but never copy arbitrary shell arguments.
        let isTest = arguments.prefix(2).contains("test") || ["pytest", "jest", "vitest"].contains(program)
        if isTest {
            if let flag = arguments.firstIndex(where: { ["--filter", "-k", "--testNamePattern"].contains($0) }),
               arguments.indices.contains(flag + 1), safe(arguments[flag + 1]) {
                return "Running tests: " + arguments[flag + 1]
            }
            if let selector = arguments.first(where: { $0.hasPrefix("--filter=") }),
               let filter = selector.split(separator: "=", maxSplits: 1).last.map(String.init), safe(filter) {
                return "Running tests: " + filter
            }
            if ["pytest", "jest", "vitest"].contains(program), let target = arguments.first,
               !target.hasPrefix("-"), safe(target) {
                return "Running tests: " + (target as NSString).lastPathComponent
            }
        }
        if program == "xcodebuild", let selector = arguments.first(where: { $0.hasPrefix("-only-testing:") }) {
            let filter = String(selector.dropFirst("-only-testing:".count))
            if safe(filter) { return "Running tests: " + filter }
        }
        if let subcommand = arguments.first, safe(subcommand), !subcommand.hasPrefix("-"), !subcommand.contains("/") {
            return "Running " + program + " " + subcommand
        }
        return "Running " + program
    }

}

actor LiveSessions {
    static let shared = LiveSessions(reader: .shared)
    private let home: URL
    private let reader: RoutingFlowReader
    private let tailRetention: TimeInterval
    private var sessions: [String: LiveSession] = [:]
    private var castWork: [CastWorkEvent] = []
    private var latestCastWork: [String: CastWorkEvent] = [:]
    private var readerError: String?
    private var desktopGeneration: UInt64 = 0
    private var desktopCache: (generation: UInt64, records: [RoutingFlowReader.Record])?
    private var eventObservedAt: Date?
    private struct Tail {
        var identity: UInt64
        var offset: UInt64
        var partial = Data()
        var discarding = false
        var sessionID = ""
        var lastLiveAt = Date.distantPast
    }
    private var tails: [String: Tail] = [:]
    // Evict buffers, not append positions. A full reconciliation must never replay an
    // unchanged history just because more than 256 sessions have been seen.
    private var checkpoints: [String: Tail] = [:]
    private struct ReadStamp: Equatable {
        var inode: UInt64; var size: UInt64; var modified: Date; var sessionID: String
    }
    private var readStamps: [String: ReadStamp] = [:]
    private struct NameStamp: Equatable { let inode: UInt64; let size: UInt64 }
    private var inspectedNames: [String: NameStamp] = [:]
    private struct TranscriptCursor {
        var inode: UInt64
        var size: UInt64
        var modified: Date
        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_size >= 0 else { return nil }
            inode = info.st_ino; size = UInt64(info.st_size)
            modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        }
    }
    private var transcriptStats: [String: TranscriptCursor] = [:]
    /// Transcripts opened by the refresh in progress, and the last refresh's totals.
    private let reads = SessionReads()
    private(set) var lastReads = SessionReads.Count()
    private var recordReads = 0
    /// The seven-day window's membership as of the last metadata cycle, and when it next shrinks.
    private var window: UInt64 = 0
    private var ageOut: Date?
    private var processTask: Task<Void, Never>?
    private var windowVisible = false
    private var observedProcesses: [SessionProcess] = []
    private var lastProcessPoll = Date.distantPast
    private var auditTask: Task<Void, Never>?
    private var auditCounters: [String: Int] = [:]
    private var pendingRefreshReasons = Set<String>()
    private var expiryDeadline: Date?
    private(set) var publishCount = 0

    private func countAudit(_ reason: String, by count: Int = 1) {
        if auditAppends { auditCounters[reason, default: 0] += count }
    }
    private func reportAudit() {
        let keys = Set(auditCounters.keys).union(["refresh", "publish_attempt", "publish_changed", "metadata_cycle", "deadline", "file_event", "process_poll"])
        let counters = keys.sorted().map { "\($0)=\(auditCounters[$0, default: 0])" }.joined(separator: " ")
        NSLog("[LiveLayerAudit] window_s=60 %@", counters)
        auditCounters.removeAll(keepingCapacity: true)
    }
    func setWindowVisible(_ visible: Bool) async {
        windowVisible = visible
        await SessionProcessProbe.shared.setLiveAndVisible(visible && !managedProcessIDs.isEmpty)
    }
    private func pollProcesses(now: Date) async {
        await recheckWindow()
        let active = windowVisible && !managedProcessIDs.isEmpty
        guard now.timeIntervalSince(lastProcessPoll) >= SessionProcessProbe.interval(liveAndVisible: active) else { return }
        lastProcessPoll = now
        await SessionProcessProbe.shared.setLiveAndVisible(active)
        countAudit("process_poll")
        let next = await processProvider()
        guard next != observedProcesses else { return }
        observedProcesses = next
        metadataDirty = true; metadataUrgent = true
        scheduleRefresh(reason: "process_set")
    }
    /// Time alone ages a session out, and an exception file can change without any session file
    /// changing. Cheap when nothing moved: three stats and a date comparison.
    func recheckWindow() async {
        let version = await windowVersion()
        ageOut = await reader.nextAgeOut
        if version != window { scheduleRefresh(reason: "window") }
    }
    private func windowVersion() async -> UInt64 {
        for index in accountIndexes.values { _ = index.files(cliIDs: []) }
        return await reader.windowVersion()
    }
    private let supportsProcessPolling: Bool
    private let processProvider: @Sendable () async -> [SessionProcess]
    private var processTitles: [String: String] = [:]
    private var processSessionTitles: [String: String] = [:]
    /// Titles, working folders and last activity for a person's own Codex sessions, read from
    /// their rollouts (bounded; see CodexRollouts). Workers owned by another session are skipped.
    private let codexRollouts = CodexRollouts()
    private var processHeadless: [String: Bool] = [:]
    private var agentOwners: [String: String] = [:]
    private var directoryAgentIDs = Set<String>()
    private var managedProcessIDs = Set<String>()
    private var transcriptTitles: [String: String] = [:]
    private var promptSummaries: [String: String] = [:]
    private var firstBriefs: [String: String] = [:]
    private var desktopTitles: [String: String] = [:]
    private var lastDesktopRecords: [String: RoutingFlowReader.Record] = [:]
    private var launchTitles: [String: String] = [:]
    private var launchRequests: [String: String] = [:]
    private var stoppedLaunches = Set<String>()
    private var launchParents: [String: String] = [:]
    private var launchMissions: [String: String] = [:]
    private var permissionPreTools: [String: (call: LiveSession.ToolCall, at: Date)] = [:]
    private var outputStamps: [String: Date] = [:]
    private var launchAccounts: [String: String] = [:]
    private var accountIndexes: [String: SessionFileIndex] = [:]
    private var accountCursors: [String: UInt64] = [:]
    private var metadataDirty = true
    /// False when only desktop records changed. The desktop app rewrites them every few
    /// seconds while anything runs, so those rebuilds are paced; everything else is not.
    private var metadataUrgent = true
    private var pacedMetadata: Task<Void, Never>?
    static let recordPace: TimeInterval = 3
    static let quietAgent = LiveSession.quietLimit + 120
    private(set) var metadataCycles = 0
    /// Agent id to the agent that started it, for layers two and below.
    private var agentStarters: [String: String] = [:]
    private var lastMetadataRefresh = Date.distantPast
    private var cachedCLIOwners: [String: String] = [:]
    private var cachedAccounts: [String] = []
    private var lastCandidates = Set<String>()
    private var snapshotTitles: [String: (title: String, category: String?, display: String)] = [:]
    private var attentionRecords: [String: RoutingFlowReader.Record] = [:]
    private(set) var refreshTimings: [Double] = []
    private(set) var transcriptFilesProcessed = 0

    func recordLaunched(_ record: LaunchedSession) async {
        launchTitles[record.sessionId] = record.title
        launchRequests[record.sessionId] = record.requestId
        launchParents[record.sessionId] = record.parent
        launchMissions[record.sessionId] = record.mission
        launchAccounts[record.sessionId] = record.account
        if sessions[record.sessionId] == nil {
            sessions[record.sessionId] = LiveSession(id: record.sessionId, cliSessionId: record.sessionId,
                parentId: record.parent, mission: record.mission, modelRoute: record.modelRoute, title: record.title, state: .thinking, status: "Starting", startedAt: record.startedAt,
                lastActivityAt: record.startedAt, isHeadless: true)
        }
        if (record.modelRoute == nil || record.modelRoute?.provider == .claude), sessions[record.sessionId]?.recoveryEvidence == nil {
            var evidence = SessionRecoveryEvidence(); evidence.permissionMode = record.permissionMode ?? "acceptEdits"
            sessions[record.sessionId]?.recoveryEvidence = evidence
        }
        let resolvedTitle = title(for: record.sessionId)
        sessions[record.sessionId]?.title = resolvedTitle
        sessions[record.sessionId]?.parentId = record.parent
        sessions[record.sessionId]?.mission = record.mission
        sessions[record.sessionId]?.account = record.account
        sessions[record.sessionId]?.modelRoute = record.modelRoute
        await publish(now: Date())
    }
    func markStopped(_ cliID: String) async {
        for key in sessions.keys where key == cliID || sessions[key]?.cliSessionId == cliID {
            sessions[key]?.state = .ended; sessions[key]?.isRunning = false
            sessions[key]?.recoveryEvidence = SessionRecoveryEvidence()
            sessions[key]?.recoveryEvidence?.intentionallyStopped = true
            sessions[key]?.pendingToolCall = nil; sessions[key]?.permissionRequested = nil; sessions[key]?.desktopNeedsUser = nil; sessions[key]?.desktopQuestion = nil
            sessions[key]?.permissionClearedAt = Date(); sessions[key]?.status = "Done"
            signalAt[key] = Date()
        }
        await publish(now: Date())
    }
    private func title(for id: String, cli: String? = nil) -> String {
        knownTitle(for: id, cli: cli) ?? "Work in progress"
    }
    /// A real name only: never a placeholder, so an unknown hook can't invent a card.
    /// A headless worker never takes its title from prompt text (`prompt: false`).
    private func knownTitle(for id: String, cli: String? = nil, prompt: Bool = true) -> String? {
        processTitles[id] ?? transcriptTitles[id] ?? desktopTitles[id] ?? processSessionTitles[id] ?? launchTitles[cli ?? id]
            ?? (prompt ? promptSummaries[id] : nil)
    }
    private func readTitle(_ raw: [String: Any], id: String) {
        let type = raw["type"] as? String ?? ""
        let name = raw["aiTitle"] as? String ?? raw["agentName"] as? String ?? raw["customTitle"] as? String
            ?? (["summary", "ai-title", "agent-name", "custom-title", "rename", "title", "name"].contains(type)
                ? (raw["summary"] as? String ?? raw["title"] as? String ?? raw["name"] as? String) : nil)
        if let name, SessionTitle.isMeaningful(name) { transcriptTitles[id] = SessionTitle.plain(name) }
        let message = raw["message"] as? [String: Any] ?? [:]
        // Untimed user text may name a session, but never establish freshness.
        if promptSummaries[id] == nil, type == "user" {
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if !text.isEmpty, !text.contains("<task-notification>"), raw["isMeta"] as? Bool != true,
               !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
                promptSummaries[id] = SessionTitle.promptSummary(text)
                firstBriefs[id] = SessionLoopEvidence.clip(text, bytes: 20_480)
                if sessions[id]?.recoveryEvidence == nil { sessions[id]?.recoveryEvidence = SessionRecoveryEvidence() }
                if sessions[id]?.recoveryEvidence?.loop == nil { sessions[id]?.recoveryEvidence?.loop = SessionLoopEvidence() }
                if sessions[id]?.recoveryEvidence?.loop?.brief == nil { sessions[id]?.recoveryEvidence?.loop?.setBrief(text) }
            }
        }
        let resolved = title(for: id, cli: sessions[id]?.cliSessionId)
        sessions[id]?.title = resolved
    }
    /// Index names once using bounded chunks, then the normal append cursor handles renames.
    /// Status still tails only 64 KB; a first prompt/title may be much earlier in a long transcript.
    private static let recoveryMarkers = ["update_plan", "TodoWrite", "run_in_background", "tool_result", "task-notification", "overnight plan", "Overnight plan", "overnight_plan"].map { Data($0.utf8) }
    private static let conversationMarkers = ["assistant", "user"].map { Data(("\"" + $0 + "\"").utf8) }
    private static let titleMarkers: [Data] = ["aiTitle", "agentName", "customTitle", "\"summary\"", "\"title\"", "\"name\"", "ai-title", "agent-name", "custom-title", "agentId", "agent_id"].map { Data($0.utf8) }
    private func indexTitle(_ url: URL, id: String) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        reads.transcript(url.path)
        defer { try? file.close() }
        var partial = Data(), skipping = false
        while let chunk = try? file.read(upToCount: 65_536), !chunk.isEmpty {
            partial.append(chunk)
            while let newline = partial.firstIndex(of: 10) {
                let line = Data(partial[..<newline]); partial.removeSubrange(...newline)
                if skipping { skipping = false; continue }
                // Cold scans retain genuine conversation state even if ledger records have
                // pushed the last turn out of the bounded tail. Loop analysis still uses the tail.
                let recoveryLine = Self.recoveryMarkers.contains(where: { line.range(of: $0) != nil })
                let conversationLine = Self.conversationMarkers.contains { line.range(of: $0) != nil }
                guard promptSummaries[id] == nil || recoveryLine || conversationLine || Self.titleMarkers.contains(where: { line.range(of: $0) != nil }) else { continue }
                if let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                    readTitle(raw, id: id); readAgentOwnership(raw, id: id)
                    if recoveryLine || conversationLine, sessions[id] != nil, let stamped = date(raw["timestamp"]) {
                        var evidence = sessions[id]?.recoveryEvidence ?? SessionRecoveryEvidence()
                        evidence.observe(raw, at: stamped, includeLoop: false)
                        sessions[id]?.recoveryEvidence = evidence
                        if evidence.turnEnded && !evidence.exited {
                            let previous = sessions[id]?.lastTurnEndedAt ?? .distantPast
                            sessions[id]?.lastTurnEndedAt = max(previous, stamped)
                        }
                    }
                }
            }
            if partial.count > 1_048_576 { partial = Data(); skipping = true }
        }
    }
    private var signalAt: [String: Date] = [:]
    private var assistantSentences: [String: String] = [:]
    private struct CastEvidence {
        var type: String?
        var description: String?
        var explicit: String?
        var tools = Set<String>()
        /// A worker's brief, its first tool calls, and whether what it was sent to do is known yet.
        var prompt: String?
        var firstTools = Set<String>()
        var toolCalls = 0
        var briefed = false
        mutating func used(_ tool: String) {
            guard toolCalls < WorkerCasting.toolLimit else { return }
            toolCalls += 1; firstTools.insert(String(tool.prefix(120)))
        }
    }
    /// A worker keeps its face for its whole run.
    private var castDecided: [String: String] = [:]
    private func workerCategory(for row: LiveSession) -> String {
        if let decided = castDecided[row.id] { return decided }
        let evidence = castEvidence[row.id] ?? CastEvidence()
        if let explicit = evidence.explicit?.lowercased(), WorkerCasting.generalists.contains(explicit) { return explicit }
        let known = evidence.description ?? (row.title == "Agent" ? nil : row.title)
        // A brief that names its drone ("Pulsar: …", "You are Nova") gets that drone's face.
        if let named = DroneRegistry.namedDrone(in: known) ?? DroneRegistry.namedDrone(in: evidence.prompt) { return named }
        if known == nil, evidence.prompt == nil, let shown = row.droneCategory, WorkerCasting.generalists.contains(shown) { return shown }
        let choice = WorkerCasting.choose(.init(description: known, prompt: evidence.prompt, type: evidence.type, tools: evidence.firstTools))
        if evidence.briefed, choice.clear || evidence.toolCalls >= WorkerCasting.toolLimit { castDecided[row.id] = choice.category }
        return choice.category
    }
    private var castEvidence: [String: CastEvidence] = [:]
    private struct CategoryKey: Hashable {
        let id: String, title: String, type: String?, description: String?, tools: Set<String>, explicit: String?
    }
    /// Keyword matching is pure; refreshes repeat it for every record, so cache by input.
    private var categoryCache: [CategoryKey: String] = [:]
    private func category(for row: LiveSession, explicit: String? = nil) -> String {
        if row.isAgent { return workerCategory(for: row) }
        let evidence = castEvidence[row.id] ?? CastEvidence()
        let key = CategoryKey(id: row.id, title: row.title, type: evidence.type, description: evidence.description,
                              tools: evidence.tools, explicit: explicit ?? evidence.explicit)
        if let hit = categoryCache[key] { return hit }
        let value = DroneRegistry.assignedCategory(id: row.id, title: row.title,
            type: evidence.type, description: evidence.description,
            toolMix: evidence.tools.sorted(), explicit: explicit ?? evidence.explicit)
        if categoryCache.count >= 4096 { categoryCache.removeAll(keepingCapacity: true) }
        categoryCache[key] = value
        return value
    }
    private var watcher: SessionFileEvents?
    private var debounce: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<LiveSessionsSnapshot>.Continuation] = [:]
    private var lastPublished = LiveSessionsSnapshot()
    private var lastUIPublished = LiveSessionsSnapshot()
    private var pendingUI: LiveSessionsSnapshot?
    private var uiTask: Task<Void, Never>?
    private var lastUIAt = -Double.infinity
    private let uiProgressInterval: TimeInterval = 3

    private func urgentUIChange(_ next: LiveSessionsSnapshot) -> Bool {
        guard next.readerError == lastUIPublished.readerError,
              next.sessions.count == lastUIPublished.sessions.count,
              next.workingIDs == lastUIPublished.workingIDs else { return true }
        for (row, old) in zip(next.sessions, lastUIPublished.sessions) {
            if row.id != old.id || row.state != old.state || row.tool != old.tool
                || row.title != old.title || row.parentId != old.parentId || row.mission != old.mission
                || row.model != old.model || row.lastAction != old.lastAction || row.taskBrief != old.taskBrief
                || row.account != old.account || row.modelRoute != old.modelRoute || row.startedAt != old.startedAt
                || row.live != old.live || row.isRunning != old.isRunning || row.cliPID != old.cliPID
                || row.processBusy != old.processBusy || row.runsCommand != old.runsCommand
                || row.isHeadless != old.isHeadless || row.remoteControl != old.remoteControl
                || row.recoverySeat != old.recoverySeat || row.isArchived != old.isArchived
                || row.isExcluded != old.isExcluded || row.isRetired != old.isRetired
                || row.briefedAt != old.briefedAt || row.handedBackAt != old.handedBackAt
                || row.hasPendingAttention != old.hasPendingAttention || row.hasOpenQuestion != old.hasOpenQuestion { return true }
            if row.state == .waiting_on_user && row.pendingToolCall != old.pendingToolCall { return true }
        }
        return false
    }
    /// Tool progress may wait three seconds; attention, identity and lifecycle edges cannot.
    private func enqueueUI(_ value: LiveSessionsSnapshot, force: Bool) {
        if force || urgentUIChange(value) || ProcessInfo.processInfo.systemUptime - lastUIAt >= uiProgressInterval {
            uiTask?.cancel(); uiTask = nil; pendingUI = nil
            deliverUI(value)
            return
        }
        pendingUI = value
        guard uiTask == nil else { return }
        let delay = max(0, uiProgressInterval - (ProcessInfo.processInfo.systemUptime - lastUIAt))
        uiTask = Task { [weak self] in
            do { try await SafeSleep.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.deliverPendingUI()
        }
    }
    private func deliverPendingUI() {
        uiTask = nil
        guard let value = pendingUI else { return }
        pendingUI = nil; deliverUI(value)
    }
    private func deliverUI(_ value: LiveSessionsSnapshot) {
        // Strip evidence once at delivery, not for every superseded progress value.
        var presentation = uiSnapshot(value)
        var comparable = presentation; comparable.eventObservedAt = nil
        guard comparable != lastUIPublished else { return }
        presentation.eventObservedAt = value.eventObservedAt
        lastUIPublished = comparable; lastUIAt = ProcessInfo.processInfo.systemUptime
        countAudit("ui_delivery")
        for listener in listeners.values { listener.yield(presentation) }
    }
    private var broadcaster: SSEBroadcaster?
    private var wireRows: [String: SessionWireRow] = [:]
    private var wireVersion: UInt64 = 0
    private var cachedSessionsJSON: String?
    private var cachedWireRows: [String: (version: UInt64, json: String)] = [:]
    private(set) var wireRowEncodingCount = 0
    private func encodedWireRows(_ rows: [SessionWireRow]) throws -> [String] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try rows.map { row in
            if let cached = cachedWireRows[row.id], cached.version == row.version { return cached.json }
            let json = String(decoding: try encoder.encode(row), as: UTF8.self)
            cachedWireRows[row.id] = (row.version, json); wireRowEncodingCount += 1
            return json
        }
    }
    private var pendingWireIDs = Set<String>()
    private var removedWireIDs = Set<String>()
    private var wireTask: Task<Void, Never>?
    private var lastBroadcast = -Double.infinity
    private(set) var wireEncodingCount = 0
    private(set) var sessionsBroadcastCount = 0

    /// HTTP requests and SSE reconnects share a lazy, invalidated-on-change encoding.
    func sessionsJSON() throws -> String {
        if let cachedSessionsJSON { return cachedSessionsJSON }
        let rows = wireRows.values.sorted { $0.id < $1.id }
        let value = try SessionsWireSnapshot(sessions: rows,
            version: wireVersion, castWork: lastPublished.castWork, readerError: lastPublished.readerError)
            .json(encodedSessions: encodedWireRows(rows))
        cachedSessionsJSON = value; wireEncodingCount += 1
        return value
    }

    private func updateWire(_ snapshot: LiveSessionsSnapshot, changedIDs: Set<String>?) -> Bool {
        let incremental = changedIDs != nil && snapshot.sessions.count == wireRows.count
            && snapshot.sessions.allSatisfy { wireRows[$0.id] != nil }
        var next: [String: SessionWireRow] = incremental ? wireRows : [:]
        var changed = Set<String>()
        for row in snapshot.sessions where !incremental || changedIDs!.contains(row.id) {
            var light = SessionWireRow(row)
            light.version = wireRows[row.id]?.version ?? 0
            if wireRows[row.id] != light { changed.insert(row.id) }
            next[row.id] = light
        }
        let removed = Set(wireRows.keys).subtracting(next.keys)
        guard !changed.isEmpty || !removed.isEmpty || lastPublished.castWork != snapshot.castWork
            || lastPublished.readerError != snapshot.readerError else { return false }
        wireVersion &+= 1
        for id in changed { next[id]?.version = wireVersion }
        wireRows = next; cachedSessionsJSON = nil
        for id in removed { cachedWireRows[id] = nil }
        pendingWireIDs.formUnion(changed); pendingWireIDs.subtract(removed)
        removedWireIDs.formUnion(removed); removedWireIDs.subtract(changed)
        return true
    }

    private func scheduleBroadcast() async {
        guard let broadcaster, await broadcaster.clientCount > 0 else {
            pendingWireIDs.removeAll(); removedWireIDs.removeAll(); return
        }
        guard wireTask == nil else { return }
        let delay = max(0, 1 - (ProcessInfo.processInfo.systemUptime - lastBroadcast))
        wireTask = Task { [weak self] in
            do { try await SafeSleep.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.broadcastChanges()
        }
    }
    private func broadcastChanges() async {
        // Keep the scheduled task installed across this actor hop. A publish
        // during clientCount must not schedule a second broadcast for the same slot.
        guard let broadcaster, await broadcaster.clientCount > 0 else {
            wireTask = nil
            pendingWireIDs.removeAll(); removedWireIDs.removeAll(); return
        }
        guard !Task.isCancelled else { return }
        let payload = SessionsWireSnapshot(sessions: pendingWireIDs.sorted().compactMap { wireRows[$0] },
            removed: removedWireIDs.sorted(), version: wireVersion, reset: false,
            castWork: lastPublished.castWork, readerError: lastPublished.readerError)
        guard let json = try? payload.json(encodedSessions: encodedWireRows(payload.sessions)) else {
            wireTask = nil; return
        }
        pendingWireIDs.removeAll(); removedWireIDs.removeAll()
        wireEncodingCount += 1; sessionsBroadcastCount += 1
        lastBroadcast = ProcessInfo.processInfo.systemUptime
        wireTask = nil
        await broadcaster.broadcast(event: "sessions", json: json)
    }
    private var refreshing = false
    private var refreshAgain = false
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    /// Event-driven refreshes are coalesced: at most one per interval, plus one trailing
    /// run so the last change is never lost. A busy feed must not pin a CPU core.
    private let minRefreshInterval: TimeInterval
    private var lastRefreshStart = Date.distantPast
    private var lastFullTranscriptCheck = Date.distantPast
    /// Last seen modification time per candidate transcript; pruned to the current candidates.
    private var transcriptModified: [String: Date] = [:]
    private let auditAppends = ProcessInfo.processInfo.environment["PULSAR_LIVE_LAYER_AUDIT"] == "1"
    private var appendAudit = (decode: 0.0, recovery: 0.0, presentation: 0.0)
    private(set) var bytesRead: UInt64 = 0
    private(set) var refreshCount = 0

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, reader: RoutingFlowReader? = nil, tailRetention: TimeInterval = 600,
         minRefreshInterval: TimeInterval = 1,
         processProvider: (@Sendable () async -> [SessionProcess])? = nil) {
        let standard = home.resolvingSymlinksInPath() == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        supportsProcessPolling = standard || processProvider != nil
        self.processProvider = processProvider ?? { standard ? await SessionProcessProbe.shared.processes() : [] }
        self.tailRetention = tailRetention
        self.minRefreshInterval = minRefreshInterval
        self.home = home.resolvingSymlinksInPath()
        self.reader = reader ?? RoutingFlowReader(home: home.resolvingSymlinksInPath(), minimumPollInterval: 0)
    }

    func start(broadcaster: SSEBroadcaster? = nil, pollProcesses: Bool = true) async {
        if let broadcaster { self.broadcaster = broadcaster }
        guard watcher == nil else { return }
        // Watch nearest existing ancestors so first-time users need no pre-existing folders.
        let roots = [home.appendingPathComponent(".claude"),
                     home.appendingPathComponent("Library/Application Support/Claude"),
                     home.appendingPathComponent("Library/Application Support/Pulsar")].map { root in
            var url = root
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
            return url
        }
        let projects = home.appendingPathComponent(".claude/projects").path
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions").path
        let launches = home.appendingPathComponent(".claude/pulsar/session-requests").path
        let config = home.appendingPathComponent(".claude/command-centre.json").path
        let accounts = home.appendingPathComponent("Library/Application Support/Pulsar/accounts").path
        let accountSettings = ClaudeAccounts(home: home).file.path
        let exceptions = Set(reader.recency.exceptionPaths)
        watcher = SessionFileEvents(roots: Array(Set(roots))) { [weak self] paths in
            // FSEvents reports /private/var|tmp|etc while resolvingSymlinksInPath drops /private;
            // strip it once, cheaply, so event paths match the canonical watch roots.
            let canonical = paths.map { path -> String in
                guard path.hasPrefix("/private/") else { return path }
                let rest = path.dropFirst("/private".count)
                return rest.hasPrefix("/var/") || rest.hasPrefix("/tmp/") || rest.hasPrefix("/etc/") ? String(rest) : path
            }
            if canonical.contains(where: { exceptions.contains($0) }) { Task { await self?.recheckWindow() } }
            guard canonical.contains(where: { $0.hasPrefix(projects) || $0.hasPrefix(desktop) || $0 == config || $0.hasPrefix(launches) || $0.hasPrefix(accounts) || $0 == accountSettings
                || projects.hasPrefix($0 + "/") || desktop.hasPrefix($0 + "/") || accounts.hasPrefix($0 + "/") }) else { return }
            Task { await self?.filesChanged(canonical) }
        }
        watcher?.update(roots: watchRoots)
        await refresh()
        // An empty cold seed is not a writer's leading edge. A first session
        // created after launch should publish promptly, including when its roots
        // did not exist at watcher registration.
        if sessions.isEmpty {
            lastRefreshStart = .distantPast
            debounce?.cancel(); debounce = nil
            if !pendingFileChanges.isEmpty { scheduleRefresh() }
        }
        if pollProcesses, supportsProcessPolling {
            processTask = Task { [weak self] in
                for await now in await LiveLayerClock.shared.ticks(every: 2) {
                    guard !Task.isCancelled, let self else { return }
                    await self.pollProcesses(now: now)
                }
            }
        }
        if auditAppends {
            auditTask = Task { [weak self] in
                var last = Date()
                for await now in await LiveLayerClock.shared.ticks(every: 1) {
                    guard !Task.isCancelled else { return }
                    if now.timeIntervalSince(last) >= 60 { await self?.reportAudit(); last = now }
                }
            }
        }
    }

    private var watchRoots: [URL] {
        [home.appendingPathComponent(".claude/projects"),
         home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"),
         home.appendingPathComponent(".claude/command-centre.json"),
         home.appendingPathComponent(".claude/pulsar/session-requests"),
         home.appendingPathComponent(".claude/sessions"),
         home.appendingPathComponent("Library/Application Support/Pulsar/accounts"),
         ClaudeAccounts(home: home).file]
    }

    func waitForFileEvents() async {
        await watcher?.waitForFileEvents()
        await reader.waitForFileEvents()
        for index in accountIndexes.values { await index.waitForFileEvents() }
        await refreshAndWait()
    }

    func stop() {
        watcher = nil; desktopCache = nil
        auditTask?.cancel(); auditTask = nil
        wireTask?.cancel(); wireTask = nil
        errorRetry?.cancel(); errorRetry = nil
        pacedMetadata?.cancel(); pacedMetadata = nil
        uiTask?.cancel(); uiTask = nil; pendingUI = nil
        debounce?.cancel(); expiry?.cancel(); processTask?.cancel(); processTask = nil
        debounce = nil; expiry = nil; expiryDeadline = nil; pendingFileChanges.removeAll()
        for listener in listeners.values { listener.finish() }
        listeners = [:]
    }

    private func invalidateFiles(_ paths: [String]) {
        let transcriptRoots = [home.appendingPathComponent(".claude/projects").path]
            + accountIndexes.keys.compactMap { ClaudeAccount($0)?.projects(home: home).path }
        if paths.contains(where: { path in !transcriptRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) }) {
            metadataDirty = true
        }
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions").path
        if paths.contains(where: { path in !path.hasPrefix(desktop + "/") && !transcriptRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) }) {
            metadataUrgent = true
        }
        if paths.contains(where: { $0 == desktop || $0.hasPrefix(desktop + "/") || desktop.hasPrefix($0 + "/") }) {
            desktopGeneration &+= 1; desktopCache = nil
        }
        for path in paths {
            if path.hasSuffix(".jsonl") { transcriptStats[path] = nil }
            else { for key in transcriptStats.keys where key == path || key.hasPrefix(path + "/") { transcriptStats[key] = nil } }
        }
    }
    func indexFilesChanged(_ paths: [String]) async {
        var indexed = paths
        for path in paths where path.hasSuffix(".meta.json") {
            let transcript = String(path.dropLast(".meta.json".count)) + ".jsonl"
            readStamps[transcript] = nil
            indexed.append(transcript)
        }
        invalidateFiles(indexed)
        for index in accountIndexes.values { index.changed(indexed) }
        await reader.filesChanged(indexed)
    }

    private var pendingFileChanges = Set<String>()
    private func filesChanged(_ paths: [String]) {
        // The root watch also sees tool results, CLI logs and request bookkeeping.
        // These are not session inputs and must not trigger metadata reconciliation.
        let paths = paths.filter { path in
            if path.contains("/tool-results/") { return false }
            if path.hasSuffix(".jsonl") || path.hasSuffix(".meta.json") { return true }
            let launches = home.appendingPathComponent(".claude/pulsar/session-requests").path
            if path.hasPrefix(launches + "/") { return path == launches + "/launches.json" }
            if path.hasSuffix(".json") { return true }
            // Directory/rename recovery can introduce nested sessions, including
            // project folders containing dots. Deleted dotted folders also reconcile.
            var info = stat()
            guard stat(path, &info) == 0 else { return true }
            return info.st_mode & S_IFMT == S_IFDIR
        }
        guard !paths.isEmpty else { countAudit("ignored_event"); return }
        countAudit("file_event", by: paths.count)
        let registry = home.appendingPathComponent(".claude/sessions").path + "/"
        if paths.contains(where: { $0.hasPrefix(registry) && $0.hasSuffix(".json") }) {
            // A turn started or ended. Read it now instead of at the next process poll.
            metadataDirty = true; metadataUrgent = true
            Task { await SessionProcessProbe.shared.invalidate() }
        }
        eventObservedAt = eventObservedAt ?? Date()
        if pendingFileChanges.count + paths.count > 4096 {
            pendingFileChanges = Set(watchRoots.map(\.path))
        } else { pendingFileChanges.formUnion(paths) }
        scheduleRefresh()
    }
    /// Runs a refresh soon: after a short settle when idle, otherwise once the interval since
    /// the previous refresh has passed. Repeated calls while one is scheduled are free.
    private func scheduleRefresh(now: Date = Date(), reason: String = "file_event") {
        pendingRefreshReasons.insert(reason)
        guard debounce == nil else { return }
        let wait = max(0.03, minRefreshInterval - now.timeIntervalSince(lastRefreshStart))
        debounce = Task { [weak self] in
            try? await SafeSleep.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.refreshFromEvent()
        }
    }
    private var errorRetry: Task<Void, Never>?
    private var recordsPending = false
    private func scheduleErrorRetry() {
        guard readerError != nil || recordsPending, watcher != nil, errorRetry == nil else { return }
        errorRetry = Task { [weak self] in
            do { try await SafeSleep.sleep(.seconds(5)) } catch { return }
            await self?.retryReadError()
        }
    }
    private func retryReadError() async {
        errorRetry = nil
        guard readerError != nil || recordsPending else { return }
        // A read error must not outlive its cause: reconcile in full, at most every 5 s.
        desktopCache = nil; metadataDirty = true; metadataUrgent = true
        await refresh(reason: "read_error")
    }
    private func pacedMetadataDue() async {
        pacedMetadata = nil
        guard metadataDirty else { return }
        metadataUrgent = true
        await refresh(reason: "records")
    }
    private func refreshFromEvent() async {
        debounce = nil
        let reasons = pendingRefreshReasons.sorted().joined(separator: "+")
        pendingRefreshReasons.removeAll(keepingCapacity: true)
        await refresh(reason: reasons)
    }

    func updates() -> AsyncStream<LiveSessionsSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            listeners[id] = continuation
            let presentation = uiSnapshot(snapshot())
            if listeners.count == 1 { lastUIPublished = presentation; lastUIAt = ProcessInfo.processInfo.systemUptime }
            continuation.yield(presentation)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        }
    }
    /// UI subscribers never consume recovery evidence. Keep the full snapshot on
    /// the actor for recovery, and avoid handing SwiftUI its internal observation trees.
    private func uiSnapshot(_ snapshot: LiveSessionsSnapshot) -> LiveSessionsSnapshot {
        LiveSessionsSnapshot(presentationOf: snapshot)
    }
    private func removeListener(_ id: UUID) {
        listeners[id] = nil
        if listeners.isEmpty { uiTask?.cancel(); uiTask = nil; pendingUI = nil }
    }

    private func recordCastWork(_ row: LiveSession, at now: Date) {
        guard !row.isExcluded, !row.isArchived, !row.status.isEmpty else { return }
        let event = CastWorkEvent(category: row.castCategory, sessionID: row.id, sentence: row.status, timestamp: now)
        guard latestCastWork[row.id] != event else { return }
        latestCastWork[row.id] = event
        castWork.append(event)
        castWork = Array(castWork.filter { now.timeIntervalSince($0.timestamp) < 7200 }.suffix(400))
    }

    /// The last published value is shared by background readers without rebuilding all rows.
    /// Elapsed labels are derived by the UI; the publisher updates liveness at its deadline.
    func publishedSnapshot() -> LiveSessionsSnapshot { lastPublished }

    func snapshot(now: Date? = nil) -> LiveSessionsSnapshot {
        guard let now else { return lastPublished }
        return makeSnapshot(now: now)
    }

    /// Running agents by the session they belong to, however deep.
    private var agentCounts: [String: Int] = [:]
    private func countAgents(now: Date) {
        agentCounts.removeAll(keepingCapacity: true)
        for row in sessions.values where row.isAgent && (row.state == .thinking || row.state == .tool) {
            guard row.externalWorker == true || row.state == .tool || row.isOpenAgent(at: now) || now.timeIntervalSince(row.lastActivityAt) < LiveSession.quietLimit else { continue }
            var owner = row.parentId, seen = Set<String>()
            while let id = owner, seen.insert(id).inserted, let step = sessions[id], step.isAgent { owner = step.parentId }
            if let owner { agentCounts[owner, default: 0] += 1 }
        }
    }
    private func makeSnapshot(now: Date) -> LiveSessionsSnapshot {
        countAgents(now: now)
        return LiveSessionsSnapshot(sessions: sessions.values.map { presentationRow($0, now: now) }
            .filter { !$0.title.isEmpty }.sorted { $0.id < $1.id },
            castWork: castWork.filter { now.timeIntervalSince($0.timestamp) < 7200 }, readerError: readerError, eventObservedAt: eventObservedAt)
    }

    private func presentationRow(_ value: LiveSession, now: Date) -> LiveSession {
        var row = value
        // An agent another agent started belongs under that agent. The owning session is the
        // fallback when its starter is no longer known, so it is never dropped.
        if let starter = agentStarters[row.id], let slash = row.id.range(of: "/agent-") {
            let nested = row.id[..<slash.lowerBound] + "/" + starter
            if nested != row.id, sessions[String(nested)] != nil { row.parentId = String(nested) }
        }
        var ancestor = row.parentId, visited: Set<String> = [row.id]
        while row.isAgent, let id = ancestor, visited.insert(id).inserted, let owner = sessions[id] {
            row.account = row.account ?? owner.account
            row.isExcluded = row.isExcluded || owner.isExcluded
            row.isArchived = row.isArchived || owner.isArchived
            ancestor = owner.parentId
        }
        if !row.isAgent, let parent = row.parentId, launchParents[row.cliSessionId ?? row.id] == nil,
           sessions[parent]?.isLive(at: now) != true { row.parentId = nil }
        row.account = row.account ?? launchAccounts[row.cliSessionId ?? row.id]
        row.live = !row.title.isEmpty && row.isLive(at: now)
        if row.parentId != nil {
            let evidence = castEvidence[row.id]
            let parent = row.parentId.flatMap { sessions[$0] }
            let name = DroneRegistry.speaker(for: row.castCategory).name
            let description = evidence?.description.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            // Never a title from prompt text: the call's description, a known title, else a helper name.
            // A hook's own title or description (CodexStart, SubagentStart) also counts; a helper name is rebuilt each pass.
            let hooked = row.taskBrief.flatMap { $0.isEmpty || $0.hasSuffix(" helper") ? nil : $0 }
            let brief = description ?? knownTitle(for: row.id, prompt: false) ?? hooked ?? (name + " · " + (parent?.displayTitle ?? "Session") + " helper")
            row.taskBrief = String(UserFacingText.task(brief).prefix(4000))
            if !row.isAgent && knownTitle(for: row.id, cli: row.cliSessionId, prompt: false) == nil { row.title = brief }
        }
        if let cached = snapshotTitles[row.id], cached.title == row.title, cached.category == row.droneCategory {
            row.title = cached.display
        } else {
            let display = row.displayTitle
            snapshotTitles[row.id] = (row.title, row.droneCategory, display)
            row.title = display
        }
        row.elapsed = 0
        row.waitingOn = LiveSession.waitingOn(row, agents: agentCounts[row.id] ?? 0)
        if let wait = row.waitingOn { row.status = wait }
        else if !row.isAgent, let words = LiveSession.workingWords(row, now: now) { row.status = words }
        return row
    }

    private func incrementalSnapshot(ids: Set<String>, now: Date) -> LiveSessionsSnapshot {
        guard sessions.count == lastPublished.sessions.count,
              lastPublished.sessions.allSatisfy({ sessions[$0.id] != nil }) else { return makeSnapshot(now: now) }
        countAgents(now: now)
        var next = lastPublished, ids = ids
        let updated = next.sessions.map { previous in
            // A spawn result can arrive on the parent after the child already appeared.
            if previous.isAgent, let brief = castEvidence[previous.id]?.description,
               UserFacingText.task(brief) != previous.taskBrief { ids.insert(previous.id) }
            // Its agents came or went though nothing of its own did.
            if !previous.isAgent, let row = sessions[previous.id], LiveSession.waitingOn(row, agents: agentCounts[row.id] ?? 0) != previous.waitingOn { ids.insert(previous.id) }
            if ids.contains(previous.id), let row = sessions[previous.id] { return presentationRow(row, now: now) }
            return previous
        }
        next.replaceProgress(updated, ids: ids, now: now)
        next.castWork = castWork.filter { now.timeIntervalSince($0.timestamp) < 7200 }
        next.readerError = readerError; next.eventObservedAt = eventObservedAt
        return next
    }

    /// Await an in-progress coalesced read as well as a newly requested one.
    /// Useful to callers that need completed work (including refresh timing).
    func refreshAndWait(now: Date = Date()) async {
        if refreshing {
            await withCheckedContinuation { refreshWaiters.append($0) }
        } else {
            await refresh(now: now)
        }
    }

    /// Shared desktop parsing is mtime cached in RoutingFlowReader. JSONL cursors read appended bytes only.
    func refresh(now: Date = Date(), reason: String = "manual") async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        refreshCount += 1
        countAudit("refresh")
        countAudit("refresh." + reason)
        let audit = ProcessInfo.processInfo.environment["PULSAR_LIVE_LAYER_AUDIT"] == "1"
        let auditStart = Date()
        if audit { appendAudit = (0, 0, 0) }
        lastRefreshStart = Date()
        refreshAgain = false
        if sessions.isEmpty {
            // During first-run directory creation, transcript and desktop vnode
            // registrations can arrive on different edges. Reconcile both roots
            // on the first edge so discovering an unnamed transcript does not
            // spend a second throttle interval waiting for its desktop title.
            metadataDirty = true; metadataUrgent = true; desktopCache = nil
            await reader.filesChanged([home.appendingPathComponent(".claude/projects").path,
                home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions").path])
            for (name, index) in accountIndexes {
                if let account = ClaudeAccount(name) { index.changed([account.projects(home: home).path]) }
            }
        }
        if !pendingFileChanges.isEmpty {
            let paths = Array(pendingFileChanges)
            pendingFileChanges.removeAll(keepingCapacity: true)
            watcher?.update(roots: watchRoots)
            await indexFilesChanged(paths)
        }
        // A session woke, aged out, or gained or lost an exception: rebuild now, unpaced.
        if await windowVersion() != window { metadataDirty = true; metadataUrgent = true; desktopCache = nil }
        let sinceMetadata = now.timeIntervalSince(lastMetadataRefresh)
        let paced = metadataDirty && !metadataUrgent && reason == "file_event" && sinceMetadata >= 0 && sinceMetadata < Self.recordPace
        if paced, pacedMetadata == nil {
            pacedMetadata = Task { [weak self] in
                do { try await SafeSleep.sleep(.milliseconds(Int64((Self.recordPace - sinceMetadata) * 1000) + 20)) } catch { return }
                await self?.pacedMetadataDue()
            }
        }
        if let watcher, !metadataDirty || paced, !watcher.requiresPeriodicValidation || now.timeIntervalSince(lastMetadataRefresh) < 60 {
            var changed = await reader.changedTranscriptURLs()
            for (name, index) in accountIndexes {
                let (cursor, updates) = index.changedURLs(since: accountCursors[name] ?? 0)
                accountCursors[name] = cursor
                changed += updates
            }
            if !changed.isEmpty {
                let files = Self.orderedTranscripts(changed)
                let ids = await refreshTranscripts(files, cliOwners: cachedCLIOwners, accounts: cachedAccounts, now: now)
                // Separate write/close notifications can describe the same accepted
                // stamp. They must not rebuild/compare every retained session.
                if !ids.isEmpty { await publish(now: now, changedIDs: ids) }
                if audit {
                    countAudit("append_files", by: files.count)
                    countAudit("append_us", by: Int(Date().timeIntervalSince(auditStart) * 1_000_000))
                    countAudit("decode_us", by: Int(appendAudit.decode * 1000))
                    countAudit("recovery_us", by: Int(appendAudit.recovery * 1000))
                    countAudit("presentation_us", by: Int(appendAudit.presentation * 1000))
                }
            }
            finishRefresh()
            return
        }
        countAudit("metadata_cycle")
        metadataDirty = false; metadataUrgent = false
        metadataCycles += 1
        lastMetadataRefresh = now
        do {
            refreshAgain = false
            readerError = nil
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            if let data = try? Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")),
               let launches = try? decoder.decode([LaunchedSession].self, from: data) {
                for record in launches {
                    if record.ended { stoppedLaunches.insert(record.sessionId) }
                    launchTitles[record.sessionId] = record.title
                    launchRequests[record.sessionId] = record.requestId
                    launchParents[record.sessionId] = record.parent
                    launchMissions[record.sessionId] = record.mission
                    launchAccounts[record.sessionId] = record.account
                    sessions[record.sessionId]?.modelRoute = record.modelRoute
                    if sessions[record.sessionId] == nil, !record.ended, record.confirmed {
                        sessions[record.sessionId] = LiveSession(id: record.sessionId, cliSessionId: record.sessionId,
                            parentId: record.parent, mission: record.mission, modelRoute: record.modelRoute, title: record.title, state: .thinking, status: "Starting", startedAt: record.startedAt,
                            lastActivityAt: record.startedAt, isHeadless: true)
                    }
                }
            }
            // Known before the records are chosen: a running process keeps its session at any age.
            let processes = await processProvider()
            let standardHome = home == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let probeError = standardHome ? await SessionProcessProbe.shared.readError : nil
            if probeError == nil { reader.recency.setRunning(Set(processes.compactMap(\.sessionID)), from: "process") }
            let currentWindow = await windowVersion()
            if currentWindow != window { desktopCache = nil; window = currentWindow }
            let records: [RoutingFlowReader.Record]
            if watcher != nil, let cache = desktopCache, cache.generation == desktopGeneration {
                records = cache.records
            } else {
                let generation = desktopGeneration
                records = await reader.desktopRecords(trustEvents: watcher != nil)
                recordReads += await reader.lastRecordReads.records
                readerError = await reader.liveReadError
                recordsPending = await reader.hasUnreadable
                if watcher != nil, readerError == nil, !recordsPending, generation == desktopGeneration {
                    desktopCache = (generation, records)
                }
            }
            ageOut = await reader.nextAgeOut
            let auditRecords = Date()
            desktopTitles = Dictionary(uniqueKeysWithValues: records.filter { SessionTitle.isMeaningful($0.title) }.map { ($0.id, $0.title) })
            let containerIDs = await reader.containerSessionIDs(records: records)
            let recordStatuses = Set(records.filter { $0.status != nil }.map(\.id))
            let (config, _) = CommandCentreConfig.load(from: home.appendingPathComponent(".claude/command-centre.json"))
            let retired = Set(config.retiredSessionIds)
            var cliOwners: [String: String] = [:]
            var aliases: [String: String] = [:]
            for record in records {
                record.cliIDs.forEach { cliOwners[$0] = record.id }
                for alias in record.cliIDs + [String(record.id.dropFirst(record.id.hasPrefix("local_") ? 6 : 0))] where alias != record.id {
                    aliases[alias] = record.id

                }
            }
            agentOwners = agentOwners.mapValues { aliases[$0] ?? $0 }
            directoryAgentIDs = Set(directoryAgentIDs.map { id in
                let base = String(id.split(separator: "/", maxSplits: 1).first ?? "")
                return aliases[base].map { $0 + id.dropFirst(base.count) } ?? id
            })
            for id in sessions.keys {
                if let parent = sessions[id]?.parentId, let owner = aliases[parent] { sessions[id]?.parentId = owner }
            }
            // Migrate each existing row once, rather than copying all session keys
            // for every record/CLI alias on every refresh.
            for key in Array(sessions.keys) {
                let base = String(key.split(separator: "/", maxSplits: 1).first ?? "")
                guard let owner = aliases[base], var migrated = sessions.removeValue(forKey: key) else { continue }
                let newID = owner + key.dropFirst(base.count)
                migrated.id = newID
                if migrated.parentId == base { migrated.parentId = owner }
                if sessions[newID] == nil || sessions[newID]!.lastActivityAt < migrated.lastActivityAt {
                    sessions[newID] = migrated
                    signalAt[newID] = signalAt[key]
                    assistantSentences[newID] = assistantSentences[key]
                    castEvidence[newID] = castEvidence[key]; castDecided[newID] = castDecided[key]
                    transcriptTitles[newID] = transcriptTitles[key]
                    promptSummaries[newID] = promptSummaries[key]
                }
                signalAt[key] = nil; assistantSentences[key] = nil; castEvidence[key] = nil; castDecided[key] = nil
            }
            for record in records {
                var row = sessions[record.id] ?? LiveSession(id: record.id, cliSessionId: record.cliIDs.first,
                    parentId: record.parent, title: title(for: record.id, cli: record.cliIDs.first),
                    startedAt: record.startedAt ?? record.lastActivityAt ?? now,
                    lastActivityAt: record.lastActivityAt.map { min($0, now) } ?? .distantPast)
                row.title = title(for: record.id, cli: record.cliIDs.first)
                let launchParent = record.cliIDs.compactMap { launchParents[$0] }.first
                row.parentId = launchParent.map { aliases[$0] ?? $0 } ?? record.parent
                row.mission = record.cliIDs.compactMap { launchMissions[$0] }.first
                row.isHeadless = false
                row.remoteControl = record.remoteControl == true
                // Process argv can retain --remote-control after Desktop turns it off.
                row.bridgeSessionId = record.remoteControl ? record.bridgeSessionId : nil
                row.desktopNeedsUser = false
                let answered = row.permissionClearedAt.map { (record.lastActivityAt ?? .distantPast) <= $0 } ?? false
                row.desktopQuestion = record.awaitingPerson && !answered ? true : nil
                row.cliSessionId = record.cliIDs.first
                let orchestrator = OrchestratorSeat.matches(recordIDs: [record.id] + record.cliIDs, registered: config.chiefOfStaffSessionId)
                // The registered seat is marked on its own row; a process's PULSAR_SEAT marks it below.
                if orchestrator { row.recoverySeat = OrchestratorSeat.marker }
                else if row.recoverySeat?.lowercased() == OrchestratorSeat.marker { row.recoverySeat = nil }
                if let explicit = record.droneCategory ?? config.drones[record.id] ?? (orchestrator ? "pulsar" : nil) {
                    castEvidence[row.id, default: CastEvidence()].explicit = explicit
                    row.castSeat = explicit
                }
                row.droneCategory = category(for: row)
                row.isArchived = record.isArchived
                row.isExcluded = record.routine != nil || (!orchestrator && (record.isContainer || containerIDs.contains(record.id) || record.cliIDs.contains { containerIDs.contains($0) }))
                row.isRetired = ([record.id, String(record.id.dropFirst(6))] + record.cliIDs).contains { retired.contains($0) }
                // A desktop helper staying alive is not an in-flight turn.
                row.isRunning = false
                if let activity = record.lastActivityAt { row.lastActivityAt = max(row.lastActivityAt, min(activity, now)) }
                if signalAt[row.id] == nil {
                    row.state = record.needsUser ? .waiting_on_user : .idle
                    row.status = record.status == "Running" && !record.needsUser ? "Idle" : record.status ?? "Idle"
                }
                if lastDesktopRecords[record.id] != record { recordCastWork(row, at: row.lastActivityAt) }
                sessions[row.id] = row
            }
            lastDesktopRecords = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
            // Process identity is independent of OS ancestry. A named running CLI
            // remains a candidate even when its transcript is older than the live window.
            observedProcesses = processes
            if let processError = probeError { readerError = readerError ?? processError }
            let workerCounts = Dictionary(grouping: processes.compactMap(\.workerID), by: { $0 }).mapValues(\.count)
            func processID(_ process: SessionProcess) -> String {
                if let worker = process.workerID, workerCounts[worker] == 1 { return worker }
                if process.kind == .codex && process.ownerPID != nil { return process.fallbackID }
                if let ref = process.sessionID { return cliOwners[ref] ?? Self.resolve(ref, in: sessions) ?? ref }
                return process.fallbackID
            }
            let previousProcesses = managedProcessIDs
            for id in managedProcessIDs {
                // A failed probe says nothing about who is gone.
                if probeError == nil { sessions[id]?.processGone = true }
                sessions[id]?.isRunning = false; sessions[id]?.cliPID = nil
                sessions[id]?.processBusy = nil; sessions[id]?.runsCommand = nil
            }
            managedProcessIDs.removeAll(keepingCapacity: true)
            processTitles.removeAll(keepingCapacity: true)
            processSessionTitles.removeAll(keepingCapacity: true)
            processHeadless.removeAll(keepingCapacity: true)
            for process in processes {
                let ref = process.sessionID
                let id = processID(process)
                managedProcessIDs.insert(id)
                processHeadless[id] = process.headless
                // A headless worker never takes its title from prompt text, so only a Codex session
                // nobody else owns reads its rollout.
                let ownCodex = process.kind == .codex && process.ownerPID == nil && process.workerID == nil
                let rollout = ownCodex ? process.sessionID.flatMap { codexRollouts.summary(thread: $0) } : nil
                processSessionTitles[id] = process.sessionTitle ?? rollout?.title
                if let name = process.name, SessionTitle.isMeaningful(name) { processTitles[id] = SessionTitle.plain(name) }
                var row = sessions[id] ?? LiveSession(id: id, cliSessionId: ref,
                    title: title(for: id), startedAt: now, lastActivityAt: now)
                row.title = knownTitle(for: id, prompt: false) ?? (process.kind == .codex ? "Codex exec" : "Claude CLI")
                row.isRunning = true; row.processGone = nil
                row.cliPID = process.pid
                if let rollout {
                    // A new row starts at the rollout's last write, not at the moment it was found.
                    row.lastActivityAt = sessions[id] == nil ? rollout.lastActivityAt : max(row.lastActivityAt, rollout.lastActivityAt)
                    if row.cwd == nil { row.cwd = rollout.cwd }
                }
                row.processBusy = process.busy; row.runsCommand = process.runsCommand ? true : nil
                row.recoverySeat = process.seat ?? row.recoverySeat
                row.remoteControl = row.remoteControl || process.remoteControl
                row.isHeadless = desktopTitles[id] == nil && process.headless
                if row.state == .ended { row.state = .idle }
                sessions[id] = row
            }
            let processOwners = Dictionary(uniqueKeysWithValues: processes.map { process in
                let id = processID(process)
                return (process.pid, id)
            })
            for process in processes where process.kind == .codex {
                guard let id = processOwners[process.pid] else { continue }
                if let pid = process.ownerPID, let parent = processOwners[pid] { sessions[id]?.parentId = parent }
                // A detached run (its shell exited) is still work while its process lives.
                else if process.prompt == nil { continue }
                sessions[id]?.externalWorker = true
                sessions[id]?.state = .tool
                if let prompt = process.prompt {
                    castEvidence[id] = CastEvidence(prompt: prompt, briefed: true)
                    if let row = sessions[id] { sessions[id]?.droneCategory = category(for: row) }
                }
            }
            let telemetryError = await SessionProcessProbe.shared.readError
            let telemetryOK = home != FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() || telemetryError == nil
            for id in previousProcesses.subtracting(managedProcessIDs) where telemetryOK {
                if sessions[id]?.externalWorker == true {
                    sessions[id]?.state = .ended
                }
                if var evidence = sessions[id]?.recoveryEvidence {
                    if evidence.midTurn { evidence.processDiedAt = now }
                    evidence.exited = true; evidence.exitAt = now
                    sessions[id]?.recoveryEvidence = evidence
                }
            }
            // Explicit spawning-session links override desktop container/shell ancestry.
            for key in sessions.keys where sessions[key]?.isAgent == false {
                let cli = sessions[key]?.cliSessionId ?? key
                if let parent = launchParents[cli] { sessions[key]?.parentId = aliases[parent] ?? parent }
                sessions[key]?.mission = launchMissions[cli]
            }
            // Union desktop, hook, launcher, process, and retained-tail candidates.
            // New transcripts enter through the event-driven index, without rescanning.
            let candidates = Set(records.filter { !$0.isArchived }.flatMap(\.cliIDs)
                + sessions.values.filter { $0.isLive(at: now) }.compactMap(\.cliSessionId)
                + launchTitles.keys
                + processes.compactMap(\.sessionID)
                + tails.values.compactMap { sessions[$0.sessionID]?.cliSessionId })
            let auditMerged = Date()
            let changed = await reader.changedTranscriptURLs()
            var known = await reader.transcriptURLs(cliIDs: candidates)
            let accountState = try? ClaudeAccounts(home: home).load()
            if accountState == nil { readerError = "Cannot read account settings." }
            let accounts = accountState?.accounts ?? []
            accountIndexes = accountIndexes.filter { accounts.contains($0.key) }
            for name in accounts {
                let root = ClaudeAccount(name)!.projects(home: home)
                let index = accountIndexes[name] ?? SessionFileIndex(root: root, kind: .transcripts, recency: reader.recency)
                accountIndexes[name] = index
                let (cursor, updates) = index.changedURLs(since: accountCursors[name] ?? 0)
                accountCursors[name] = cursor
                known += index.files(cliIDs: candidates) + updates
            }
            cachedCLIOwners = cliOwners
            cachedAccounts = accounts
            attentionRecords = Dictionary(uniqueKeysWithValues: records.filter(\.needsUser).map { ($0.id, $0) })
            // Parents before children, including nested worktree project scopes.
            // Keys computed once per file (URL.path allocates; the comparator ran it n log n times).
            let fullTranscriptPass = watcher == nil
                || (watcher?.requiresPeriodicValidation == true && now.timeIntervalSince(lastFullTranscriptCheck) >= 60)
            let newCandidates = candidates.subtracting(lastCandidates)
            lastCandidates = candidates
            let selected = fullTranscriptPass ? known : known.filter { url in
                transcriptModified[url.path] == nil || newCandidates.contains(url.deletingPathExtension().lastPathComponent)
            }
            let files = Self.orderedTranscripts(changed + selected)
            if fullTranscriptPass { lastFullTranscriptCheck = now }
            let auditIndex = Date()
            let existing = Set((changed + known).map(\.path))
            await refreshTranscripts(files, cliOwners: cliOwners, accounts: accounts, now: now)
            if audit {
                countAudit("metadata_us", by: Int(Date().timeIntervalSince(auditStart) * 1_000_000))
                _ = auditRecords; _ = auditMerged; _ = auditIndex
            }
            for row in sessions.values where row.state != .ended {
                if let parent = row.parentId, var owner = sessions[parent], owner.state != .ended {
                    owner.lastActivityAt = max(owner.lastActivityAt, row.lastActivityAt)
                    sessions[parent] = owner
                }
            }
            // Desktop attention remains authoritative over transcript tool activity, but
            // an older desktop summary cannot undo a later clear hook.
            for record in records where record.needsUser {
                guard var row = sessions[record.id] else { continue }
                if let cleared = row.permissionClearedAt, (record.lastActivityAt ?? .distantPast) <= cleared { continue }
                row.state = .waiting_on_user
                row.desktopNeedsUser = true
                row.status = row.pendingToolCall.map { "Waiting on you · " + $0.label } ?? record.status ?? "Waiting on you"
                sessions[record.id] = row
            }
            for (id, var row) in sessions where signalAt[id] == nil && !recordStatuses.contains(id) {
                row.status = row.isLive(at: now) ? "Working" : "Idle"
                sessions[id] = row
            }
            agentStarters = agentStarters.filter { sessions[$0.key] != nil }
            transcriptModified = transcriptModified.filter { existing.contains($0.key) }
            readStamps = readStamps.filter { existing.contains($0.key) }
            checkpoints = checkpoints.filter { existing.contains($0.key) }
            transcriptStats = transcriptStats.filter { existing.contains($0.key) }
            inspectedNames = inspectedNames.filter { existing.contains($0.key) }
            tails = tails.filter { path, tail in
                existing.contains(path) && (sessions[tail.sessionID]?.isLive(at: now) == true || sessions[tail.sessionID]?.recoveryEvidence?.needsMonitoring == true || now.timeIntervalSince(tail.lastLiveAt) < tailRetention)
            }
            let recordIDs = Set(records.map(\.id))
            // A row whose record left the window goes with it, unless an exception keeps the session.
            let recency = reader.recency
            let aged = Set(sessions.values.filter { row in
                !recordIDs.contains(row.id) && !row.isRunning && row.lastActivityAt > .distantPast && !recency.inWindow(row.lastActivityAt)
                    && !recency.isKept([row.id, row.cliSessionId, row.parentId])
            }.map(\.id))
            for id in aged { sessions[id] = nil }
            sessions = sessions.filter { recordIDs.contains($0.key) || $0.value.isRunning || $0.value.hasPendingAttention || $0.value.recoveryEvidence?.needsMonitoring == true || now.timeIntervalSince($0.value.lastActivityAt) < ($0.value.isAgent && [.thinking, .tool].contains($0.value.state) ? Self.quietAgent : 600) }
            if sessions.count > 8192 {
                sessions = Dictionary(uniqueKeysWithValues: sessions.values.sorted { $0.lastActivityAt > $1.lastActivityAt }.prefix(8192).map { ($0.id, $0) })
            }
            for row in sessions.values where !row.isAgent {
                guard let cli = row.cliSessionId,
                      let request = launchRequests[cli] else { continue }
                let log = home.appendingPathComponent(".claude/pulsar/session-requests/" + request + ".cli.log")
                var evidence = sessions[row.id]?.recoveryEvidence ?? SessionRecoveryEvidence()
                if let attrs = try? FileManager.default.attributesOfItem(atPath: log.path), let modified = attrs[.modificationDate] as? Date,
                   outputStamps[log.path] != modified, let handle = try? FileHandle(forReadingFrom: log) {
                    let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                    try? handle.seek(toOffset: size > 65536 ? size - 65536 : 0)
                    let data = (try? handle.readToEnd()) ?? Data(); try? handle.close()
                    evidence.observeOutput(String(decoding: data, as: UTF8.self), at: modified)
                    outputStamps[log.path] = modified
                }
                let exit = log.appendingPathExtension("exit.json")
                if let modified = (try? FileManager.default.attributesOfItem(atPath: exit.path))?[.modificationDate] as? Date,
                   outputStamps[exit.path] != modified,
                   let data = try? Data(contentsOf: exit),
                   let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let status = raw["status"] as? Int32 {
                    if !row.isRunning || modified >= (evidence.lastGrowthAt ?? .distantPast) {
                        evidence.exitStatus = status; evidence.exited = true; evidence.exitAt = modified
                    }
                    outputStamps[exit.path] = modified
                }
                if stoppedLaunches.contains(cli) { evidence.intentionallyStopped = true }
                sessions[row.id]?.recoveryEvidence = evidence
            }
            let retained = Set(sessions.keys)
            agentOwners = agentOwners.filter { retained.contains($0.value) }
            directoryAgentIDs.formIntersection(retained)
            signalAt = signalAt.filter { retained.contains($0.key) }
            assistantSentences = assistantSentences.filter { retained.contains($0.key) }
            castEvidence = castEvidence.filter { retained.contains($0.key) }
            castDecided = castDecided.filter { retained.contains($0.key) }
            transcriptTitles = transcriptTitles.filter { retained.contains($0.key) }
            promptSummaries = promptSummaries.filter { retained.contains($0.key) }
            snapshotTitles = snapshotTitles.filter { retained.contains($0.key) }
            latestCastWork = latestCastWork.filter { retained.contains($0.key) }
            if tails.count > 256 {
                tails = Dictionary(uniqueKeysWithValues: tails.sorted { $0.value.lastLiveAt > $1.value.lastLiveAt }.prefix(256).map { ($0.key, $0.value) })
            }
            // Index awaits can discover a newly seeded transcript after the registry
            // read above. Reconcile its launch links before publishing that first row.
            if let data = try? Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")),
               let launches = try? decoder.decode([LaunchedSession].self, from: data) {
                for record in launches {
                    launchParents[record.sessionId] = record.parent
                    launchMissions[record.sessionId] = record.mission
                    for key in sessions.keys where sessions[key]?.isAgent == false && sessions[key]?.cliSessionId == record.sessionId {
                        if let parent = record.parent { sessions[key]?.parentId = aliases[parent] ?? parent }
                        sessions[key]?.mission = record.mission
                        sessions[key]?.modelRoute = record.modelRoute
                    }
                }
            }
        }
        await publish(now: now)
        finishRefresh()
    }

    private static func orderedTranscripts(_ urls: [URL]) -> [URL] {
        // Explicit types keep this cheap to type-check; CI's compiler timed out on the inferred form.
        let unique: [URL] = Array(Set(urls))
        return unique.sorted { (lhs: URL, rhs: URL) -> Bool in
            let lhsSub: Bool = lhs.path.contains("/subagents/")
            let rhsSub: Bool = rhs.path.contains("/subagents/")
            if lhsSub != rhsSub { return !lhsSub }
            return lhs.path < rhs.path
        }
    }

    private func finishRefresh() {
        if tails.count > 256 {
            tails = Dictionary(uniqueKeysWithValues: tails.sorted { $0.value.lastLiveAt > $1.value.lastLiveAt }.prefix(256).map { ($0.key, $0.value) })
        }
        lastReads = reads.drain()
        lastReads.records += recordReads; recordReads = 0
        countAudit("records_read", by: lastReads.records)
        countAudit("transcripts_read", by: lastReads.transcripts)
        if lastReads != SessionReads.Count() {
            // "conversations" because LocalEvents redacts any key naming a transcript.
            LocalEvents.shared.record("sessions.read", surface: "sessions",
                props: ["records": lastReads.records, "conversations": lastReads.transcripts], sampleEvery: 60)
        }
        countAudit("refresh_us", by: Int(Date().timeIntervalSince(lastRefreshStart) * 1_000_000))
        scheduleErrorRetry()
        refreshTimings.append(Date().timeIntervalSince(lastRefreshStart) * 1000)
        if refreshTimings.count > 512 { refreshTimings.removeFirst(refreshTimings.count - 512) }
        refreshing = false
        let waiters = refreshWaiters; refreshWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters { waiter.resume() }
        // A busy writer must not keep this call inside an unbounded repeat loop.
        if refreshAgain || !pendingFileChanges.isEmpty { scheduleRefresh() }
    }

    /// The normal event path: only changed files enter this loop. Recovery and loop evidence
    /// consume the append cursor's new lines; unchanged sessions never replay their histories.
    @discardableResult
    private func refreshTranscripts(_ files: [URL], cliOwners: [String: String], accounts: [String], now: Date) async -> Set<String> {
        var changedIDs = Set<String>()
        for (index, url) in files.enumerated() {
            let path = url.path
            // Let a hook publish immediately while a cold index is warming.
            if index % 32 == 0 { await Task.yield() }
            let isSubagent = url.deletingLastPathComponent().lastPathComponent == "subagents"
            let cli = isSubagent ? url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent
            let owner = cliOwners[cli] ?? cli
            let id = isSubagent ? owner + "/" + url.deletingPathExtension().lastPathComponent : owner
            let folderAccount = accounts.first { path.hasPrefix(ClaudeAccount($0)!.projects(home: home).path + "/") }
            guard let attributes = TranscriptCursor(path) else { continue }
            let modified = attributes.modified
            transcriptFilesProcessed += 1
            transcriptStats[path] = attributes
            transcriptModified[path] = modified
            // Named headless CLI work has no desktop record. Discover from indexed
            // transcripts once, then read only appended bytes on filesystem events.
            if !isSubagent, sessions[owner] == nil,
               ActiveSessionRule.isActive(lastActivity: RecentTranscripts.lastActivity(in: url, reads: reads), now: now) {
                let size = attributes.size
                let stamp = NameStamp(inode: attributes.inode, size: size)
                if inspectedNames[path] != stamp {
                    indexTitle(url, id: owner); inspectedNames[path] = stamp
                }
                if let name = knownTitle(for: owner) {
                    sessions[owner] = LiveSession(id: owner, cliSessionId: cli, title: name,
                        startedAt: .distantPast, lastActivityAt: .distantPast, isHeadless: desktopTitles[owner] == nil)
                }
            }
            if isSubagent, sessions[owner] == nil, ActiveSessionRule.isActive(lastActivity: RecentTranscripts.lastActivity(in: url, reads: reads), now: now) {
                let parentURL = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathExtension("jsonl")
                indexTitle(parentURL, id: owner)
                sessions[owner] = LiveSession(id: owner, cliSessionId: cli, title: title(for: owner),
                    startedAt: .distantPast, lastActivityAt: .distantPast, isHeadless: desktopTitles[owner] == nil)
            }
            sessions[owner]?.account = folderAccount ?? launchAccounts[cli] ?? "default"
            guard let parent = sessions[owner], !parent.isArchived, !parent.isExcluded else { continue }
            // Old subagents and old disk tails have no live work to contribute.
            guard parent.isRunning || !isSubagent || ActiveSessionRule.isActive(lastActivity: RecentTranscripts.lastActivity(in: url, reads: reads), now: now) || tails[path] != nil else { continue }
            if sessions[id] == nil {
                sessions[id] = LiveSession(id: id, cliSessionId: cli, parentId: isSubagent ? owner : nil,
                    title: title(for: id, cli: cli), startedAt: now, lastActivityAt: .distantPast)
            }
            if isSubagent {
                let agent = url.deletingPathExtension().lastPathComponent
                directoryAgentIDs.insert(id)
                let owners = directoryAgentIDs.filter { $0.hasSuffix("/" + agent) }
                agentOwners[agent] = owners.count == 1 ? owner : nil
                // Repair a previously misattributed hook immediately from disk evidence.
                for key in Array(sessions.keys) where key != id && key.hasSuffix("/" + agent) && !directoryAgentIDs.contains(key) {
                    if let old = sessions.removeValue(forKey: key), old.lastActivityAt > (sessions[id]?.lastActivityAt ?? .distantPast) {
                        var child = old; child.id = id; child.parentId = owner; child.cliSessionId = cli
                        sessions[id] = child
                        if let signal = signalAt[key] { signalAt[id] = max(signalAt[id] ?? .distantPast, signal) }
                    }
                    signalAt[key] = nil
                }
                sessions[id]?.parentId = owner
                sessions[id]?.isExcluded = parent.isExcluded
                sessions[id]?.isArchived = parent.isArchived
            }
            let stamp = ReadStamp(inode: attributes.inode,
                size: attributes.size, modified: modified, sessionID: id)
            if readStamps[path] == stamp { continue }
            if let previous = readStamps[path], previous.inode == stamp.inode, previous.size == stamp.size, previous.modified != stamp.modified {
                tails[path] = nil; checkpoints[path] = nil
            }
            if readAppend(url, id: id, now: now) { readStamps[path] = stamp }
            changedIDs.insert(id); changedIDs.insert(owner)
            if var row = sessions[id] {
                row.account = folderAccount ?? launchAccounts[cli] ?? "default"
                if row.state != .ended, row.recoveryEvidence?.cleanlyEnded == true {
                    row.state = .idle; row.tool = nil; row.pendingToolCall = nil
                }
                if !isSubagent { row.isHeadless = desktopTitles[id] == nil && (processHeadless[id] ?? true) }
                // Transcript/process names take precedence over session-record titles.
                if !isSubagent, let name = knownTitle(for: id, cli: cli) { row.title = name }
                // Subagent descriptions are optional; never retain metadata dictionaries.
                if isSubagent {
                    let metaURL = url.deletingPathExtension().appendingPathExtension("meta.json")
                    let meta = ((try? Data(contentsOf: metaURL)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }) ?? [:]
                    var evidence = castEvidence[id] ?? CastEvidence()
                    agentStarters[id] = (meta["parentAgentId"] as? String).flatMap { $0.isEmpty ? nil : ($0.hasPrefix("agent-") ? $0 : "agent-" + $0) }
                    // Unfinished while the harness says so: the map keeps it through long quiet commands.
                    row.agentOpen = meta.isEmpty ? nil : (meta["finished"] as? Bool) != true
                    evidence.type = meta["agentType"] as? String ?? evidence.type
                    evidence.description = (meta["description"] as? String).map { String($0.prefix(4000)) } ?? evidence.description
                    // The brief opens the transcript. One small read per agent.
                    if !evidence.briefed, !meta.isEmpty { evidence.briefed = true; evidence.prompt = Self.brief(url) ?? evidence.prompt }
                    if let brief = evidence.description { row.title = String(brief.split(separator: "\n").first ?? "Agent"); row.taskBrief = brief }
                    castEvidence[id] = evidence
                }
                row.droneCategory = category(for: row, explicit: isSubagent ? nil : row.droneCategory)
                sessions[id] = row
                if let parent = row.parentId, var owner = sessions[parent], owner.state != .ended {
                    owner.lastActivityAt = max(owner.lastActivityAt, row.lastActivityAt)
                    sessions[parent] = owner
                }
            }
        }
        for id in Set(files.compactMap { url -> String? in
            let cli = url.deletingPathExtension().lastPathComponent
            return cliOwners[cli] ?? cli
        }) {
            guard let record = attentionRecords[id], var row = sessions[id] else { continue }
            if let cleared = row.permissionClearedAt, (record.lastActivityAt ?? .distantPast) <= cleared { continue }
            row.state = .waiting_on_user; row.desktopNeedsUser = true
            row.desktopQuestion = record.awaitingPerson ? true : nil
            row.status = row.pendingToolCall.map { "Waiting on you · " + $0.label } ?? record.status ?? "Waiting on you"
            sessions[id] = row
            changedIDs.insert(id)
        }
        for id in Array(changedIDs) {
            var parent = sessions[id]?.parentId, visited = Set<String>()
            while let next = parent, visited.insert(next).inserted {
                changedIDs.insert(next); parent = sessions[next]?.parentId
            }
        }
        return changedIDs
    }

    private func readAppend(_ url: URL, id: String, now: Date) -> Bool {
        let path = url.path
        guard let attrs = transcriptStats[path] ?? TranscriptCursor(path) else { return false }
        let size = attrs.size
        let identity = attrs.inode
        if var tail = tails[path], tail.identity == identity, tail.offset == size {
            tail.sessionID = id
            if sessions[id]?.isLive(at: now) == true { tail.lastLiveAt = now }
            tails[path] = tail
            return true
        }
        if sessions[id] != nil {
            var recovery = sessions[id]?.recoveryEvidence ?? SessionRecoveryEvidence()
            if let brief = firstBriefs.removeValue(forKey: id) {
                if recovery.loop == nil { recovery.loop = SessionLoopEvidence() }
                if recovery.loop?.brief == nil { recovery.loop?.setBrief(brief) }
            }
            sessions[id]?.recoveryEvidence = recovery
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            readerError = "Session transcript unreadable. Showing stale data."; return false
        }
        reads.transcript(path)
        defer { try? handle.close() }
        let previous = tails[path] ?? checkpoints[path]
        var tail = previous ?? Tail(identity: identity, offset: 0)
        let firstOpen = previous == nil || tail.identity != identity || size < tail.offset
        if firstOpen {
            let stamp = NameStamp(inode: identity, size: size)
            if inspectedNames[path] != stamp {
                transcriptTitles[id] = nil; promptSummaries[id] = nil
                indexTitle(url, id: id); inspectedNames[path] = stamp
            }
            tail = Tail(identity: identity, offset: 0)
        }
        if firstOpen, size - tail.offset > 65_536 {
            tail.offset = size - 65_536; tail.partial.removeAll(keepingCapacity: false); tail.discarding = true
        }
        tail.sessionID = id
        if sessions[id]?.isLive(at: now) == true { tail.lastLiveAt = now }
        try? handle.seek(toOffset: tail.offset)
        var skipFragment = tail.discarding
        while let data = try? handle.read(upToCount: 65_536), !data.isEmpty {
            bytesRead += UInt64(data.count)
            tail.offset += UInt64(data.count)
            tail.partial.append(data)
            var lineStart = tail.partial.startIndex
            while let newline = tail.partial[lineStart...].firstIndex(of: 10) {
                let line = Data(tail.partial[lineStart..<newline])
                lineStart = tail.partial.index(after: newline)
                if skipFragment { skipFragment = false; continue }
                autoreleasepool { parse(line, id: id, now: now) }
            }
            // Compact once per chunk, rather than copying the remaining chunk
            // once for every JSONL record in an append burst.
            tail.partial = Data(tail.partial[lineStart...])
            // A corrupt/huge unfinished line cannot grow memory without bound.
            if tail.partial.count >= 65_536 { tail.partial = Data(); skipFragment = true }
        }
        tail.discarding = skipFragment
        if sessions[id]?.isLive(at: now) == true { tail.lastLiveAt = now }
        tails[path] = tail
        // A partial line stays in a hot tail. A cold checkpoint rereads it from its boundary.
        var checkpoint = tail
        checkpoint.offset -= UInt64(checkpoint.partial.count)
        checkpoint.partial = Data()
        checkpoints[path] = checkpoint
        return true
    }

    func releaseMemoryPressureCaches(now: Date = Date()) {
        tails = tails.filter { sessions[$0.value.sessionID]?.isLive(at: now) == true }
        assistantSentences = assistantSentences.filter { sessions[$0.key]?.isLive(at: now) == true }
        castEvidence = castEvidence.filter { sessions[$0.key]?.isLive(at: now) == true }
        spawnBriefs = spawnBriefs.filter { sessions[$0.key]?.isLive(at: now) == true }
        toolFailures = toolFailures.filter { sessions[$0.key]?.isLive(at: now) == true }
    }
    var retainedTailBytes: Int { tails.values.reduce(0) { $0 + $1.partial.count } }
    var tailCount: Int { tails.count }

    private let dateStyle = Date.ISO8601FormatStyle()
    private let fractionalDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private let dates = ISO8601DateFormatter()
    private let fractionalDates: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        if let date = try? (string.contains(".") ? fractionalDateStyle : dateStyle).parse(string) { return date }
        return fractionalDates.date(from: string) ?? dates.date(from: string)
    }

    /// Two records of one message (sent, then received) fall within this.
    static let sameMessage: TimeInterval = 10
    private var pendingBriefs: [String: (agent: String, down: Bool)] = [:]
    private var seenMail: [Int] = []
    private var sentMarks: [String: Date] = [:]
    private var receivedMarks: [String: Date] = [:]
    private var lastMail: [String: (kind: String, at: Date)] = [:]
    private static let notification = try! NSRegularExpression(pattern: "<task-notification>(.*?)</task-notification>", options: .dotMatchesLineSeparators)
    /// Messages between an owner and its agents, as the owner's transcript records them. Only the
    /// moment is kept, on the agent's own row; never a word of the message.
    private func readAgentMail(_ raw: [String: Any], id: String) {
        let type = raw["type"] as? String
        guard let at = date(raw["timestamp"]) else { return }
        func agentRow(_ raw: String) -> String? {
            let key = raw.hasPrefix("agent-") ? raw : "agent-" + raw
            let rows = sessions.keys.filter { $0.hasSuffix("/" + key) }
            return rows.count == 1 ? rows.first : nil
        }
        func mark(_ id: String, _ moment: WritableKeyPath<LiveSession, Date?>, received: Bool = false) {
            guard var row = sessions[id] else { return }
            // The sender's record and the receiver's record of one message land seconds apart: one
            // pulse. Two sends from the same side are two messages, however close.
            let other = received ? sentMarks[id] : receivedMarks[id]
            if moment == \LiveSession.briefedAt, let other, abs(at.timeIntervalSince(other)) < Self.sameMessage { return }
            if moment == \LiveSession.briefedAt { if received { receivedMarks[id] = at } else { sentMarks[id] = at } }
            if receivedMarks.count > 512 { receivedMarks.removeAll() }
            if sentMarks.count > 512 { sentMarks.removeAll() }
            row[keyPath: moment] = max(row[keyPath: moment] ?? .distantPast, at)
            sessions[id] = row
        }
        let message = raw["message"] as? [String: Any] ?? [:]
        let blocks = message["content"] as? [[String: Any]] ?? []
        for block in blocks {
            if block["type"] as? String == "tool_use", block["name"] as? String == "SendMessage", let tool = block["id"] as? String,
               let to = (block["input"] as? [String: Any])?["to"] as? String {
                if to == "main", id.contains("/agent-") { pendingBriefs[tool] = (id, false) }
                // A child writing to its own lead by id reports up its line, not down the lead's.
                else if id.contains("/agent-"), let target = agentRow(to),
                        target == sessions[id]?.parentId || agentStarters[id].map({ target.hasSuffix("/" + $0) }) == true { pendingBriefs[tool] = (id, false) }
                else if to.range(of: "^(agent-)?a[0-9a-f]{8,}$", options: .regularExpression) != nil { pendingBriefs[tool] = (to, true) }
                if pendingBriefs.count > 256 { pendingBriefs.removeAll() }
            } else if block["type"] as? String == "tool_result", let tool = block["tool_use_id"] as? String,
                      let sent = pendingBriefs.removeValue(forKey: tool), block["is_error"] as? Bool != true, Self.accepted(block["content"]) {
                if sent.down { if let row = agentRow(sent.agent) { mark(row, \.briefedAt) } }
                else { mark(sent.agent, \.handedBackAt) }
            }
        }
        let text: String
        switch type {
        case "queue-operation": guard raw["operation"] as? String == "enqueue" else { return }; text = raw["content"] as? String ?? ""
        case "user": text = message["content"] as? String ?? blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        default: return
        }
        // Justin, 8 Dec 2026: every message between agents animates, not only starts and ends. A
        // message reaches a running agent as a meta record in its own transcript, however the
        // sender addressed it; that is a message down its line.
        if id.contains("/agent-"), raw["isMeta"] as? Bool == true, text.contains("coordinator sent a message while you were working") {
            mark(id, \.briefedAt, received: true)
        }
        guard text.contains("<task-notification>") else { return }
        for match in Self.notification.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let body = String(text[range])
            func tag(_ name: String) -> String? {
                guard let open = body.range(of: "<\(name)>"), let close = body.range(of: "</\(name)>", range: open.upperBound..<body.endIndex) else { return nil }
                return String(body[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // "Agent … finished" and "Agent … is waiting on its own background work" both hand something back.
            guard let task = tag("task-id"), tag("status") == "completed", tag("summary")?.hasPrefix("Agent ") == true, let row = agentRow(task) else { continue }
            // The same notice is written when queued and again when it is read.
            var hasher = Hasher(); hasher.combine(task); hasher.combine(body.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            let print = hasher.finalize(), kind = tag("summary")?.contains("waiting on its own") == true ? "interim" : "done"
            if seenMail.contains(print) { continue }
            seenMail.append(print); if seenMail.count > 256 { seenMail.removeFirst(128) }
            if let last = lastMail[row], last.kind == kind, abs(at.timeIntervalSince(last.at)) < 5 { continue }
            lastMail[row] = (kind, at); if lastMail.count > 512 { lastMail.removeAll() }
            mark(row, \.handedBackAt)
        }
    }
    /// Queued, delivered or woken: the agent has it. A refusal says otherwise.
    private static func accepted(_ content: Any?) -> Bool {
        let text = (content as? String) ?? (content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? ""
        if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], let success = object["success"] as? Bool { return success }
        let lower = text.lowercased()
        return !["error", "failed", "not found", "not delivered", "undelivered"].contains { lower.contains($0) }
            && ["delivered", "queued", "resuming"].contains { lower.contains($0) }
    }

    private var toolFailures: [String: [String: String]] = [:]
    private var spawnBriefs: [String: [String: String]] = [:]
    private func readAgentOwnership(_ raw: [String: Any], id: String) {
        do {
            let result = raw["toolUseResult"] as? [String: Any] ?? [:]
            let progress = raw["data"] as? [String: Any] ?? [:]
            let message = raw["message"] as? [String: Any] ?? [:]
            let blocks = message["content"] as? [[String: Any]] ?? []
            for block in blocks where block["type"] as? String == "tool_use" && ["Agent", "Task"].contains(block["name"] as? String ?? "") {
                if let toolID = block["id"] as? String, let description = (block["input"] as? [String: Any])?["description"] as? String {
                    if spawnBriefs[id, default: [:]].count >= 256 { spawnBriefs[id] = [:] }
                    spawnBriefs[id, default: [:]][toolID] = String(description.prefix(4000))
                }
            }
            let toolID = raw["parentToolUseID"] as? String ?? blocks.first(where: { $0["type"] as? String == "tool_result" })?["tool_use_id"] as? String
            let spawnDescription = toolID.flatMap { spawnBriefs[id]?[$0] }
            let ids = [raw["agentId"] as? String, raw["agent_id"] as? String, result["agentId"] as? String, progress["agentId"] as? String]
                + blocks.compactMap { ($0["input"] as? [String: Any])?["agent_id"] as? String }
            for agent in ids.compactMap({ $0 }) {
                let key = agent.hasPrefix("agent-") ? agent : "agent-" + agent
                if let description = spawnDescription {
                    let root = id.components(separatedBy: "/agent-").first ?? id
                    let childID = root + "/" + key
                    var evidence = castEvidence[childID] ?? CastEvidence()
                    evidence.description = description
                    castEvidence[childID] = evidence
                    sessions[childID]?.taskBrief = description
                }
                if id.contains("/agent-") { continue }
                let paths = directoryAgentIDs.filter { $0.hasSuffix("/" + key) }
                if !paths.isEmpty {
                    agentOwners[key] = paths.count == 1 ? paths.first.flatMap { sessions[$0]?.parentId } : nil
                    continue
                }
                agentOwners[key] = id
                for oldID in Array(sessions.keys) where oldID.hasSuffix("/" + key) && sessions[oldID]?.parentId != id {
                    guard var child = sessions.removeValue(forKey: oldID) else { continue }
                    child.id = id + "/" + key; child.parentId = id; child.cliSessionId = sessions[id]?.cliSessionId
                    sessions[child.id] = child
                    signalAt[child.id] = signalAt.removeValue(forKey: oldID)
                }
            }
        }
    }

    private static func brief(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384) else { return nil }
        return brief(in: String(decoding: data, as: UTF8.self))
    }
    /// The prompt's own words from a record that may be cut short: never the fields around it.
    static func brief(in text: String) -> String? {
        guard let user = text.range(of: #""role":"user""#),
              let content = text.range(of: #""content":"#, range: user.upperBound..<text.endIndex) else { return nil }
        var rest = text[content.upperBound...].drop(while: \.isWhitespace)
        if rest.first == "[" {
            guard let words = rest.range(of: #""text":"#) else { return nil }
            rest = rest[words.upperBound...].drop(while: \.isWhitespace)
        }
        guard rest.first == "\"" else { return nil }
        var raw = "", escaped = false
        for character in rest.dropFirst().prefix(WorkerCasting.promptLimit) {
            if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { break }
            raw.append(character)
        }
        // Drop an escape cut in half at the end.
        for drop in 0...min(6, raw.count) {
            if let decoded = try? JSONDecoder().decode(String.self, from: Data(("\"" + raw.dropLast(drop) + "\"").utf8)) { return decoded.isEmpty ? nil : decoded }
        }
        return nil
    }

    private func parse(_ data: Data, id: String, now: Date) {
        let auditStart = auditAppends ? Date() : nil
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        readTitle(raw, id: id)
        readAgentOwnership(raw, id: id)
        readAgentMail(raw, id: id)
        guard var row = sessions[id] else { return }
        if let cwd = raw["cwd"] as? String, cwd.hasPrefix("/") { row.cwd = cwd; sessions[id]?.cwd = cwd }
        // CLI lifecycle records can close a row, but never advance conversation
        // freshness or change which transcript tool call is pending.
        if ["session_end", "result"].contains(raw["type"] as? String ?? ""),
           let timestamp = date(raw["timestamp"]), timestamp >= (signalAt[id] ?? .distantPast) {
            row.state = .ended
            sessions[id] = row
            return
        }
        // Only timestamped conversation records establish liveness. Ledger/metadata writes
        // and file mtime never advance the recovery clock or reopen a completed turn.
        guard SessionRecoveryEvidence.isConversation(raw), let stamped = date(raw["timestamp"]) else { return }
        let timestamp = stamped
        var recovery = row.recoveryEvidence ?? SessionRecoveryEvidence()
        let recoveryStart = auditAppends ? Date() : nil
        recovery.observe(raw, at: timestamp)
        // An agent woken by a message starts a new turn, even when the record is marked meta.
        if id.contains("/agent-"), raw["type"] as? String == "user" {
            let content = (raw["message"] as? [String: Any])?["content"]
            let parts = content as? [[String: Any]] ?? []
            let words = content as? String ?? parts.compactMap { $0["text"] as? String }.joined()
            if !words.isEmpty, !words.hasPrefix("[Request interrupted"), !parts.contains(where: { $0["type"] as? String == "tool_result" }) {
                recovery.turnEnded = false; recovery.turnStartedAt = timestamp
            }
        }
        let presentationStart = auditAppends ? Date() : nil
        if let auditStart, let recoveryStart, let presentationStart {
            appendAudit.decode += recoveryStart.timeIntervalSince(auditStart) * 1000
            appendAudit.recovery += presentationStart.timeIntervalSince(recoveryStart) * 1000
        }
        row.recoveryEvidence = recovery
        sessions[id]?.recoveryEvidence = recovery
        // Old prefixes and replayed records cannot undo a newer hook end/start edge.
        guard timestamp >= (signalAt[id] ?? .distantPast) else { return }
        let message = raw["message"] as? [String: Any] ?? [:]
        let type = raw["type"] as? String ?? ""
        let role = message["role"] as? String ?? type
        guard ["assistant", "user", "session_end", "result"].contains(role) || type == "session_end" else { return }
        signalAt[id] = timestamp
        if recovery.turnEnded && !recovery.exited { row.lastTurnEndedAt = max(row.lastTurnEndedAt ?? .distantPast, timestamp) }
        if row.lastActivityAt == .distantPast { row.startedAt = timestamp }
        row.lastActivityAt = max(row.lastActivityAt, timestamp)
        if let category = raw["agent"] as? String, DroneRegistry.drones.contains(where: { $0.category == category }) { row.droneCategory = category }
        let blocks = message["content"] as? [[String: Any]] ?? []
        if type == "session_end" || type == "result" {
            row.state = .ended; row.tool = nil; row.pendingToolCall = nil
        } else if role == "assistant" {
            if let model = message["model"] as? String, !model.isEmpty { row.model = model }
            let text = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if !text.isEmpty { assistantSentences[id] = SessionStatusSentence.make(tool: nil, assistant: text) }
            for tool in blocks where tool["type"] as? String == "tool_use" {
                if let key = tool["id"] as? String {
                    if toolFailures[id, default: [:]].count >= 256 { toolFailures[id] = [:] }
                    toolFailures[id, default: [:]][key] = SessionStatusSentence.make(tool: tool["name"] as? String, input: tool["input"] as? [String: Any] ?? [:], failed: true)
                }
            }
            if let tool = blocks.last(where: { $0["type"] as? String == "tool_use" }) {
                row.tool = tool["name"] as? String
                row.pendingToolCall = row.tool.map { LiveSession.ToolCall(tool: $0, input: tool["input"] as? [String: Any] ?? [:]) }
                row.state = row.tool == "AskUserQuestion" ? .waiting_on_user : .tool
                row.status = SessionStatusSentence.make(tool: row.tool, input: tool["input"] as? [String: Any] ?? [:], assistant: assistantSentences[id] ?? "", fallback: row.isAgent ? row.agentTaskTitle : row.displayTitle)
                row.lastAction = row.status
            } else {
                row.tool = nil; row.pendingToolCall = nil
                row.state = recovery.cleanlyEnded || raw["isApiErrorMessage"] as? Bool == true ? .idle : .thinking
                if !text.isEmpty { row.status = SessionStatusSentence.make(tool: nil, assistant: text) }
            }
        } else {
            // An agent's last act is handing its result over with one of these tools.
            let handover = ["StructuredOutput", "SubagentHandback"].contains(row.tool ?? "") && id.contains("/agent-")
            let failedCall = row.pendingToolCall
            row.state = .thinking; row.tool = nil; row.pendingToolCall = nil; row.status = "Thinking"
            let spoken = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            let finished = handover && blocks.contains { $0["type"] as? String == "tool_result" && $0["is_error"] as? Bool != true }
            if spoken.hasPrefix("[Request interrupted by user") || finished {
                // Cancelled, or delivered its result: nothing follows in this transcript.
                row.state = id.contains("/agent-") ? .ended : .idle
                row.status = finished ? "Done" : "Stopped"
            }
            else if let outcome = blocks.last(where: { $0["type"] as? String == "tool_result" }) {
                // What a tool returned is evidence, not what the session is doing: never its status.
                row.status = outcome["is_error"] as? Bool == true ? ((outcome["tool_use_id"] as? String).flatMap { toolFailures[id]?[$0] } ?? failedCall?.failureSentence ?? SessionStatusSentence.make(tool: failedCall?.tool, failed: true)) : assistantSentences[id] ?? "Thinking"
                if outcome["is_error"] as? Bool == true { row.lastAction = row.status }
            }
        }
        let description = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        var evidence = castEvidence[id] ?? CastEvidence()
        evidence.type = raw["agent_type"] as? String ?? evidence.type
        if id.contains("/agent-") { if evidence.prompt == nil, role == "user", !description.isEmpty { evidence.prompt = String(description.prefix(WorkerCasting.promptLimit)) } }
        else if evidence.description == nil, !description.isEmpty { evidence.description = String(description.prefix(4000)) }
        evidence.explicit = raw["agent"] as? String ?? evidence.explicit
        if let tool = row.tool, castDecided[id] == nil { evidence.used(tool) }
        if let tool = row.tool { evidence.tools.insert(String(tool.prefix(120))); if evidence.tools.count > 32 { evidence.tools = Set(evidence.tools.sorted().prefix(32)) } }
        castEvidence[id] = evidence
        row.droneCategory = category(for: row)
        recordCastWork(row, at: row.lastActivityAt)
        if let presentationStart { appendAudit.presentation += Date().timeIntervalSince(presentationStart) * 1000 }
        sessions[id] = row
        if let parent = row.parentId, var owner = sessions[parent], !owner.isArchived, owner.state != .ended {
            owner.lastActivityAt = max(owner.lastActivityAt, row.lastActivityAt)
            sessions[parent] = owner
        }
    }

    /// Hook payloads are the same local JSON objects already used by lifecycle routes.
    func hook(_ event: String, body: [String: Any], now: Date = Date()) async {
        let hookSession = body["session_id"] as? String ?? ""
        if event == "Notification" {
            guard let pre = permissionPreTools[hookSession],
                  SessionRecoveryEvidence.recent(pre.at, now: now, window: 3600),
                  PermissionHookPrompt.matches(body, call: pre.call) else { return }
        }
        if event == "PermissionRequest" { return }
        if event == "PreToolUse" {
            permissionPreTools[hookSession] = (LiveSession.ToolCall(tool: body["tool_name"] as? String ?? "", input: body["tool_input"] as? [String: Any] ?? [:]), now)
        } else if ["PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "SessionStart", "Stop", "SessionEnd"].contains(event) {
            permissionPreTools[hookSession] = nil
        }
        eventObservedAt = now
        let ref = body["session_ref"] as? String ?? body["session_id"] as? String ?? body["sessionId"] as? String
        // A known session takes the hook signal immediately; disk reconciliation is coalesced.
        // Only a session not seen yet needs a synchronous refresh to resolve its desktop id.
        if let path = body["transcript_path"] as? String, let ref, SessionLink.canOpen(ref),
           Self.resolve(ref, in: sessions) == nil {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let roots = (["default"] + ((try? ClaudeAccounts(home: home).load().accounts) ?? [])).compactMap { ClaudeAccount($0)?.projects(home: home).path }
            if roots.contains(where: { url.path.hasPrefix($0 + "/") }), url.pathExtension == "jsonl" {
                indexTitle(url, id: ref)
            }
        }
        // Publish the hook before disk reconciliation, including first-seen CLI ids.
        // Existing desktop aliases are already in memory from startup.
        scheduleRefresh(now: now, reason: "hook")
        let existingAgents = (body["agent_id"] as? String).map { agent in
            sessions.values.filter { $0.id.hasSuffix("/" + (agent.hasPrefix("agent-") ? agent : "agent-" + agent)) }
        } ?? []
        let existingAgent = existingAgents.count == 1 ? existingAgents.first : nil
        guard let ref = ref ?? existingAgent?.parentId, SessionLink.canOpen(ref) else { return }
        let pathOwner: String? = (body["transcript_path"] as? String).flatMap { path in
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let roots = (["default"] + ((try? ClaudeAccounts(home: home).load().accounts) ?? [])).compactMap { ClaudeAccount($0)?.projects(home: home).path }
            guard roots.contains(where: { url.path.hasPrefix($0 + "/") }), url.pathExtension == "jsonl" else { return nil }
            let cli = url.deletingLastPathComponent().lastPathComponent == "subagents"
                ? url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent
            return Self.resolve(cli, in: sessions) ?? cli
        }
        let evidenceOwner = (body["agent_id"] as? String).flatMap { agentOwners[$0.hasPrefix("agent-") ? $0 : "agent-" + $0] }
        let owner = pathOwner ?? evidenceOwner ?? Self.resolve(ref, in: sessions) ?? ref
        let agent = (body["agent_id"] as? String).map { $0.hasPrefix("agent-") ? String($0.dropFirst(6)) : $0 }
        let worker = body["worker_id"] as? String
        let id = event.hasPrefix("Codex") ? (worker ?? "worker-unknown") : (event.hasPrefix("Subagent") ? owner + "/agent-" + (agent ?? "unknown") : owner)
        var row = sessions[id] ?? LiveSession(id: id, cliSessionId: ref, parentId: event.hasPrefix("Subagent") || event.hasPrefix("Codex") ? owner : nil,
            title: knownTitle(for: id, cli: ref) ?? (event.hasPrefix("Subagent") ? "Agent"
                : SessionTitle.plain(body["session"] as? String ?? body["title"] as? String ?? "")), startedAt: now, lastActivityAt: now)
        row.lastActivityAt = now
        if id == owner { row.isHeadless = desktopTitles[owner] == nil }
        row.isRunning = managedProcessIDs.contains(id); row.processGone = nil
        var evidence = castEvidence[id] ?? CastEvidence()
        evidence.type = body["agent_type"] as? String ?? body["subagent_type"] as? String ?? evidence.type
        evidence.description = (body["description"] as? String).map { String($0.prefix(4000)) } ?? evidence.description
        // A worker's start hook sends a guess, matched on any name in its brief, paths included.
        if !row.isAgent { evidence.explicit = body["category"] as? String ?? evidence.explicit }
        if let tool = body["tool_name"] as? String { evidence.tools.insert(String(tool.prefix(120))); if evidence.tools.count > 32 { evidence.tools = Set(evidence.tools.sorted().prefix(32)) } }
        castEvidence[id] = evidence
        if let description = body["description"] as? String ?? body["title"] as? String, !description.isEmpty, id != owner { row.title = String(description.prefix(160)); row.taskBrief = row.title }
        row.droneCategory = category(for: row)
        if let parent = sessions[owner], id != owner { row.isExcluded = parent.isExcluded; row.isArchived = parent.isArchived }
        if ["PostToolUse", "PostToolUseFailure", "UserPromptSubmit", "SessionStart", "Stop", "SubagentStop", "SessionEnd", "CodexStop"].contains(event) {
            row.pendingToolCall = nil; row.permissionRequested = nil; row.desktopNeedsUser = nil; row.desktopQuestion = nil; row.permissionClearedAt = now
        }
        switch event {
        case "Notification", "PermissionRequest":
            row.state = .waiting_on_user
            row.permissionRequested = true
            row.tool = row.pendingToolCall?.tool ?? row.tool
            row.status = "Waiting on you" + (row.pendingToolCall.map { " · " + $0.label } ?? " · Permission requested")
        case "Stop": row.lastTurnEndedAt = now; row.state = .ended; row.tool = nil; row.status = "Done"
        case "SubagentStop", "SessionEnd", "CodexStop": row.state = .ended; row.tool = nil; row.status = "Done"
        case "PostToolUseFailure":
            row.state = .thinking; row.tool = nil
            row.status = SessionStatusSentence.make(tool: body["tool_name"] as? String, input: body["tool_input"] as? [String: Any] ?? [:], failed: true)
            row.lastAction = row.status
        case "PreToolUse":
            row.tool = body["tool_name"] as? String
            row.permissionRequested = nil
            row.pendingToolCall = row.tool.map { LiveSession.ToolCall(tool: $0, input: body["tool_input"] as? [String: Any] ?? [:]) }
            row.state = row.tool == "AskUserQuestion" ? .waiting_on_user : .tool
            row.status = SessionStatusSentence.make(tool: row.tool, input: body["tool_input"] as? [String: Any] ?? [:], assistant: assistantSentences[id] ?? "", fallback: row.isAgent ? row.agentTaskTitle : row.displayTitle)
            row.lastAction = row.status
        default:
            if row.state == .ended { row.startedAt = now }
            row.state = .thinking; row.tool = nil; row.status = "Thinking"
        }
        var recovery = row.recoveryEvidence ?? SessionRecoveryEvidence()
        recovery.hook(event, body: body, at: now)
        row.recoveryEvidence = recovery
        recordCastWork(row, at: now)
        sessions[id] = row
        if event == "PreToolUse", row.tool == "Agent" || row.tool == "Task" {
            let input = body["tool_input"] as? [String: Any] ?? [:]
            if let agentID = body["agent_id"] as? String ?? input["agent_id"] as? String {
                let childID = owner + "/" + (agentID.hasPrefix("agent-") ? agentID : "agent-" + agentID)
                var child = sessions[childID] ?? LiveSession(id: childID, cliSessionId: row.cliSessionId, parentId: owner,
                    title: input["description"] as? String ?? "Agent", startedAt: now, lastActivityAt: now)
                child.lastActivityAt = now; child.state = .thinking
                var childEvidence = castEvidence[childID] ?? CastEvidence()
                childEvidence.type = input["subagent_type"] as? String ?? childEvidence.type
                childEvidence.prompt = (input["prompt"] as? String).map { String($0.prefix(WorkerCasting.promptLimit)) } ?? childEvidence.prompt
                childEvidence.description = (input["description"] as? String).map { String($0.prefix(4000)) } ?? childEvidence.description
                castEvidence[childID] = childEvidence
                child.droneCategory = category(for: child)
                sessions[childID] = child
            }
        }
        signalAt[id] = now
        await publish(now: now)
    }

    func log(for cli: String) async throws -> String {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let queue = home.appendingPathComponent(".claude/pulsar/session-requests")
        if let data = try? Data(contentsOf: queue.appendingPathComponent("launches.json")),
           let records = try? decoder.decode([LaunchedSession].self, from: data),
           let record = records.first(where: { $0.sessionId == cli }),
           let route = record.modelRoute, route.provider != .claude, SessionLauncher.safeID(record.requestId) {
            let fd = Darwin.open(queue.appendingPathComponent(record.requestId + ".cli.log").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileNoSuchFile) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadNoPermission) }
            let size = try handle.seekToEnd()
            try handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
            return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        }
        var urls = await reader.transcriptURLs(cliIDs: [cli], anyAge: true)
        for index in accountIndexes.values { urls += index.files(cliIDs: [cli], anyAge: true) }
        guard let url = urls.first(where: { $0.deletingPathExtension().lastPathComponent == cli }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
        return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
    }

    private static func resolve(_ ref: String, in sessions: [String: LiveSession]) -> String? {
        if sessions[ref] != nil { return ref }
        if sessions["local_" + ref] != nil { return "local_" + ref }
        return sessions.values.first { $0.parentId == nil && $0.cliSessionId == ref }?.id
    }

    private func publish(now: Date, changedIDs: Set<String>? = nil) async {
        tails = tails.filter { sessions[$0.value.sessionID]?.isLive(at: now) == true || sessions[$0.value.sessionID]?.recoveryEvidence?.needsMonitoring == true || now.timeIntervalSince($0.value.lastLiveAt) < tailRetention }
        let next = changedIDs.map { incrementalSnapshot(ids: $0, now: now) } ?? makeSnapshot(now: now)
        // Elapsed is derived on request; it must not generate periodic UI/SSE traffic.
        var comparable = next
        comparable.eventObservedAt = nil
        countAudit("publish_attempt")
        if comparable != lastPublished {
            publishCount += 1
            countAudit("publish_changed")
            let wireChanged = updateWire(comparable, changedIDs: changedIDs)
            lastPublished = comparable
            eventObservedAt = nil
            if !listeners.isEmpty {
                var candidate = comparable
                candidate.eventObservedAt = next.eventObservedAt
                enqueueUI(candidate, force: false)
            }
            if wireChanged { await scheduleBroadcast() }
        }
        let workingDeadlines = next.live.filter { $0.activity(now: now) == .working }.map { $0.lastActivityAt.addingTimeInterval(90) }
        let liveDeadlines = next.live.filter { !$0.isRunning && !$0.hasOpenQuestion }.map { $0.lastActivityAt.addingTimeInterval($0.isUnnamedOneShot ? LiveSession.oneShotLinger : ActiveSessionRule.lifetime) }
        let tailDeadlines = tails.values.filter { sessions[$0.sessionID]?.isLive(at: now) != true && sessions[$0.sessionID]?.recoveryEvidence?.needsMonitoring != true }
            .map { $0.lastLiveAt.addingTimeInterval(tailRetention) }
        // A finished row fades, then leaves; a dead row is not drawn at all (MapPresence).
        let fadeDeadlines = next.live.filter { next.presence[$0.id] == .finished || next.presence[$0.id] == nil }.map { $0.lastActivityAt.addingTimeInterval(MapPresence.fade) }
            + next.live.filter { $0.isAgent && ($0.state == .thinking || $0.state == .tool) }.map { $0.lastActivityAt.addingTimeInterval(LiveSession.quietLimit) }
            + next.live.filter { $0.agentOpen == true }.map { $0.lastActivityAt.addingTimeInterval(LiveSession.openAgentLimit) }
        let castDeadlines = castWork.map { $0.timestamp.addingTimeInterval(7200) }
        // Just past the boundary: exactly seven days is still inside the window.
        let windowDeadlines = ageOut.map { [$0.addingTimeInterval(0.05)] } ?? []
        let deadline = (workingDeadlines + liveDeadlines + fadeDeadlines + tailDeadlines + castDeadlines + windowDeadlines).filter { $0 > now }.min()
        guard deadline != expiryDeadline else { return }
        expiry?.cancel(); expiry = nil; expiryDeadline = deadline
        if let deadline {
            let delay = max(0.01, deadline.timeIntervalSince(now))
            expiry = Task { [weak self] in
                do { try await SafeSleep.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.deadlineElapsed()
            }
        }
    }
    private func deadlineElapsed() async {
        expiry = nil; expiryDeadline = nil
        countAudit("deadline")
        await recheckWindow()
        await publish(now: Date())
    }

}

@MainActor
final class LiveSessionStore: ObservableObject {
    static let shared = LiveSessionStore()
    @Published private(set) var snapshot = LiveSessionsSnapshot()
    @Published private(set) var updatedAt: Date?
    @Published private(set) var readerError: String?
    /// False until the first scan lands; counts before then would read as a real zero.
    @Published private(set) var scanned: Bool
    func presentation(for row: LiveSession, now: Date, waitingOnYou: Bool = false) -> SessionActivityPresentation {
        SessionActivityPresentation(activity: AgentBreakdown.activity(row, now: now, stale: readerError != nil, waiting: waitingOnYou), lastActivityAt: row.lastActivityAt)
    }
    func presentation(for source: SessionSource, now: Date, waitingOnYou: Bool = false) -> SessionActivityPresentation {
        if let row = snapshot.sessions.first(where: { $0.id == source.id }) {
            return presentation(for: row, now: now, waitingOnYou: waitingOnYou)
        }
        return SessionActivityPresentation(activity: (readerError == nil ? source.activity : .stale)
            .resolving(waitingOnYou: waitingOnYou), lastActivityAt: source.lastActivityAt)
    }
    func retry() { Task { await engine.refresh(); stop(); start() } }
    var freshnessLabel: String {
        let state = readerError == nil ? "Updated" : (readerError?.localizedCaseInsensitiveContains("stale") == true ? "Stale" : "Disconnected")
        guard let updatedAt else { return state + " · no successful update yet" }
        return state + " · last successful update " + updatedAt.formatted(date: .omitted, time: .standard)
    }
    private var task: Task<Void, Never>?
    private let engine: LiveSessions
    private var startup: Task<Void, Never>?
    init(snapshot: LiveSessionsSnapshot = LiveSessionsSnapshot(), engine: LiveSessions = .shared) {
        self.snapshot = snapshot; self.readerError = snapshot.readerError; self.engine = engine
        scanned = snapshot != LiveSessionsSnapshot()
    }
    func stop() { task?.cancel(); task = nil; startup?.cancel(); startup = nil }
    /// The session a spoken line names beside its speaker. Lines from Pulsar's own seat, or its
    /// agents, name nothing: that seat is Pulsar, not a session. Others name their session.
    func lineSource(sessionRef: String?, fallback: String?, seat: String? = OrchestratorSeat.registeredID()) -> String? {
        if OrchestratorSeat.sameSession(sessionRef, seat) { return nil }
        if let sessionRef, let row = snapshot.sessions.first(where: { OrchestratorSeat.sameSession($0.id, sessionRef) || $0.cliSessionId == sessionRef }),
           row.isOrchestratorSeat { return nil }
        return title(sessionRef: sessionRef, fallback: fallback)
    }
    func title(sessionRef: String?, fallback: String?) -> String? {
        if let sessionRef, let row = snapshot.sessions.first(where: { $0.id == sessionRef || $0.id == "local_" + sessionRef || $0.cliSessionId == sessionRef }) { return row.displayTitle }
        return fallback.flatMap { SessionTitle.isMeaningful($0) ? SessionTitle.plain($0) : nil }
    }
    func installUISnapshot(_ value: LiveSessionsSnapshot) {
        precondition(UISnapshotMode.enabled)
        apply(value)
    }
    /// Transport latency stamps are diagnostic, not presentation state. A duplicate
    /// snapshot must not invalidate every session/map/inbox subscriber.
    func apply(_ value: LiveSessionsSnapshot, now: Date = Date()) {
        if !scanned { scanned = true }
        if snapshot.sessions != value.sessions || snapshot.castWork != value.castWork
            || snapshot.readerError != value.readerError || snapshot.workingIDs != value.workingIDs { snapshot = value }
        if readerError != value.readerError { readerError = value.readerError }
        if value.readerError == nil && updatedAt.map({ Int($0.timeIntervalSince1970 / 60) }) != Int(now.timeIntervalSince1970 / 60) { updatedAt = now }
    }
    func start() {
        guard !UISnapshotMode.enabled else { return }
        guard task == nil else { return }
        task = Task {
            let stream = await engine.updates()
            // Subscribe before warming the disk index: hooks must reach the UI
            // while a large historical archive is still being indexed.
            startup = Task { await engine.start() }
            for await next in stream {
                guard !Task.isCancelled else { return }
                apply(next)
                PermissionCenter.shared.observe(next)
            }
            readerError = "Session reader stopped. Showing stale data."
        }
    }
}
