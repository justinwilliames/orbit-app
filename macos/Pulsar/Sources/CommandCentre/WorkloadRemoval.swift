import Darwin
import Foundation

/// Eligibility for Pulsar's local Remove action.
enum WorkloadRemoval {
    static func canRemove(_ id: String, in snapshot: AgentMapSnapshot) -> Bool {
        // Fail closed when the reader has no metadata. Its container flag includes both
        // configured seats (local, bare and CLI IDs) and every lineage reference.
        id.hasPrefix("local_") && SessionLink.canOpen(id)
            && !snapshot.seatNodes.contains { $0.id == id }
            && snapshot.tuckSessions.contains { $0.id == id && !$0.container }
    }

}

/// Append-only from Pulsar's perspective. The Orchestrator owns processing/removal.
enum MarkDoneQueue {
    struct Request: Codable, Equatable, Sendable {
        let sessionId: String
        let title: String
        let requestedAt: Double
    }

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/command-centre/mark-done-queue.json")
    }

    static func append(_ requests: [Request], to url: URL = url) throws {
        guard !requests.isEmpty else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Lock a stable sibling: the queue inode changes on atomic replacement.
        let descriptor = Darwin.open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { Darwin.close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { flock(descriptor, LOCK_UN) }
        var entries: [[String: Any]] = []
        if FileManager.default.fileExists(atPath: url.path) {
            guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            entries = saved
        }
        var ids = Set(entries.compactMap { $0["sessionId"] as? String })
        for request in requests where ids.insert(request.sessionId).inserted {
            entries.append(["sessionId": request.sessionId, "title": request.title, "requestedAt": request.requestedAt])
        }
        let data = try JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}
