import Foundation

/// Who the map, the List view and the counts show, and in what words.
///
/// Justin, 8 Dec 2026: "idle to me indicates it is a dead session ... if it is a dead session it
/// shouldnt show at all", and "if an agent has active sub-agents then it shouldnt be considered idle".
/// So the only states left are working and named waiting states. A row with no process and no
/// pending work leaves; a finished agent fades for a few seconds and then leaves.
enum MapPresence {
    enum State: Equatable {
        case working
        /// A question, a permission prompt or an approval.
        case waitingOnYou
        /// Live descendants, however deep.
        case waitingOnAgents(Int)
        /// A shell or monitor it started is still running.
        case waitingOnCommand(String)
        /// The process is alive at its prompt: the person's next message is what it waits for.
        case waitingForMessage
        /// Finished moments ago: drawn faded, then gone.
        case finished

        var words: String {
            switch self {
            case .working: return "Working"
            case .waitingOnYou: return "Waiting on you"
            case .waitingOnAgents(let n): return "Waiting on " + plural(n, "agent")
            case .waitingOnCommand(let label): return label
            case .waitingForMessage: return "Waiting for your next message"
            case .finished: return "Finished"
            }
        }
        var isActive: Bool { self == .working || self == .waitingOnYou || { if case .waitingOnCommand = self { return true }; return false }() }
        var isWaiting: Bool { self != .working && self != .finished }
    }

    /// How long a finished agent or exited session stays, fading, before it leaves.
    static let fade: TimeInterval = 6

    /// The state of every row that stays on the map. Rows absent from the result are dead.
    /// The Orchestrator seat always stays: it is the hub.
    static func states(_ rows: [LiveSession], now: Date) -> [String: State] {
        let ids = Set(rows.map(\.id))
        let children = Dictionary(grouping: rows.filter { $0.parentId.map(ids.contains) == true }, by: { $0.parentId! })
        var own: [String: State] = [:]
        for row in rows { own[row.id] = ownState(row, now: now) }
        // Live descendants by row, however deep.
        var memo: [String: Int] = [:]
        func liveBelow(_ id: String, _ seen: Set<String>) -> Int {
            if let hit = memo[id] { return hit }
            var total = 0
            for child in children[id] ?? [] where !seen.contains(child.id) {
                let next = seen.union([child.id])
                let below = liveBelow(child.id, next)
                let alive = (own[child.id].map { $0 != .finished } ?? false) || below > 0
                total += (alive ? 1 : 0) + below
            }
            memo[id] = total
            return total
        }
        var result: [String: State] = [:]
        for row in rows {
            let below = liveBelow(row.id, [row.id])
            let mine = own[row.id] ?? nil
            if row.isOrchestratorSeat {
                result[row.id] = below > 0 && mine != .waitingOnYou ? .waitingOnAgents(below) : (mine ?? .waitingForMessage)
                continue
            }
            // A lead blocked on its agents is waiting on them, never idle; a question still comes first.
            switch mine {
            case .waitingOnYou?: result[row.id] = mine
            // A session's own work shows while its agents run; an agent lead is waiting on its agents.
            case .working? where !row.isAgent: result[row.id] = mine
            case _ where below > 0: result[row.id] = .waitingOnAgents(below)
            case let state?: result[row.id] = state
            case nil: break
            }
        }
        return result
    }

    /// The row's own state, ignoring its descendants. Nil when it is dead.
    static func ownState(_ row: LiveSession, now: Date) -> State? {
        if row.hasOpenQuestion || row.state == .waiting_on_user && row.asksNow { return .waitingOnYou }
        let activity = row.activity(now: now)
        if activity == .waiting { return .waitingOnYou }
        if row.runsCommand == true, row.processBusy != true { return .waitingOnCommand(commandWords(row)) }
        if activity == .working && row.waitingOn == nil { return .working }
        let quiet = now.timeIntervalSince(row.lastActivityAt)
        if row.isAgent {
            // An agent runs until its stop arrives; mid-thought it writes nothing for a while.
            if row.state == .ended || activity == .done { return quiet < fade ? .finished : nil }
            // Mid-thought or inside an open tool call: working for as long as the row is live.
            if row.state == .thinking || row.state == .tool { return .working }
            return quiet < fade ? .finished : nil
        }
        if row.isRunning && row.processGone != true { return .waitingForMessage }
        if row.state == .thinking || row.state == .tool, quiet < 90 { return .working }
        return quiet < fade ? .finished : nil
    }

    static func commandWords(_ row: LiveSession) -> String {
        let action = (row.lastAction ?? "").lowercased()
        if action.contains("test") { return "Waiting on tests" }
        if action.contains(" ci") || action.contains("checks") || action.contains("gh run") || action.contains("gh pr") { return "Waiting on CI" }
        return "Waiting on a command"
    }

    /// One header line: "3 working · 1 waiting on you · 2 waiting". The hub seat counts as a row.
    static func countLabel(_ states: some Collection<State>) -> String {
        let working = states.filter { $0 == .working }.count
        let you = states.filter { $0 == .waitingOnYou }.count
        let waiting = states.filter { $0.isWaiting && $0 != .waitingOnYou }.count
        var parts = [plural(working, "working", "working")]
        if you > 0 { parts.append(plural(you, "waiting on you", "waiting on you")) }
        parts.append(plural(waiting, "waiting", "waiting"))
        return parts.joined(separator: " · ")
    }
}
