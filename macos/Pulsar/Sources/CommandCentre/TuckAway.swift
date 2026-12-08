import Foundation

/// All times use the session files' milliseconds since epoch.
enum TuckAway {
    static let quietPeriod: Double = 3 * 24 * 60 * 60 * 1000

    struct Session: Equatable, Sendable {
        let id: String
        var archived = false
        var state: AgentNode.State = .idle
        var category: String?
        var container = false
        var openPR = false
        var pendingProposal = false
        var autoArchiveExempt = false
        var needsUser = false
        var routine: String?
        var createdAt: Double = 0
        var activity: Double = 0
    }

    struct Record: Codable, Equatable, Sendable {
        var clearedAt: Double
        var rule: String
        var by: String
        var activityAtClear: Double
        var keep: Bool
        /// A user removal of a routine applies to future runs too.
        var scheduledTaskId: String? = nil

        var tucked: Bool { clearedAt > 0 && !keep }
    }

    static func needsUser(_ session: Session) -> Bool {
        session.needsUser || session.state == .blocked || session.state == .waiting
            || ["blocked", "waiting", "needs_input", "review_ready", "needs_action"].contains(session.category ?? "")
    }

    static func canTuck(_ session: Session, record: Record? = nil) -> Bool {
        !session.archived && (session.state == .done || session.state == .idle)
            && !session.container && !session.openPR && !session.pendingProposal
            && !session.autoArchiveExempt && record?.keep != true && !needsUser(session)
    }

    static func rule(for session: Session, among sessions: [Session], record: Record? = nil, now: Double) -> String? {
        guard canTuck(session, record: record) else { return nil }
        if ["completed", "error"].contains(session.category ?? ""), now - session.activity > quietPeriod { return "A" }
        if let routine = session.routine,
           sessions.contains(where: { $0.id != session.id && $0.routine == routine && $0.createdAt > session.createdAt }) { return "B" }
        return nil
    }

    static func comesBack(_ session: Session, record: Record) -> Bool {
        if record.rule == "removed" {
            return record.scheduledTaskId == nil && session.activity > record.activityAtClear
        }
        return session.activity > record.activityAtClear || session.openPR || needsUser(session)
            || session.pendingProposal || session.container || session.autoArchiveExempt
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulsar/cleared.json")
    }

    static func load(from url: URL = url) throws -> [String: Record] {
        var records = FileManager.default.fileExists(atPath: url.path)
            ? try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: url)) : [:]
        let legacy = url.deletingLastPathComponent().appendingPathComponent("removed.json")
        if FileManager.default.fileExists(atPath: legacy.path) {
            struct Legacy: Decodable { let removedAt: Double; let activityAtRemove: Double }
            let removed = try JSONDecoder().decode([String: Legacy].self, from: Data(contentsOf: legacy))
            for (id, old) in removed where id.hasPrefix("local_") {
                // The old removal store took precedence over an automatic/manual tuck.
                // Preserve any already-migrated record, including its routine identity.
                if records[id]?.rule == "removed" { continue }
                records[id] = Record(clearedAt: old.removedAt, rule: "removed", by: "user",
                                     activityAtClear: old.activityAtRemove, keep: false)
            }
            try save(records, to: url)
            try FileManager.default.removeItem(at: legacy)
        }
        return records
    }

    static func save(_ records: [String: Record], to url: URL = url) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records.filter { $0.key.hasPrefix("local_") })
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
