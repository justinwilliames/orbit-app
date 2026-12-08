import Combine
import Foundation

/// What needs the user, for every pane: the Orchestrator's `needs_you` rows, and questions open
/// in running sessions. A session's own summary of an ended turn is never a wait.
struct UserWaits: Equatable {
    /// `needs_you` rows: the log's own, then one for each open question it doesn't cover.
    let rows: [WorkLogRow]
    let sessionIDs: Set<String>
    var count: Int { rows.count }

    init(log: WorkLog?, sessions: [LiveSession]) {
        var rows = log?.rows.filter { $0.state == .needsYou } ?? []
        var waiting = Set<String>()
        for session in sessions.sorted(by: { $0.id < $1.id }) where !session.isExcluded && !session.isArchived {
            // Asking an agent's question is its owner's to show.
            if rows.contains(where: { Self.matches($0, session) }) { waiting.insert(session.id) }
            else if session.hasOpenQuestion {
                waiting.insert(session.id)
                let title = SessionTitle.plain(session.displayTitle)
                rows.append(WorkLogRow(id: "session-" + session.id, title: title, state: .needsYou, line: "",
                    updatedAt: session.lastActivityAt, link: nil, needs: Self.question(session), sessions: [session.id]))
            }
        }
        self.rows = rows; sessionIDs = waiting
    }
    func contains(_ session: LiveSession) -> Bool { sessionIDs.contains(session.id) }

    /// The row's named sessions, or the session working on it by mission or by the same title.
    private static func matches(_ row: WorkLogRow, _ session: LiveSession) -> Bool {
        if !row.sessions.isEmpty {
            return row.sessions.contains(session.id) || session.cliSessionId.map(row.sessions.contains) == true
        }
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        if let mission = session.mission, same(mission, row.id) || same(mission, row.title) { return true }
        return !session.isAgent && same(SessionTitle.plain(session.displayTitle), row.title)
    }
    private static func question(_ session: LiveSession) -> String {
        let tool = session.pendingToolCall
        if session.tool == "AskUserQuestion" || tool?.tool == "AskUserQuestion" { return "Answer its question." }
        if session.permissionRequested == true { return tool.map { "Allow or refuse " + $0.label + "." } ?? "Answer its permission request." }
        return "Answer its question."
    }
    /// The Dock badge. Nil hides it.
    @MainActor static func badge(workLog: WorkLogStore, sessions: LiveSessionStore) -> AnyPublisher<String?, Never> {
        workLog.$log.combineLatest(sessions.$snapshot)
            .map { UserWaits(log: $0, sessions: $1.sessions).count }
            .removeDuplicates().map { $0 > 0 ? "\($0)" : nil }.eraseToAnyPublisher()
    }
    /// The log with the open questions in it.
    func merged(into log: WorkLog?) -> WorkLog? {
        guard log != nil || !rows.isEmpty else { return nil }
        var next = log ?? WorkLog(curatedAt: rows.compactMap(\.updatedAt).max() ?? Date(), rows: [])
        let known = Set(next.rows.map(\.id))
        next.rows += rows.filter { !known.contains($0.id) }
        return next
    }
}
