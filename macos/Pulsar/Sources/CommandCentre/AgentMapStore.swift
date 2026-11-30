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
            case .running: return .green
            case .stalled: return .yellow
            case .waiting: return .orange
            case .blocked: return .red
            case .done: return .blue
            case .idle: return .secondary
            case .archived: return .gray
            }
        }
    }

    let id: String
    let title: String
    let depth: Int
    let role: Role
    let region: String?
    let state: State
    let detail: String
    let openPRs: Int
    var prs: [PR] = []
    /// Proposal cards this session put up that the user hasn't started or dismissed.
    var proposals: [Proposal] = []
    let lastActivityAt: Double
    /// The drone that speaks for this node's subtree (its orchestrator's drone).
    let drone: String
    /// Claude Code (CLI) session ids behind this desktop session — how Pulsar's
    /// sub-agent hooks and spoken lines name it.
    var cliIds: [String] = []
    /// Named Pulsar agents (sub-agent drones) working in this session right now.
    var agents: [String] = []
    var children: [AgentNode]

    /// True when a spoken line's `session_ref` (host id minus `local_`, or a
    /// CLI session id) points at this session.
    func matches(sessionRef ref: String?) -> Bool {
        guard let ref, !ref.isEmpty else { return false }
        return id == ref || id == "local_" + ref || cliIds.contains(ref)
    }
}

struct PR: Hashable, Sendable { let number: Int; let url: String?; let state: String }
struct Proposal: Hashable, Sendable { let id: String; let title: String; let createdAt: Double }

/// One thing waiting on the user, from any session.
struct NeedsItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case question = "Question", blocked = "Blocked", proposal = "Proposal", pr = "Pull request" }
    let id: String
    let kind: Kind
    let session: AgentNode
    let text: String
    /// ms since epoch — when it started waiting (best available signal).
    let since: Double
    var link: URL?
}

struct AgentSection: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let roots: [AgentNode]
}

struct AgentMapSnapshot: Sendable {
    var chiefOfStaff: AgentNode?
    var sections: [AgentSection] = []
    var sessionFileCount = 0
    var error: String?

    var attention: [AgentNode] {
        allNodes.filter { $0.state == .waiting || $0.state == .blocked }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }

    /// Everything waiting on the user, newest first: questions and blocks from
    /// the session's own end-of-turn summary, unanswered proposal cards, and
    /// open PRs on sessions that have finished their part.
    var needs: [NeedsItem] {
        var out: [NeedsItem] = []
        for n in allNodes where n.state != .archived {
            if n.state == .blocked || n.state == .waiting {
                out.append(NeedsItem(
                    id: "\(n.id):ask:\(n.detail.hashValue)", kind: n.state == .blocked ? .blocked : .question,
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
        return out.sorted { $0.since > $1.since }
    }

    var stalledCount: Int { allNodes.filter { $0.state == .stalled }.count }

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
    var regions: [String] = []
    var drones: [String: String] = [:]
    /// Minutes without activity mid-turn before a session counts as stalled.
    var stalledAfterMinutes: Double = 10
    /// Optional links from a program's session id to the user's own tracker
    /// (Linear, Notion, Jira…). Shown on the Programs board; nothing is synced.
    var programLinks: [String: String] = [:]

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/command-centre.json")
    }

    static func load() -> (CommandCentreConfig, [String: Any]) {
        guard let data = try? Data(contentsOf: url),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return (CommandCentreConfig(), [:]) }
        var c = CommandCentreConfig()
        c.chiefOfStaffSessionId = raw["chiefOfStaffSessionId"] as? String
        c.regions = (raw["regions"] as? [String] ?? []).filter { !$0.isEmpty }
        c.drones = raw["drones"] as? [String: String] ?? [:]
        c.stalledAfterMinutes = (raw["stalledAfterMinutes"] as? NSNumber)?.doubleValue ?? 10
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

/// Parses Claude's session files. Not an actor: owned by one serial background
/// task in `AgentMapStore`, which is the only caller.
final class AgentMapReader: @unchecked Sendable {
    private struct Slim {
        let id: String
        let title: String
        let createdAt: Double
        let lastActivityAt: Double
        let isArchived: Bool
        let isStarred: Bool
        let parent: String?
        let category: String?
        let needsAction: String
        let detail: String
        let openPRs: Int
        let cliIds: [String]
        let prs: [PR]
        let proposals: [Proposal]
        let turnOpen: Bool
        let awaitingPerson: Bool
    }

    /// A session counts as running when the app wrote its record this recently.
    static let runningWindowMs: Double = 90_000

    private let appDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Claude")
    private var cache: [String: (mtime: Date, size: Int, slim: Slim)] = [:]

    private func json(_ url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    func build() -> AgentMapSnapshot {
        let (config, _) = CommandCentreConfig.load()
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
            return AgentMapSnapshot(error: "No Claude Code sessions found. Open the Claude desktop app and start a Code session.")
        }
        let slot = scopes[key] as? [String: Any] ?? [:]

        // Load (mtime-cached: the raw records total hundreds of MB).
        let dir = sessionsDir.appendingPathComponent(key)
        var S: [String: Slim] = [:]
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        for n in names where n.hasPrefix("local_") && n.hasSuffix(".json") {
            let url = dir.appendingPathComponent(n)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
            if let hit = cache[url.path], hit.mtime == mtime, hit.size == size {
                S[hit.slim.id] = hit.slim
                continue
            }
            guard let d = json(url), let slim = Self.slim(d) else { continue }
            cache[url.path] = (mtime, size, slim)
            S[slim.id] = slim
        }

        var kids: [String: [String]] = [:]
        for s in S.values {
            if let p = s.parent, S[p] != nil { kids[p, default: []].append(s.id) }
        }
        func live(_ id: String) -> Bool {
            guard let s = S[id] else { return false }
            return !s.isArchived || (kids[id] ?? []).contains(where: live)
        }

        // Chief of Staff: configured, else a starred session named for the role.
        var cosId = config.chiefOfStaffSessionId.flatMap { S[$0] != nil ? $0 : nil }
        if cosId == nil {
            cosId = S.values
                .filter { $0.isStarred && !$0.isArchived && $0.title.localizedCaseInsensitiveContains("chief of staff") }
                .max { $0.lastActivityAt < $1.lastActivityAt }?.id
            if let cosId { CommandCentreConfig.remember(chiefOfStaff: cosId) }
        }

        let regionRegex: NSRegularExpression? = config.regions.isEmpty ? nil : try? NSRegularExpression(
            pattern: "\\b(" + config.regions.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b")
        let now = Date().timeIntervalSince1970 * 1000

        func state(_ s: Slim) -> AgentNode.State {
            if s.isArchived { return .archived }
            if now - s.lastActivityAt < Self.runningWindowMs { return .running }
            if s.category == "blocked" { return .blocked }
            if s.awaitingPerson || s.category == "needs_input" || s.category == "review_ready" || !s.needsAction.isEmpty { return .waiting }
            // Heuristic from files alone: a turn is open but nothing has been
            // written for a while. Can misfire on sessions the app left mid-edge.
            if s.turnOpen && now - s.lastActivityAt > config.stalledAfterMinutes * 60_000 { return .stalled }
            if s.category == "completed" { return .done }
            return .idle
        }

        var seen = Set<String>()
        func node(_ id: String, depth: Int, drone: String?) -> AgentNode? {
            guard !seen.contains(id), let s = S[id], live(id) else { return nil }
            seen.insert(id)
            let region = regionRegex.flatMap { re -> String? in
                let r = NSRange(s.title.startIndex..., in: s.title)
                guard let m = re.firstMatch(in: s.title, range: r),
                      let rr = Range(m.range(at: 1), in: s.title) else { return nil }
                return String(s.title[rr])
            }
            let myDrone = drone ?? Self.drone(for: id, config: config)
            let children = (kids[id] ?? [])
                .filter { $0 != cosId }
                .sorted { (S[$0]?.createdAt ?? 0) < (S[$1]?.createdAt ?? 0) }
                .compactMap { node($0, depth: depth + 1, drone: myDrone) }
            return AgentNode(
                id: id, title: s.title, depth: depth,
                role: depth == 0 ? .orchestrator : (region != nil ? .region : .program),
                region: region, state: state(s), detail: s.detail, openPRs: s.openPRs,
                prs: s.prs, proposals: s.proposals,
                lastActivityAt: s.lastActivityAt, drone: myDrone, cliIds: s.cliIds, children: children)
        }

        var snap = AgentMapSnapshot(sessionFileCount: S.count)
        if let cosId, let s = S[cosId] {
            snap.chiefOfStaff = AgentNode(
                id: cosId, title: s.title, depth: 0, role: .chiefOfStaff, region: nil,
                state: state(s), detail: s.detail, openPRs: s.openPRs, prs: s.prs, proposals: s.proposals,
                lastActivityAt: s.lastActivityAt, drone: "pulsar", cliIds: s.cliIds, children: [])
            seen.insert(cosId)
        }

        // Section order from the sidebar config; membership from group assignments.
        let sectionsCfg = (((prefs["dframe-code-sections"] as? [String: Any])?[key] as? [String: Any])?["sections"]
            as? [[String: Any]]) ?? []
        var order: [String: Int] = [:]
        for s in sectionsCfg { if let id = s["id"] as? String { order[id] = s["order"] as? Int ?? 99 } }
        let groups = ((slot["groups"] as? [[String: Any]]) ?? [])
            .sorted { (order[$0["id"] as? String ?? ""] ?? 99) < (order[$1["id"] as? String ?? ""] ?? 99) }
        let assignments = slot["assignments"] as? [String: String] ?? [:]
        for g in groups {
            guard let gid = g["id"] as? String else { continue }
            let roots = assignments
                .filter { $0.value == gid }
                .map { $0.key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? $0.key }
                .filter { S[$0] != nil && $0 != cosId }
                .filter { id in
                    guard let p = S[id]?.parent else { return true }
                    return assignments["code:" + p] != gid
                }
                .sorted { (S[$0]?.lastActivityAt ?? 0) > (S[$1]?.lastActivityAt ?? 0) }
                .compactMap { node($0, depth: 0, drone: nil) }
            snap.sections.append(AgentSection(id: gid, name: g["name"] as? String ?? "Section", roots: roots))
        }

        // Recent sessions that weren't placed in a sidebar section.
        let recentCutoff = now - 7 * 24 * 60 * 60 * 1000
        let otherRoots = S.values
            .filter { !seen.contains($0.id) && $0.id != cosId && !$0.isArchived && $0.lastActivityAt >= recentCutoff }
            .filter { s in
                guard let parent = s.parent else { return true }
                return !seen.contains(parent)
            }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
            .prefix(20)
            .compactMap { node($0.id, depth: 0, drone: nil) }
        if !otherRoots.isEmpty {
            snap.sections.append(AgentSection(
                id: "__other", name: snap.sections.isEmpty ? "Sessions" : "Other sessions", roots: otherRoots))
        }
        return snap
    }

    private static func slim(_ d: [String: Any]) -> Slim? {
        guard let id = d["sessionId"] as? String else { return nil }
        let pts = d["postTurnSummary"] as? [String: Any] ?? [:]
        let needs = pts["needs_action"] as? String ?? ""
        let sf = d["spawnedFrom"] as? [String: Any]
        let detached = d["lineageDetached"] as? Bool ?? false
        let wrap = (d["turnWrapUp"] as? [String: Any])?["description"] as? String
        let detail = [needs, pts["status_detail"] as? String ?? "", wrap ?? ""].first { !$0.isEmpty } ?? ""
        let prs = d["prs"] as? [[String: Any]] ?? []
        return Slim(
            id: id,
            title: (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled",
            createdAt: (d["createdAt"] as? NSNumber)?.doubleValue ?? 0,
            lastActivityAt: (d["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0,
            isArchived: d["isArchived"] as? Bool ?? false,
            isStarred: d["isStarred"] as? Bool ?? false,
            parent: detached ? nil : sf?["sessionId"] as? String,
            category: pts["status_category"] as? String,
            needsAction: needs, detail: detail,
            openPRs: prs.filter { ($0["state"] as? String) == "OPEN" }.count,
            cliIds: Array(Set([d["cliSessionId"], d["lastAssistantCliSessionId"]].compactMap { $0 as? String })),
            prs: prs.compactMap { p in
                (p["prNumber"] as? Int).map { PR(number: $0, url: p["url"] as? String, state: p["state"] as? String ?? "") }
            },
            proposals: proposals(d),
            // A turn the user started that hasn't reached its end edge yet.
            turnOpen: ((d["latestUserFrameAt"] as? NSNumber)?.doubleValue ?? 0)
                > ((d["lastTurnEdgeAt"] as? NSNumber)?.doubleValue ?? 0),
            awaitingPerson: (d["interruptedAwaitingPerson"] as? Bool) ?? false)
    }

    /// Unresolved, unexpired proposal cards. Only ids, titles and times are
    /// kept; the brief text is never read into the app.
    private static func proposals(_ d: [String: Any]) -> [Proposal] {
        let resolved = Set((d["resolvedBackgroundTaskSuggestions"] as? [String: Any])?.keys.map { $0 } ?? [])
        let now = Date().timeIntervalSince1970 * 1000
        return ((d["backgroundTaskSuggestions"] as? [[String: Any]]) ?? []).compactMap { t in
            guard let id = t["id"] as? String, !resolved.contains(id) else { return nil }
            if let exp = (t["expiresAt"] as? NSNumber)?.doubleValue, exp < now { return nil }
            return Proposal(id: id, title: t["title"] as? String ?? "Untitled", createdAt: (t["createdAt"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    /// The drone cast minus Pulsar (the Chief of Staff's own voice) and the
    /// "unknown" placeholder. Orchestrators are spread over it by a stable hash
    /// so the same orchestrator keeps the same voice across launches.
    static let orchestratorCast = DroneRegistry.categories.filter { $0 != "pulsar" && $0 != "unknown" }

    static func drone(for id: String, config: CommandCentreConfig) -> String {
        if let c = config.drones[id], DroneRegistry.isDrone(c) { return c }
        var h: UInt64 = 5381
        for b in id.utf8 { h = (h &* 33) &+ UInt64(b) }
        return orchestratorCast[Int(h % UInt64(orchestratorCast.count))]
    }
}

// MARK: - Store

/// Polls the reader every few seconds off the main thread, publishes the tree,
/// and speaks state changes through Pulsar's own voice queue.
@MainActor
final class AgentMapStore: ObservableObject {
    @Published private(set) var snapshot = AgentMapSnapshot()
    @Published private(set) var loading = true
    @Published var speakUpdates: Bool =
        UserDefaults.standard.object(forKey: "commandCentre.speakUpdates") as? Bool ?? true {
        didSet { UserDefaults.standard.set(speakUpdates, forKey: "commandCentre.speakUpdates") }
    }

    private let reader = AgentMapReader()
    private var pollTask: Task<Void, Never>?
    private var lastStates: [String: AgentNode.State]?
    private var lastSpoken: [String: Date] = [:]
    private var announcedNeeds = Set<String>()
    /// Called after every refresh (menu-bar and Dock badges).
    var onChange: ((AgentMapSnapshot) -> Void)?

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let reader = self?.reader else { return }
                let snap = await Task.detached(priority: .utility) { reader.build() }.value
                let drones = await DaemonAPI().fetchDrones()
                guard let self else { return }
                self.apply(Self.attach(drones, to: snap))
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() {
        let reader = self.reader
        Task {
            let snap = await Task.detached(priority: .userInitiated) { reader.build() }.value
            let drones = await DaemonAPI().fetchDrones()
            self.apply(Self.attach(drones, to: snap))
        }
    }

    /// Put each in-flight sub-agent drone on the session that spawned it.
    nonisolated static func attach(_ drones: [DaemonAPI.InFlightDrone], to snap: AgentMapSnapshot) -> AgentMapSnapshot {
        var bySession: [String: [String]] = [:]
        for d in drones { if let sid = d.session_id { bySession[sid, default: []].append(d.category) } }
        guard !bySession.isEmpty else { return snap }
        func fill(_ n: AgentNode) -> AgentNode {
            var n = n
            n.agents = Array(Set(n.cliIds.flatMap { bySession[$0] ?? [] })).sorted()
            n.children = n.children.map(fill)
            return n
        }
        var out = snap
        out.chiefOfStaff = out.chiefOfStaff.map(fill)
        out.sections = out.sections.map { AgentSection(id: $0.id, name: $0.name, roots: $0.roots.map(fill)) }
        return out
    }

    private func apply(_ snap: AgentMapSnapshot) {
        let nodes = snap.allNodes
        let needs = snap.needs
        if let previous = lastStates {
            // A session that just finished.
            for n in nodes where n.state == .done && previous[n.id] == .running {
                speak(n, "\(n.title) is done. \(n.detail)")
            }
            // Each new thing waiting on the user, announced once.
            for item in needs where !announcedNeeds.contains(item.id) {
                speak(item.session, "\(item.session.title): \(item.text)")
            }
        }
        announcedNeeds.formUnion(needs.map(\.id))
        lastStates = Dictionary(nodes.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        snapshot = snap
        loading = false
        onChange?(snap)
    }

    /// Speak through Pulsar's own queue in the session's drone voice. At most
    /// once a minute per session, so a busy session can't talk over the rest.
    private func speak(_ n: AgentNode, _ line: String) {
        guard speakUpdates else { return }
        if let t = lastSpoken[n.id], Date().timeIntervalSince(t) < 60 { return }
        lastSpoken[n.id] = Date()
        let text = String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
        let agent = n.role == .chiefOfStaff ? "pulsar" : n.drone
        Task { await DaemonAPI().speak(text: text, agent: agent, session: n.title, sessionRef: n.id) }
    }
}
