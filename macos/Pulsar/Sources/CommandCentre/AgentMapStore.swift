import AppKit
import Combine
import CryptoKit
import Foundation
import SwiftUI

/// The Command Centre's view of the user's Claude Code sessions.
///
/// Read-only, and read from this Mac only: the Claude desktop app's own session
/// records (`~/Library/Application Support/Claude/claude-code-sessions/<scope>/local_*.json`)
/// and its sidebar config (`claude_desktop_config.json` → `epitaxyPrefs`). Nothing
/// here writes to Claude's files, and no session data is ever bundled with Pulsar.
///
/// The derivation rules (scope, nesting, states, roles, deep link) deliberately
/// match the Orbit Chief of Staff mod's `data.js`, so both surfaces show the same
/// tree. The few things that are personal — which session is the Chief of Staff,
/// which title words count as regions, which drone voices an orchestrator — live
/// in a shared user config, `~/.claude/command-centre.json` (see `CommandCentreConfig`).
struct AgentNode: Identifiable, Hashable, Sendable {
    enum Role: String, Sendable { case chiefOfStaff, orchestrator, program, region }
    enum State: String, Sendable {
        case running, stalled, waiting, blocked, done, idle, archived

        var label: String {
            switch self {
            case .running: return "Firing"
            case .stalled: return "Stalled"
            case .waiting: return "Waiting on you"
            case .blocked: return "Blocked"
            case .done: return "Done"
            case .idle: return "Idle"
            case .archived: return "Archived"
            }
        }
        var color: Color {
            switch self {
            case .running: return DesignTokens.working
            case .stalled: return DesignTokens.stale
            case .waiting: return DesignTokens.warning
            case .blocked: return DesignTokens.danger
            case .done: return DesignTokens.success
            case .idle: return DesignTokens.idle
            case .archived: return DesignTokens.stale
            }
        }
    }

    let id: String
    var title: String
    var depth: Int
    let role: Role
    let region: String?
    var state: State
    let detail: String
    /// Complete supplied report fields, kept separately from the short board summary.
    var sourceReport: String = ""
    var statusDetail: String = ""
    let openPRs: Int
    var prs: [PR] = []
    /// Proposal cards this session put up that the user hasn't started or dismissed.
    var proposals: [Proposal] = []
    let lastActivityAt: Double
    var scheduledTaskId: String?
    var runCount = 1
    var olderRuns: [AgentNode] = []
    var reviewReady = false
    var hasClaude = false
    var hasCodex = false
    /// Claude Code (CLI) session ids behind this desktop session — how Pulsar's
    /// sub-agent hooks and spoken lines name it.
    var cliIds: [String] = []
    var workingDirectories: [String] = []
    /// Named Pulsar agents (sub-agent drones) working in this session right now.
    var agents: [String] = []
    var remoteControl: Bool? = nil
    var bridgeSessionId: String? = nil
    var children: [AgentNode]

    var context: SessionContext {
        SessionContext(id: id, title: title, ask: detail, suggestedReply: "", section: region)
    }

    /// True when a spoken line's `session_ref` (host id minus `local_`, or a
    /// CLI session id) points at this session.
    func matches(sessionRef ref: String?) -> Bool {
        guard let ref, !ref.isEmpty else { return false }
        return id == ref || id == "local_" + ref || cliIds.contains(ref)
    }
}

struct PR: Hashable, Sendable { let number: Int; let url: String?; let state: String }
struct Proposal: Hashable, Sendable {
    let id: String
    let title: String
    let createdAt: Double
    var instruction: String = ""
}

/// One thing waiting on the user, from any session.
struct NeedsItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case question = "Question", reviewReady = "Review ready", blocked = "Blocked", proposal = "Proposal", pr = "Pull request" }
    let id: String
    let kind: Kind
    let session: AgentNode
    let text: String
    /// ms since epoch — when it started waiting (best available signal).
    let since: Double
    var link: URL?

    var tier: Int {
        switch kind {
        case .blocked: return 0
        case .question: return 1
        case .reviewReady: return 2
        case .pr: return 3
        case .proposal: return 4
        }
    }
}

struct AgentSection: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let roots: [AgentNode]
    var color: String? = nil
}

struct AgentMapSnapshot: Equatable, Sendable {
    var chiefOfStaff: AgentNode?
    var drones: [Drone] = []

    /// Exact owning session only; nil is the Command Centre core.
    func activeDrones(sessionID: String?) -> [Drone] {
        drones.filter { $0.sessionID == sessionID }.sorted { $0.id < $1.id }
    }
    var sections: [AgentSection] = []
    var workloadNodes: [AgentNode] = []
    var seatNodes: [AgentNode] = []
    var tuckSessions: [TuckAway.Session] = []
    var liveAgentParents: [String: [String]] = [:]
    var sessionFileCount = 0
    var error: String?

    var refreshedAt: Date?
    var staleReason: String?
    /// Flat records are the authority, before any presentation cap or routine fold.
    var requestNodes: [AgentNode] {
        var seen = Set<String>()
        func flatten(_ node: AgentNode) -> [AgentNode] { [node] + node.olderRuns.flatMap(flatten) + node.children.flatMap(flatten) }
        return (workloadNodes + allNodes.flatMap(flatten)).filter { seen.insert($0.id).inserted }
    }
    var requests: [NeedsItem] { needs(quiet: nil) }
    var attention: [AgentNode] {
        requestNodes.filter { $0.state == .waiting || $0.state == .blocked }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// Active needs and quiet needs share the same urgency ordering.
    var needs: [NeedsItem] { needs(quiet: false) }
    var quietNeeds: [NeedsItem] { needs(quiet: true) }

    /// Everything waiting on the user, by urgency then oldest first: questions and blocks from
    /// the session's own end-of-turn summary, unanswered proposal cards, and
    /// open PRs on sessions that have finished their part.
    private func needs(quiet: Bool?) -> [NeedsItem] {
        let quietCutoff = Date().timeIntervalSince1970 * 1000 - 3 * 24 * 60 * 60 * 1000
        var out: [NeedsItem] = []
        for n in requestNodes where n.state != .archived {
            if n.state == .blocked || n.state == .waiting {
                out.append(NeedsItem(
                    id: "\(n.id):ask:\(Self.requestFingerprint(n.detail))", kind: n.state == .blocked ? .blocked : (n.reviewReady ? .reviewReady : .question),
                    session: n, text: n.detail.isEmpty ? "Waiting for your reply." : n.detail, since: n.lastActivityAt))
            }
            for p in n.proposals {
                out.append(NeedsItem(id: "\(n.id):proposal:\(p.id)", kind: .proposal, session: n,
                                     text: "Proposed a new session: \(p.title)", since: p.createdAt))
            }
            if n.state == .done || n.state == .idle {
                for pr in n.prs where pr.state == "OPEN" {
                    out.append(NeedsItem(id: "\(n.id):pr:\(pr.number)", kind: .pr, session: n,
                                         text: "PR #\(pr.number) is open — review or merge.", since: n.lastActivityAt,
                                         link: pr.url.flatMap(URL.init(string:))))
                }
            }
        }
        return out.filter { quiet == nil || ($0.since < quietCutoff) == quiet }.sorted {
            if $0.tier != $1.tier { return $0.tier < $1.tier }
            if $0.since != $1.since { return $0.since < $1.since }
            return $0.id < $1.id
        }
    }

    // Hasher is process-randomised; persisted acceptance needs a stable request id.
    static func requestFingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    func needsSessions() -> [AgentNode] {
        var seen = Set<String>()
        return needs.map(\.session).filter { seen.insert($0.id).inserted }
    }

    var needsSessionCount: Int { needsSessions().count }
    var needsRequestCount: Int { needs.count }

    func source(for ref: String) -> SessionSource? {
        let nodes = requestNodes + seatNodes
        guard let node = nodes.first(where: { $0.matches(sessionRef: ref) }), !node.title.isEmpty else { return nil }
        func contains(_ root: AgentNode) -> Bool {
            root.id == node.id || root.olderRuns.contains { $0.id == node.id } || root.children.contains(where: contains)
        }
        let section = sections.first { $0.roots.contains(where: contains) }
        return SessionSource(id: node.id, title: node.title, section: section?.name, sectionColor: section?.color)
    }

    func activeScope(tucked: (String) -> Bool) -> [AgentNode] {
        requestNodes.filter { $0.state != .archived && !tucked($0.id) }
    }

    func runningSessions(tucked: (String) -> Bool) -> [AgentNode] {
        activeScope(tucked: tucked).filter { $0.state == .running }
    }

    func applyingLive(_ live: LiveSessionsSnapshot) -> AgentMapSnapshot {
        let active = Dictionary(uniqueKeysWithValues: live.live.map { ($0.id, $0) })
        let now = Date()
        func fill(_ value: AgentNode) -> AgentNode {
            var node = value
            node.children = node.children.map(fill)
            node.olderRuns = node.olderRuns.map(fill)
            if let row = active[node.id] {
                node.title = row.displayTitle
                // A command, a background job or its agents carry the turn on, however quiet the
                // transcript is: working, never grey (11 Dec 2026).
                let working = row.activity(now: now) == .working || live.presence[row.id].map { ![.finished, .waitingForMessage, .waitingOnYou].contains($0) } == true
                switch row.state {
                case .waiting_on_user: node.state = row.hasOpenQuestion ? .waiting : working ? .running : .idle
                case .thinking, .tool: node.state = .running
                case .idle:
                    if working { node.state = .running }
                    else if node.state == .running || node.state == .stalled { node.state = .idle }
                case .ended: node.state = working ? .running : .done
                }
            } else if node.state == .running { node.state = .idle }
            return Self.carriedByChildren(node)
        }
        var out = self
        out.liveAgentParents = Dictionary(grouping: live.sessions.filter { $0.id.contains("/agent-") && $0.parentId != nil }, by: {
            String($0.id.split(separator: "/").last!.dropFirst(6))
        }).mapValues { Array(Set($0.compactMap(\.parentId))).sorted() }
        out.workloadNodes = workloadNodes.map(fill)
        out.sections = sections.map { AgentSection(id: $0.id, name: $0.name, roots: $0.roots.map(fill), color: $0.color) }
        out.chiefOfStaff = chiefOfStaff.map(fill)
        return out
    }

    /// A session whose child sessions still work is waiting on them: never idle or stalled.
    static func carriedByChildren(_ node: AgentNode) -> AgentNode {
        guard node.state == .idle || node.state == .stalled, node.children.contains(where: { $0.state == .running }) else { return node }
        var out = node
        out.state = .running
        return out
    }

    var stalledCount: Int { requestNodes.filter { $0.state == .stalled }.count }

    var allNodes: [AgentNode] {
        var out: [AgentNode] = []
        func walk(_ n: AgentNode) { out.append(n); n.children.forEach(walk) }
        chiefOfStaff.map(walk)
        sections.forEach { $0.roots.forEach(walk) }
        return out
    }
}

// MARK: - Shared user config

/// `~/.claude/command-centre.json` — shared with the Orbit Chief of Staff mod.
///
///     { "chiefOfStaffSessionId": "local_…", "regions": ["AU", "NZ"],
///       "drones": { "local_…": "nova" } }
///
/// Every key is optional. Pulsar only ever adds `chiefOfStaffSessionId` when it
/// is missing and it detected one, and preserves every other key it finds.
struct CommandCentreConfig: Sendable {
    var chiefOfStaffSessionId: String?
    var commandCentreSessionId: String?
    var retiredSessionIds: [String] = []
    /// Seats a rotation retired, by id, each with the seat that replaced it (`retiredSeats`,
    /// written by `SeatRotationConfig.switched`). The live map merges these into the newest seat.
    var retiredSeats: [String: String] = [:]
    var regions: [String] = []
    var drones: [String: String] = [:]
    /// Minutes without activity mid-turn before a session counts as stalled.
    var stalledAfterMinutes: Double = DesignTokens.MapStatus.stalledAfter / 60
    /// Optional links from a program's session id to the user's own tracker
    /// (Linear, Notion, Jira…). Shown on the Missions board; nothing is synced.
    var programLinks: [String: String] = [:]

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/command-centre.json")
    }

    static func load(from url: URL = url) -> (CommandCentreConfig, [String: Any]) {
        guard let data = try? Data(contentsOf: url),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return (CommandCentreConfig(), [:]) }
        var c = CommandCentreConfig()
        c.chiefOfStaffSessionId = raw["chiefOfStaffSessionId"] as? String
        c.commandCentreSessionId = raw["commandCentreSessionId"] as? String
        c.retiredSessionIds = raw["retiredSessionIds"] as? [String] ?? []
        for seat in raw[SeatRotationConfig.retiredSeatsKey] as? [[String: Any]] ?? [] {
            guard let id = seat["id"] as? String, !id.isEmpty else { continue }
            c.retiredSeats[id] = seat["successor"] as? String ?? ""
        }
        c.regions = (raw["regions"] as? [String] ?? []).filter { !$0.isEmpty }
        c.drones = raw["drones"] as? [String: String] ?? [:]
        c.stalledAfterMinutes = (raw["stalledAfterMinutes"] as? NSNumber)?.doubleValue ?? DesignTokens.MapStatus.stalledAfter / 60
        c.programLinks = raw["programLinks"] as? [String: String] ?? [:]
        return (c, raw)
    }

    /// Read-merge-write one key, keeping whatever else another tool put there.
    static func remember(chiefOfStaff id: String) {
        var (_, raw) = load()
        guard raw["chiefOfStaffSessionId"] == nil else { return }
        raw["chiefOfStaffSessionId"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Reader

/// Parses Claude's session files. Polling and manual refresh share a locked
/// cache; both call the reader off the main thread.
final class AgentMapReader: @unchecked Sendable {
    private struct Slim {
        let id: String
        let title: String
        let scheduledTaskId: String?
        let createdAt: Double
        let lastActivityAt: Double
        let isArchived: Bool
        let isStarred: Bool
        let parent: String?
        let category: String?
        let remoteControl: Bool?
        let bridgeSessionId: String?
        let needsAction: String
        let detail: String
        let sourceReport: String
        let statusDetail: String
        let openPRs: Int
        let cliSessionId: String?
        let cliIds: [String]
        let workingDirectories: [String]
        let prs: [PR]
        let proposals: [Proposal]
        let turnOpen: Bool
        let awaitingPerson: Bool
        let containerReferences: [String]
        let autoArchiveExempt: Bool
    }

    /// A session counts as running when the app wrote its record this recently.
    static let runningWindowMs: Double = DesignTokens.MapStatus.thinkingWindow * 1000

    private let appDir: URL
    private let configURL: URL
    private let recordIndex: SessionFileIndex
    private let transcriptIndex: SessionFileIndex

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, recordCacheCapacity: Int = 4096, recency: SessionRecency? = nil) {
        cache = BoundedCache(capacity: recordCacheCapacity)
        appDir = home.appendingPathComponent("Library/Application Support/Claude")
        configURL = home.appendingPathComponent(".claude/command-centre.json")
        let standard = home.resolvingSymlinksInPath() == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let recency = standard ? SessionRecency.standard : recency ?? SessionRecency(home: home)
        self.recency = recency
        recordIndex = standard ? .desktop : SessionFileIndex(root: appDir.appendingPathComponent("claude-code-sessions"), kind: .desktop, recency: recency)
        transcriptIndex = standard ? .projects : SessionFileIndex(root: home.appendingPathComponent(".claude/projects"), kind: .transcripts, recency: recency)
    }
    private let recency: SessionRecency
    private let reads = SessionReads()
    private var lastWindow: UInt64 = 0
    /// Records parsed by the last build().
    private var readCount = SessionReads.Count()
    var lastReads: SessionReads.Count { lock.lock(); defer { lock.unlock() }; return readCount }
    private let lock = NSLock()
    private var cache: BoundedCache<String, (mtime: Date, size: Int, slim: Slim?)>
    func releaseCaches() { lock.lock(); defer { lock.unlock() }; cache.removeAll(); lastMetadataSnapshot = nil }
    var cachedRecordCount: Int { lock.lock(); defer { lock.unlock() }; return cache.count }

    private func json(_ url: URL) -> [String: Any]? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    private var lastMetadataSnapshot: AgentMapSnapshot?
    private var lastMetadataCheck = Date.distantPast
    private var metadataStamp: [Date?] = []
    private var metadataCursor: UInt64 = 0

    /// Test seam: an event the watcher would deliver.
    func filesChanged(_ paths: [String]) { transcriptIndex.changed(paths); recordIndex.changed(paths) }
    func waitForFileEvents() async {
        await transcriptIndex.waitForFileEvents()
        await recordIndex.waitForFileEvents()
    }

    func build(live: LiveSessionsSnapshot? = nil) -> AgentMapSnapshot { autoreleasepool { buildOnPool(live: live) } }

    private func buildOnPool(live: LiveSessionsSnapshot?) -> AgentMapSnapshot {
        lock.lock()
        defer {
            readCount = reads.drain()
            if readCount.records > 0 {
                LocalEvents.shared.record("sessions.read", surface: "missions", props: ["records": readCount.records], sampleEvery: 60)
            }
            lock.unlock()
        }
        if let live {
            recency.setRunning(Set(live.sessions.filter(\.isRunning).flatMap { [$0.id, $0.cliSessionId].compactMap { $0 } }), from: "missions")
        }
        // Transcripts first: a transcript can bring an old record back into the window.
        _ = transcriptIndex.files(cliIDs: [])
        let window = recordIndex.windowVersion()
        let sameWindow = window == lastWindow
        lastWindow = window
        if live != nil {
            // Desktop metadata has its own events; transcript activity is already in LiveSessions.
            let changes = recordIndex.changes(since: metadataCursor)
            metadataCursor = changes.cursor
            let stamp = [configURL, appDir.appendingPathComponent("config.json"), appDir.appendingPathComponent("claude_desktop_config.json")].map {
                (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
            }
            if let live, let cached = lastMetadataSnapshot, sameWindow, changes.paths?.isEmpty == true, stamp == metadataStamp,
               Date().timeIntervalSince(lastMetadataCheck) < 60 { return cached.applyingLive(live) }
            metadataStamp = stamp
            lastMetadataCheck = Date()
        }
        let (config, _) = CommandCentreConfig.load(from: configURL)
        let sessionsDir = appDir.appendingPathComponent("claude-code-sessions")
        let acct = json(appDir.appendingPathComponent("config.json"))?["lastKnownAccountUuid"] as? String
        let prefs = ((json(appDir.appendingPathComponent("claude_desktop_config.json"))?["preferences"]
            as? [String: Any])?["epitaxyPrefs"] as? [String: Any]) ?? [:]
        let scopes = prefs["dframe-group-scopes"] as? [String: Any] ?? [:]

        // Scope = "<account>/<org>": the one for the signed-in account that has
        // sidebar groups, else any scope, else the first folder on disk.
        var key = scopes.keys.sorted().first { k in
            guard let acct, k.hasPrefix(acct + "/") else { return false }
            return !(((scopes[k] as? [String: Any])?["groups"] as? [Any]) ?? []).isEmpty
        } ?? scopes.keys.sorted().first
        let fm = FileManager.default
        if key == nil,
           let a = (try? fm.contentsOfDirectory(atPath: sessionsDir.path))?.sorted().first,
           let o = (try? fm.contentsOfDirectory(atPath: sessionsDir.appendingPathComponent(a).path))?.sorted().first {
            key = "\(a)/\(o)"
        }
        guard let key else {
            return AgentMapSnapshot(error: "No Claude Code sessions found. Finish Claude Code setup to connect Pulsar.")
        }
        let slot = scopes[key] as? [String: Any] ?? [:]

        // Load (mtime-cached: the raw records total hundreds of MB).
        let dir = sessionsDir.appendingPathComponent(key)
        var S: [String: Slim] = [:]
        guard fm.fileExists(atPath: dir.path) else {
            return AgentMapSnapshot(error: "Session source unavailable. Check Claude access and retry.")
        }
        let urls = recordIndex.files().filter { $0.deletingLastPathComponent() == dir && $0.lastPathComponent.hasPrefix("local_") }
        cache.retain(keys: Set(urls.map(\.path)))
        var partial = false
        var expiredPaths = Set<String>()
        for url in urls {
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.intValue else { partial = true; continue }
            if let hit = cache[url.path], hit.mtime == mtime, hit.size == size {
                if let slim = hit.slim {
                    if slim.isArchived && !recordIndex.isException(url.path) && Date().timeIntervalSince1970 * 1000 - (slim.lastActivityAt > 0 ? slim.lastActivityAt : mtime.timeIntervalSince1970 * 1000) > 7 * 86400_000 { cache[url.path] = nil; expiredPaths.insert(url.path) }
                    else { S[slim.id] = slim }
                }
                continue
            }
            reads.record(url.path)
            guard let d = json(url), let slim = Self.slim(d) else {
                cache[url.path] = (mtime, size, nil); partial = true; continue
            }
            let expired = slim.isArchived && !recordIndex.isException(url.path) && Date().timeIntervalSince1970 * 1000 - (slim.lastActivityAt > 0 ? slim.lastActivityAt : mtime.timeIntervalSince1970 * 1000) > 7 * 86400_000
            if expired { expiredPaths.insert(url.path); cache[url.path] = nil }
            else { cache[url.path] = (mtime, size, slim); S[slim.id] = slim }
        }

        recordIndex.forget(expiredPaths)

        // Container references include archived and detached records, before seat exclusion.
        let containerIds = Set(S.values.flatMap(\.containerReferences)
            + [config.chiefOfStaffSessionId, config.commandCentreSessionId].compactMap { $0 })
        let allSessions = S
        let excludedIds = Set(([config.chiefOfStaffSessionId, config.commandCentreSessionId]
            .compactMap { $0 } + config.retiredSessionIds).filter { !$0.isEmpty })
        let excluded = S.filter { id, session in
            excludedIds.contains(id)
                || excludedIds.contains(String(id.dropFirst(id.hasPrefix("local_") ? 6 : 0)))
                || session.cliSessionId.map { excludedIds.contains($0) } == true
        }
        for id in excluded.keys { S.removeValue(forKey: id) }

        var kids: [String: [String]] = [:]
        for s in S.values {
            if let p = s.parent, S[p] != nil { kids[p, default: []].append(s.id) }
        }
        func included(_ id: String) -> Bool {
            guard let s = S[id] else { return false }
            return !s.isArchived || (kids[id] ?? []).contains(where: included)
        }

        let regionRegex: NSRegularExpression? = config.regions.isEmpty ? nil : try? NSRegularExpression(
            pattern: "\\b(" + config.regions.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b")
        let now = Date().timeIntervalSince1970 * 1000

        let activeCLI = live.map { Set($0.live.compactMap(\.cliSessionId)) }
            ?? RecentTranscripts.activeCliIDs(candidates: Set(S.values.filter { !$0.isArchived }.flatMap(\.cliIds)), index: transcriptIndex)

        func state(_ s: Slim) -> AgentNode.State {
            if s.isArchived { return .archived }
            if s.category == "blocked" { return .blocked }
            if s.category == "needs_input" || s.category == "waiting" || s.category == "review_ready" || s.category == "needs_action" { return .waiting }
            if s.awaitingPerson || !s.needsAction.isEmpty { return .waiting }
            if s.category == "completed" { return .done }
            if now - s.lastActivityAt < Self.runningWindowMs { return .running }
            if let cli = s.cliSessionId, activeCLI.contains(cli) { return .running }
            // Heuristic from files alone: a turn is open but nothing has been
            // written for a while. Can misfire on sessions the app left mid-edge.
            if s.turnOpen && now - s.lastActivityAt > config.stalledAfterMinutes * 60_000 { return .stalled }
            return .idle
        }

        var seen = Set<String>()
        func node(_ id: String, depth: Int) -> AgentNode? {
            guard !seen.contains(id), let s = S[id], included(id) else { return nil }
            seen.insert(id)
            let region = regionRegex.flatMap { re -> String? in
                let r = NSRange(s.title.startIndex..., in: s.title)
                guard let m = re.firstMatch(in: s.title, range: r),
                      let rr = Range(m.range(at: 1), in: s.title) else { return nil }
                return String(s.title[rr])
            }
            let children = (kids[id] ?? [])
                .sorted { (S[$0]?.createdAt ?? 0) < (S[$1]?.createdAt ?? 0) }
                .compactMap { node($0, depth: depth + 1) }
            return AgentMapSnapshot.carriedByChildren(AgentNode(
                id: id, title: s.title, depth: depth,
                role: depth == 0 ? .orchestrator : (region != nil ? .region : .program),
                region: region, state: state(s), detail: s.detail, sourceReport: s.sourceReport, statusDetail: s.statusDetail, openPRs: s.openPRs,
                prs: s.prs, proposals: s.proposals,
                lastActivityAt: s.lastActivityAt, scheduledTaskId: s.scheduledTaskId,
                reviewReady: s.category == "review_ready", cliIds: s.cliIds, workingDirectories: s.workingDirectories, remoteControl: s.remoteControl, bridgeSessionId: s.bridgeSessionId, children: children))
        }

        var snap = AgentMapSnapshot(sessionFileCount: S.count, error: partial ? "Some session records could not be read. Showing last known work." : nil)
        snap.tuckSessions = allSessions.values.map { s in
            TuckAway.Session(id: s.id, archived: s.isArchived, state: state(s), category: s.category,
                container: containerIds.contains(s.id)
                    || containerIds.contains(String(s.id.dropFirst(s.id.hasPrefix("local_") ? 6 : 0)))
                    || s.cliSessionId.map { containerIds.contains($0) } == true,
                openPR: s.openPRs > 0,
                pendingProposal: !s.proposals.isEmpty, autoArchiveExempt: s.autoArchiveExempt,
                needsUser: s.awaitingPerson || !s.needsAction.isEmpty, routine: s.scheduledTaskId,
                createdAt: s.createdAt, activity: s.lastActivityAt)
        }
        snap.workloadNodes = S.values.filter { !$0.isArchived }.map { s in
            AgentNode(id: s.id, title: s.title, depth: 0, role: .program, region: nil,
                state: state(s), detail: s.detail, sourceReport: s.sourceReport, statusDetail: s.statusDetail, openPRs: s.openPRs, prs: s.prs, proposals: s.proposals,
                lastActivityAt: s.lastActivityAt, scheduledTaskId: s.scheduledTaskId,
                reviewReady: s.category == "review_ready", cliIds: s.cliIds, workingDirectories: s.workingDirectories, remoteControl: s.remoteControl, bridgeSessionId: s.bridgeSessionId, children: [])
        }.sorted { $0.lastActivityAt > $1.lastActivityAt }
        snap.seatNodes = excluded.values.map { s in
            AgentNode(id: s.id, title: s.title, depth: 0, role: .orchestrator, region: nil,
                state: state(s), detail: s.detail, sourceReport: s.sourceReport, statusDetail: s.statusDetail, openPRs: s.openPRs, proposals: s.proposals,
                lastActivityAt: s.lastActivityAt, cliIds: s.cliIds, workingDirectories: s.workingDirectories,
                remoteControl: s.remoteControl, bridgeSessionId: s.bridgeSessionId, children: [])
        }
        // Section order from the sidebar config; membership from group assignments.
        let sectionsCfg = (((prefs["dframe-code-sections"] as? [String: Any])?[key] as? [String: Any])?["sections"]
            as? [[String: Any]]) ?? []
        var order: [String: Int] = [:]
        for s in sectionsCfg { if let id = s["id"] as? String { order[id] = s["order"] as? Int ?? 99 } }
        let groups = ((slot["groups"] as? [[String: Any]]) ?? [])
            .sorted { (order[$0["id"] as? String ?? ""] ?? 99) < (order[$1["id"] as? String ?? ""] ?? 99) }
        var assignments = slot["assignments"] as? [String: String] ?? [:]
        // Removing a seat must preserve its children and their section.
        for session in S.values where assignments["code:" + session.id] == nil
            && session.parent.map({ excluded[$0] != nil }) == true {
            var parent = session.parent
            var visited = Set<String>()
            while let id = parent, visited.insert(id).inserted {
                if let group = assignments["code:" + id] {
                    assignments["code:" + session.id] = group
                    break
                }
                parent = excluded[id]?.parent ?? S[id]?.parent
            }
        }
        for g in groups {
            guard let gid = g["id"] as? String else { continue }
            let roots = assignments
                .filter { $0.value == gid }
                .map { $0.key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? $0.key }
                .filter { S[$0] != nil }
                .filter { id in
                    guard let p = S[id]?.parent, S[p] != nil else { return true }
                    return assignments["code:" + p] != gid
                }
                .sorted { (S[$0]?.lastActivityAt ?? 0) > (S[$1]?.lastActivityAt ?? 0) }
                .compactMap { node($0, depth: 0) }
            let name = g["name"] as? String ?? "Section"
            let emoji = g["emoji"] as? String ?? ""
            let label = emoji.isEmpty || name.hasPrefix(emoji) ? name : "\(emoji) \(name)"
            snap.sections.append(AgentSection(id: gid, name: label, roots: roots, color: g["color"] as? String))
        }

        // Recent sessions that weren't placed in a sidebar section.
        let recentCutoff = now - 7 * 24 * 60 * 60 * 1000
        let otherRoots = S.values
            .filter { !seen.contains($0.id) && !$0.isArchived && $0.lastActivityAt >= recentCutoff }
            .filter { s in
                guard let parent = s.parent else { return true }
                return !seen.contains(parent)
            }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
            .compactMap { node($0.id, depth: 0) }
        if !otherRoots.isEmpty {
            snap.sections.append(AgentSection(
                id: "__other", name: snap.sections.isEmpty ? "Sessions" : "Other sessions", roots: otherRoots))
        }
        // Full records supply counts only; they must never expand the visible tree.
        var runCounts: [String: Int] = [:]
        for s in S.values {
            if let taskId = s.scheduledTaskId { runCounts[taskId, default: 0] += 1 }
        }
        let result = Self.collapse(snap, runCounts: runCounts)
        if live != nil { lastMetadataSnapshot = result }
        return live.map { result.applyingLive($0) } ?? result
    }

    private static func collapse(_ snap: AgentMapSnapshot, runCounts: [String: Int]) -> AgentMapSnapshot {
        let groups = Dictionary(grouping: snap.allNodes.filter { $0.scheduledTaskId != nil }) { $0.scheduledTaskId! }
        var shown = Set<String>()
        func collapse(_ n: AgentNode, depth: Int) -> AgentNode? {
            let runs = n.scheduledTaskId.flatMap { groups[$0] } ?? [n]
            let sorted = runs.sorted {
                if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
                return $0.id < $1.id
            }
            guard let latest = sorted.first, shown.insert(latest.id).inserted else { return nil }
            var result = latest
            result.depth = depth
            result.runCount = n.scheduledTaskId.flatMap { runCounts[$0] } ?? 1
            result.olderRuns = sorted.dropFirst().map { run in
                var run = run
                run.children = []
                return run
            }
            result.children = sorted.flatMap(\.children).compactMap { collapse($0, depth: depth + 1) }
            return result
        }
        var out = snap
        out.chiefOfStaff = snap.chiefOfStaff.flatMap { collapse($0, depth: 0) }
        out.sections = snap.sections.map { section in
            var roots = section.roots.compactMap { collapse($0, depth: 0) }
            if section.id == "__other" { roots.sort { $0.lastActivityAt > $1.lastActivityAt } }
            return AgentSection(id: section.id, name: section.name,
                                roots: section.id == "__other" ? Array(roots.prefix(20)) : roots, color: section.color)
        }
        return out
    }

    private static func slim(_ d: [String: Any]) -> Slim? {
        guard let id = d["sessionId"] as? String else { return nil }
        let pts = d["postTurnSummary"] as? [String: Any] ?? [:]
        let needs = String((pts["needs_action"] as? String ?? "").prefix(8192))
        let sf = d["spawnedFrom"] as? [String: Any]
        let detached = d["lineageDetached"] as? Bool ?? false
        let wrap = (d["turnWrapUp"] as? [String: Any])?["description"] as? String
        let detail = String(([needs, pts["status_detail"] as? String ?? "", wrap ?? ""].first { !$0.isEmpty } ?? "").prefix(8192))
        let sourceReport = [("Ask", needs), ("Status", pts["status_detail"] as? String ?? ""), ("Wrap-up", wrap ?? "")]
            .filter { !$0.1.isEmpty }.map { "\($0.0): \($0.1)" }.joined(separator: "\n\n")
        let prs = d["prs"] as? [[String: Any]] ?? []
        return Slim(
            id: id,
            title: SessionTitle.plain((d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"),
            scheduledTaskId: ScheduledRun.routine(in: d),
            createdAt: (d["createdAt"] as? NSNumber)?.doubleValue ?? 0,
            lastActivityAt: (d["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0,
            isArchived: d["isArchived"] as? Bool ?? false,
            isStarred: d["isStarred"] as? Bool ?? false,
            parent: detached ? nil : sf?["sessionId"] as? String,
            category: pts["status_category"] as? String,
            remoteControl: d["remoteControlUserEnabled"] as? Bool,
            bridgeSessionId: (d["bridgeSessionIds"] as? [String])?.last,
            needsAction: needs, detail: detail, sourceReport: String(sourceReport.prefix(24_576)), statusDetail: String((pts["status_detail"] as? String ?? "").prefix(8192)),
            openPRs: prs.filter { ($0["state"] as? String) == "OPEN" }.count,
            cliSessionId: d["cliSessionId"] as? String,
            cliIds: Array(Set([d["cliSessionId"], d["lastAssistantCliSessionId"]].compactMap { $0 as? String })),
            workingDirectories: [d["cwd"], d["worktreePath"], (d["worktree"] as? [String: Any])?["path"]].compactMap { $0 as? String },
            prs: prs.compactMap { p in
                (p["prNumber"] as? Int).map { PR(number: $0, url: p["url"] as? String, state: p["state"] as? String ?? "") }
            },
            proposals: proposals(d),
            // A turn the user started that hasn't reached its end edge yet.
            turnOpen: ((d["latestUserFrameAt"] as? NSNumber)?.doubleValue ?? 0)
                > ((d["lastTurnEdgeAt"] as? NSNumber)?.doubleValue ?? 0),
            awaitingPerson: (d["interruptedAwaitingPerson"] as? Bool) ?? false,
            containerReferences: [
                (d["spawnedFrom"] as? [String: Any])?["sessionId"] as? String,
                (d["previousSpawnedFrom"] as? [String: Any])?["sessionId"] as? String,
                (d["startChain"] as? [String: Any])?["firstSessionId"] as? String
            ].compactMap { $0 },
            autoArchiveExempt: d["autoArchiveExempt"] as? Bool ?? false)
    }

    /// Unresolved proposals retain the supplied execution instruction for review.
    private static func proposals(_ d: [String: Any]) -> [Proposal] {
        let resolved = Set((d["resolvedBackgroundTaskSuggestions"] as? [String: Any])?.keys.map { $0 } ?? [])
        let now = Date().timeIntervalSince1970 * 1000
        return ((d["backgroundTaskSuggestions"] as? [[String: Any]]) ?? []).compactMap { t in
            guard let id = t["id"] as? String, !resolved.contains(id) else { return nil }
            if let exp = (t["expiresAt"] as? NSNumber)?.doubleValue, exp < now { return nil }
            return Proposal(id: id, title: t["title"] as? String ?? "Untitled", createdAt: (t["createdAt"] as? NSNumber)?.doubleValue ?? 0, instruction: t["prompt"] as? String ?? t["description"] as? String ?? t["brief"] as? String ?? "")
        }
    }
}

/// A real process signal. An unattributed process stays on the core and uses
/// the Codex symbol, never a guessed Pulsar character.
struct CodexProcess: Equatable, Sendable {
    let pid: Int
    var refs: [String] = []
    var directories: [String] = []
    var name: String? = nil
    var workerID: String? = nil
}

actor CodexProbe {
    static func output(_ executable: String, _ arguments: [String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : ""
    }

    func processes() async -> [CodexProcess] {
        await SessionProcessProbe.shared.processes().filter { $0.kind == .codex }.map {
            CodexProcess(pid: $0.pid, refs: $0.sessionID.map { [$0] } ?? [], name: $0.name, workerID: $0.workerID)
        }
    }
}

// MARK: - Store

/// Polls the reader every few seconds off the main thread and publishes the tree.
@MainActor
final class AgentMapStore: ObservableObject {
    @Published private(set) var missions = MissionBoard()
    private var missionSource = MissionBoard()
    private var missionLive = LiveSessionsSnapshot()
    private var missionReconciler = MissionReconciler()
    private var missionUpdates: Task<Void, Never>?
    private var workLogWatch: AnyCancellable?

    /// Missions follow the work log as soon as it changes, through the same watcher the work log view uses.
    /// A missing log is left to the next poll, which falls back to the older asks files.
    func watchWorkLog(_ workLog: WorkLogStore) {
        workLog.start()
        workLogWatch = workLog.$log.sink { [weak self] log in
            guard let self, let log else { return }
            self.applyMissionSource(MissionReader.board(log, settings: MissionSettings.load(), source: workLog.file.path),
                live: self.missionLive)
        }
    }

    func applyMissionSource(_ source: MissionBoard, live: LiveSessionsSnapshot, now: Date = Date()) {
        if source.error == nil { missionSource = source }
        else { missionSource.error = source.error }
        updateMissions(live: live, now: now)
    }

    private func updateMissions(live: LiveSessionsSnapshot, now: Date = Date()) {
        missionLive = live
        let config = UISnapshotMode.enabled ? CommandCentreConfig() : CommandCentreConfig.load().0
        let excluded = Set(config.retiredSessionIds + [config.commandCentreSessionId, config.chiefOfStaffSessionId].compactMap { $0 }
            + snapshot.seatNodes.map(\.id) + snapshot.requestNodes.filter { $0.scheduledTaskId != nil }.map(\.id))
        let next = missionReconciler.reconcile(missionSource, live: live, excludedIDs: excluded, now: now)
        var comparable = next; comparable.now = missions.now
        if missions != comparable || Int(now.timeIntervalSince1970 / 60) != Int(missions.now.timeIntervalSince1970 / 60) { missions = next }
    }

    @Published private(set) var snapshot = AgentMapSnapshot()
    @Published private(set) var loading = true

    @Published private(set) var removalCount = 0
    private let clearedURL: URL
    private let markDoneURL: URL
    private let removalDelay: (Duration) async throws -> Void
    private let removalDeliver: ([MarkDoneQueue.Request]) async -> OrchestratorSender.Delivery
    private let activity: ActionActivity
    private var removalActivityID = UUID().uuidString
    private var removalTask: Task<Void, Never>?
    private var removalGeneration = UUID()
    let confirmation = WorkloadConfirmation()
    private struct Removal {
        let ids: Set<String>
        let routine: String?
        let request: MarkDoneQueue.Request?
    }
    private var removalGroup: [Removal] = []

    init(clearedURL: URL = TuckAway.url, markDoneURL: URL = MarkDoneQueue.url,
         removalDelay: @escaping (Duration) async throws -> Void = { try await SafeSleep.sleep($0) },
         removalDeliver: @escaping ([MarkDoneQueue.Request]) async -> OrchestratorSender.Delivery = { await OrchestratorSender.sendRemoved($0) },
         activity: ActionActivity? = nil) {
        self.clearedURL = clearedURL
        self.markDoneURL = markDoneURL
        self.removalDelay = removalDelay
        self.removalDeliver = removalDeliver
        self.activity = activity ?? (clearedURL == TuckAway.url ? .shared : ActionActivity(url: clearedURL.appendingPathExtension("activity.json")))
        loadTucked()
    }

    func loadTucked() {
        do { cleared = try TuckAway.load(from: clearedURL); tuckError = nil }
        catch { tuckError = "Couldn't read tucked-away sessions: \(error.localizedDescription)" }
    }

    func isRemoved(_ id: String) -> Bool {
        if let record = cleared[id], record.tucked && record.rule == "removed" { return true }
        guard let routine = snapshot.tuckSessions.first(where: { $0.id == id })?.routine else { return false }
        return cleared.values.contains { $0.tucked && $0.rule == "removed" && $0.scheduledTaskId == routine }
    }
    func canRemove(_ id: String) -> Bool { WorkloadRemoval.canRemove(id, in: snapshot) }

    func remove(_ id: String) {
        guard tuckError == nil, !isRemoved(id), canRemove(id),
              let node = snapshot.requestNodes.first(where: { $0.id == id }),
              let session = snapshot.tuckSessions.first(where: { $0.id == id }) else { return }
        let routine = node.scheduledTaskId ?? session.routine
        let sessions = routine.map { task in snapshot.tuckSessions.filter { $0.id == id || $0.routine == task } } ?? [session]
        let ids = Set(sessions.map(\.id))
        let now = Date().timeIntervalSince1970 * 1000
        var records = cleared
        for run in sessions {
            records[run.id] = TuckAway.Record(clearedAt: now, rule: "removed", by: "user",
                activityAtClear: run.activity, keep: false, scheduledTaskId: routine)
        }
        guard persist(records, reportError: false) else {
            activity.record(kind: "Remove", title: node.title, outcome: "Couldn't save removal")
            return
        }
        if routine != nil {
            activity.record(kind: "Remove", title: node.title, outcome: "Routine dismissed locally")
            return
        }
        if removalGroup.isEmpty { removalActivityID = UUID().uuidString }
        removalGroup.append(Removal(ids: ids, routine: routine,
            request: routine == nil ? MarkDoneQueue.Request(sessionId: id, title: node.title, requestedAt: now) : nil))
        removalCount = removalGroup.count
        activity.record(id: removalActivityID, kind: "Remove", title: node.title,
                        outcome: "Removed locally")
        removalTask?.cancel()
        let generation = UUID()
        removalGeneration = generation
        removalTask = Task { [weak self, removalDelay] in
            do { try await removalDelay(.seconds(3)) } catch { return }
            guard let self, !Task.isCancelled, self.removalGeneration == generation else { return }
            let requests = self.removalGroup.compactMap(\.request)
            self.removalGroup = []
            self.removalCount = 0
            self.removalTask = nil
            let url = self.markDoneURL
            let activity = self.activity
            let activityID = self.removalActivityID
            let title = requests.count == 1 ? requests[0].title : plural(requests.count, "session")
            guard !requests.isEmpty else {
                activity.record(id: activityID, kind: "Remove", title: "Scheduled runs", outcome: "Removed locally")
                return
            }
            let deliver = self.removalDeliver
            // Independent task: later confirmations cannot cancel a committed batch.
            Task {
                let delivery = await deliver(requests)
                if delivery == .confirmed {
                    activity.record(id: activityID, kind: "Remove", title: title, outcome: "Marked done request sent")
                } else {
                    let queued = await Task.detached(priority: .utility) {
                        do { try MarkDoneQueue.append(requests, to: url); return true }
                        catch { return false }
                    }.value
                    OrchestratorSender.log("remove", "fallback", queued)
                    activity.recordFallback(id: activityID, title: title, requests: requests, queue: url, saved: queued)
                }
            }
        }
    }

    @Published private(set) var cleared: [String: TuckAway.Record] = [:]
    @Published private(set) var tuckError: String?
    private var windowOpen = false
    private var windowVisible = false
    func windowVisibilityChanged(_ visible: Bool) {
        windowVisible = visible
        if !UISnapshotMode.enabled { Task { await LiveSessions.shared.setWindowVisible(visible) } }
    }
    private var lastTuckRun: Double = 0
    private var tuckOnOpen = false
    private var scrollingUntil = Date.distantPast
    private var scrolling = false

    func windowOpened() {
        if !windowOpen || tuckError != nil {
            tuckOnOpen = true
            loadTucked()
        }
        windowOpen = true
        refresh()
    }

    func windowClosed() { windowVisibilityChanged(false); windowOpen = false; scrolling = false; confirmation.cancel() }

    func workloadScrolling(_ active: Bool) {
        scrolling = active
        scrollingUntil = Date().addingTimeInterval(1)
    }

    func isTucked(_ id: String) -> Bool { cleared[id]?.tucked == true || isRemoved(id) }

    func tuck(_ id: String) {
        guard let session = snapshot.tuckSessions.first(where: { $0.id == id }),
              TuckAway.canTuck(session, record: cleared[id]) else { return }
        var records = cleared
        records[id] = TuckAway.Record(clearedAt: Date().timeIntervalSince1970 * 1000, rule: "manual", by: "user",
                                     activityAtClear: session.activity, keep: false)
        persist(records)
    }

    func bringBack(_ id: String) {
        var records = cleared
        let routine = snapshot.tuckSessions.first { $0.id == id }?.routine
        for key in records.keys where key == id || (routine != nil && records[key]?.scheduledTaskId == routine) {
            records[key]?.clearedAt = 0
        }
        guard persist(records) else { return }
        cancelRemoval(containing: id, routine: routine)
    }

    func keep(_ id: String) {
        guard let session = snapshot.tuckSessions.first(where: { $0.id == id }) else { return }
        var records = cleared
        let keep = records[id]?.keep != true
        records[id] = TuckAway.Record(clearedAt: 0, rule: "manual", by: "user", activityAtClear: session.activity, keep: keep)
        persist(records)
    }

    @discardableResult
    private func persist(_ records: [String: TuckAway.Record], reportError: Bool = true) -> Bool {
        guard tuckError == nil else { return false }
        do { try TuckAway.save(records, to: clearedURL); cleared = records; return true }
        catch {
            if reportError { tuckError = "Couldn't save tucked-away sessions: \(error.localizedDescription)" }
            return false
        }
    }

    private func cancelRemoval(containing id: String, routine: String? = nil) {
        removalGroup.removeAll { $0.ids.contains(id) || (routine != nil && $0.routine == routine) }
        removalCount = removalGroup.count
        if removalGroup.isEmpty {
            removalTask?.cancel(); removalTask = nil
            activity.record(id: removalActivityID, kind: "Remove", title: "Missions", outcome: "Removal cleared · session active again")
        }
    }

    private func updateTucked(_ snap: AgentMapSnapshot) {
        guard tuckError == nil, snap.error == nil else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let runRules = windowOpen && !scrolling && Date() > scrollingUntil && (tuckOnOpen || now - lastTuckRun >= 3_600_000)
        var records = cleared
        // Old removed.json entries did not carry routine identity. Enrich them before
        // considering activity so an upgraded routine stays dismissed as a whole.
        for session in snap.tuckSessions where session.routine != nil {
            if var record = records[session.id], record.rule == "removed", record.scheduledTaskId == nil {
                record.scheduledTaskId = session.routine
                records[session.id] = record
            }
        }
        for session in snap.tuckSessions {
            if var record = records[session.id], record.tucked, TuckAway.comesBack(session, record: record) {
                record.clearedAt = 0
                records[session.id] = record
                if record.rule == "removed" { cancelRemoval(containing: session.id) }
            } else if runRules, records[session.id]?.tucked != true,
                      !records.values.contains(where: { $0.tucked && $0.scheduledTaskId != nil && $0.scheduledTaskId == session.routine }),
                      let rule = TuckAway.rule(for: session, among: snap.tuckSessions, record: records[session.id], now: now) {
                records[session.id] = TuckAway.Record(clearedAt: now, rule: rule, by: "automatic", activityAtClear: session.activity, keep: false)
            }
        }
        if runRules { lastTuckRun = now; tuckOnOpen = false }
        if records != cleared { persist(records) }
    }

    private let reader = AgentMapReader()
    private let codexProbe = CodexProbe()
    private let claudeProbe = ClaudeProcessProbe()
    private var pollTask: Task<Void, Never>?
    /// Called after every refresh (menu-bar and Dock badges).
    var onChange: ((AgentMapSnapshot) -> Void)?

    func start() {
        guard !UISnapshotMode.enabled else { return }
        guard pollTask == nil else { return }
        MemoryPressureController.shared.register(reader)
        watchWorkLog(.shared)
        missionUpdates = Task { [weak self] in
            for await live in await LiveSessions.shared.updates() {
                guard let self else { return }
                self.updateMissions(live: live)
            }
        }
        pollTask = Task { [weak self] in
            var last = Date.distantPast
            for await now in await LiveLayerClock.shared.ticks(every: 5) {
                guard !Task.isCancelled, let self else { return }
                let interval: TimeInterval = self.windowOpen && self.windowVisible ? 5 : 20
                guard now.timeIntervalSince(last) >= interval else { continue }
                last = now
                await self.pollOnce()
            }
        }
    }

    private var polling = false
    private var refreshPending = false

    /// One read of the session files, the drones and Codex, published. The 5s loop and
    /// refresh() share it; SSE refreshes arriving mid-read coalesce into one follow-up.
    private func pollOnce(priority: TaskPriority = .utility) async {
        guard !UISnapshotMode.enabled, !polling else { return }
        polling = true
        if snapshot.error != nil && snapshot.requestNodes.isEmpty { loading = true }
        defer {
            polling = false
            if refreshPending { refreshPending = false; refresh() }
        }
        if let fixture = CommandCentreFixture.snapshot() {
            apply(fixture)
            return
        }
        let settings = MissionSettings.load()
        let source = await Task.detached(priority: priority) { MissionReader().read(settings: settings) }.value
        let reader = self.reader
        let live = await LiveSessions.shared.publishedSnapshot()
        let snap = await Task.detached(priority: priority) { reader.build(live: live) }.value
        let drones = await DaemonAPI().fetchDrones()
        let codexProcesses = await codexProbe.processes()
        let claudeProcesses = await claudeProbe.processes()
        applyMissionSource(source, live: live)
        apply(Self.attach(drones, to: snap.applyingLive(live), codexProcesses: codexProcesses, claudeProcesses: claudeProcesses))
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        missionUpdates?.cancel(); missionUpdates = nil
        workLogWatch?.cancel(); workLogWatch = nil
    }

    func refresh() {
        if polling { refreshPending = true; return }
        Task { await pollOnce(priority: .userInitiated) }
    }

    /// Put each in-flight sub-agent drone on the session that spawned it.
    nonisolated static func attach(_ drones: [DaemonAPI.InFlightDrone], to snap: AgentMapSnapshot, codexSessions: Set<String> = [], codexProcesses: [CodexProcess] = [], claudeProcesses: [ClaudeProcess] = []) -> AgentMapSnapshot {
        let nodes = snap.requestNodes + snap.seatNodes
        func resolve(_ refs: [String]) -> String? {
            for ref in refs {
                let matches = Set(nodes.filter { $0.matches(sessionRef: ref) }.map(\.id))
                if matches.count == 1 { return matches.first }
            }
            return nil
        }
        func ownerRefs(_ drone: DaemonAPI.InFlightDrone) -> [String] {
            let raw = [drone.session_ref, drone.session_id].compactMap { $0 }
            let agent = drone.agent_id.hasPrefix("agent-") ? String(drone.agent_id.dropFirst(6)) : drone.agent_id
            guard let parents = snap.liveAgentParents[agent] else { return raw }
            if parents.count == 1 { return parents }
            let resolved = Set(raw + raw.compactMap { resolve([$0]) })
            let matches = parents.filter { resolved.contains($0) }
            return matches.count == 1 ? matches : []
        }
        var bySession: [String: [String]] = [:]
        for d in drones {
            for ref in ownerRefs(d) { bySession[ref, default: []].append(d.category) }
        }
        func fill(_ n: AgentNode) -> AgentNode {
            var n = n
            n.children = n.children.map(fill)
            n.olderRuns = n.olderRuns.map(fill)
            n.hasClaude = resolvedClaudeSessions.contains(n.id) || n.state == .running || n.children.contains { $0.hasClaude } || n.olderRuns.contains { $0.hasClaude }
            n.hasCodex = resolvedCodexSessions.contains(n.id) || n.children.contains { $0.hasCodex } || n.olderRuns.contains { $0.hasCodex }
            let bareID: String = n.id.hasPrefix("local_") ? String(n.id.dropFirst(6)) : n.id
            var refs: [String] = [n.id, bareID]
            refs.append(contentsOf: n.cliIds)
            var agentSet = Set<String>()
            for ref in refs { agentSet.formUnion(bySession[ref] ?? []) }
            for child in n.children { agentSet.formUnion(child.agents) }
            for older in n.olderRuns { agentSet.formUnion(older.agents) }
            n.agents = agentSet.sorted()
            return n
        }
        var out = snap
        out.drones = drones.map { drone in
            Drone(id: "subagent:" + drone.agent_id, category: drone.category,
                  sessionID: ownerRefs(drone).first.flatMap { ref in
                      snap.liveAgentParents.values.contains(where: { $0.contains(ref) }) ? ref : resolve([ref])
                  })
        }
        out.drones += codexProcesses.map { process in
            var sessionID = resolve(process.refs)
            if sessionID == nil {
                for directory in process.directories {
                    let path = URL(fileURLWithPath: directory).standardizedFileURL.path
                    let matches = Set(nodes.filter { node in
                        node.workingDirectories.contains { URL(fileURLWithPath: $0).standardizedFileURL.path == path }
                    }.map(\.id))
                    if matches.count == 1 { sessionID = matches.first; break }
                    if matches.count > 1 { break }
                }
            }
            return Drone(id: "codex:\(process.pid)", category: nil, sessionID: sessionID)
        }
        // A helper may be resident for hours. Mapping it never changes node.state
        // and an unmapped helper contributes neither a card nor an overflow chip.
        let resolvedClaudeSessions = Set(claudeProcesses.compactMap { ClaudeProcessResolver.resolve($0, nodes: nodes)?.id })
        let resolvedCodexSessions = codexSessions.union(out.drones.filter { $0.category == nil }.compactMap(\.sessionID))
        out.workloadNodes = out.workloadNodes.map(fill)
        out.chiefOfStaff = out.chiefOfStaff.map(fill)
        out.sections = out.sections.map { AgentSection(id: $0.id, name: $0.name, roots: $0.roots.map(fill), color: $0.color) }
        if var chief = out.chiefOfStaff {
            let nodes = out.sections.flatMap(\.roots)
            chief.agents = Array(Set(chief.agents + nodes.flatMap(\.agents))).sorted()
            chief.hasClaude = chief.hasClaude || nodes.contains { $0.hasClaude }
            chief.hasCodex = chief.hasCodex || nodes.contains { $0.hasCodex }
            out.chiefOfStaff = chief
        }
        return out
    }

    func apply(_ snap: AgentMapSnapshot) {
        // Accessibility announcements are separate from the app's voiced session channel.
        let previousReason = snapshot.staleReason
        let wasLoading = loading
        updateTucked(snap)
        if let error = snap.error, !snapshot.requestNodes.isEmpty {
            if snapshot.staleReason != error { snapshot.staleReason = error }
        } else {
            var next = snap
            next.refreshedAt = snapshot.refreshedAt
            next.staleReason = snap.error
            if next != snapshot || wasLoading {
                next.refreshedAt = snap.error == nil ? Date() : nil
                snapshot = next
            }
        }
        if loading { loading = false }
        if previousReason != snapshot.staleReason || wasLoading {
            let message = snapshot.staleReason ?? (snapshot.requestNodes.isEmpty ? "No sessions found" : "Missions updated")
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        updateMissions(live: missionLive)
        onChange?(snapshot)
    }
}
