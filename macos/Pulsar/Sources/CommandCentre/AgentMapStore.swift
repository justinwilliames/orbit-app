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
        case running, waiting, blocked, done, idle, archived

        var label: String {
            switch self {
            case .running: return "Running"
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
    let lastActivityAt: Double
    /// The drone that speaks for this node's subtree (its orchestrator's drone).
    let drone: String
    var children: [AgentNode]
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
            if s.category == "needs_input" || s.category == "review_ready" || !s.needsAction.isEmpty { return .waiting }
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
                lastActivityAt: s.lastActivityAt, drone: myDrone, children: children)
        }

        var snap = AgentMapSnapshot(sessionFileCount: S.count)
        if let cosId, let s = S[cosId] {
            snap.chiefOfStaff = AgentNode(
                id: cosId, title: s.title, depth: 0, role: .chiefOfStaff, region: nil,
                state: state(s), detail: s.detail, openPRs: s.openPRs,
                lastActivityAt: s.lastActivityAt, drone: "pulsar", children: [])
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
            openPRs: prs.filter { ($0["state"] as? String) == "OPEN" }.count)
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

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let reader = self?.reader else { return }
                let snap = await Task.detached(priority: .utility) { reader.build() }.value
                guard let self else { return }
                self.apply(snap)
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
            self.apply(snap)
        }
    }

    private func apply(_ snap: AgentMapSnapshot) {
        let nodes = snap.allNodes
        if let previous = lastStates {
            for n in nodes {
                guard let was = previous[n.id], was != n.state else { continue }
                announce(n, from: was)
            }
        }
        lastStates = Dictionary(nodes.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        snapshot = snap
        loading = false
    }

    /// Speak a transition worth hearing: an agent that now needs the user, or
    /// one that finished. At most once a minute per session, so a session that
    /// flaps between states doesn't talk over everyone else.
    private func announce(_ n: AgentNode, from: AgentNode.State) {
        guard speakUpdates else { return }
        let line: String
        switch n.state {
        case .blocked: line = "\(n.title) is blocked. \(n.detail)"
        case .waiting: line = "\(n.title) is waiting on you. \(n.detail)"
        case .done where from == .running: line = "\(n.title) is done. \(n.detail)"
        default: return
        }
        if let t = lastSpoken[n.id], Date().timeIntervalSince(t) < 60 { return }
        lastSpoken[n.id] = Date()
        let text = String(line.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220))
        let agent = n.role == .chiefOfStaff ? "pulsar" : n.drone
        Task { await DaemonAPI().speak(text: text, agent: agent, session: n.title, sessionRef: n.id) }
    }
}
