import Foundation

/// Pulsar-only visibility records. Times match Claude's session activity in milliseconds.
enum WorkloadRemoval {
    struct Record: Codable, Equatable, Sendable {
        let removedAt: Double
        let activityAtRemove: Double
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulsar/removed.json")
    }

    static func canRemove(_ id: String, in snapshot: AgentMapSnapshot) -> Bool {
        // Fail closed when the reader has no metadata. Its container flag includes both
        // configured seats (local, bare and CLI IDs) and every lineage reference.
        id.hasPrefix("local_") && SessionLink.canOpen(id)
            && !snapshot.seatNodes.contains { $0.id == id }
            && snapshot.tuckSessions.contains { $0.id == id && !$0.container }
    }

    static func comesBack(activity: Double, record: Record) -> Bool {
        activity > record.activityAtRemove
    }

    static func load(from url: URL = url) throws -> [String: Record] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: url))
            .filter { $0.key.hasPrefix("local_") }
    }

    static func save(_ records: [String: Record], to url: URL = url) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(records.filter { $0.key.hasPrefix("local_") })
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
