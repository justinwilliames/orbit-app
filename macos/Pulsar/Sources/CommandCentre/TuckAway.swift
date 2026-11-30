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
        session.activity > record.activityAtClear || session.openPR || needsUser(session)
            || session.pendingProposal || session.container || session.autoArchiveExempt
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulsar/cleared.json")
    }

    static func load(from url: URL = url) throws -> [String: Record] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: url))
    }

    static func save(_ records: [String: Record], to url: URL = url) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records.filter { $0.key.hasPrefix("local_") })
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
