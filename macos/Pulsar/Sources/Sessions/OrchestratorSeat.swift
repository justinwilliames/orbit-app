import Foundation

/// The Orchestrator seat is Pulsar himself. Pulsar's own setup registers it, so it is
/// recognised the same way on every Mac, never by a title someone typed:
///
/// - `chiefOfStaffSessionId` in `~/.claude/command-centre.json`, which the bundled
///   `orbit-workspace` skill writes when Set up creates the seat, or
/// - a process started with `PULSAR_SEAT=orchestrator` (a headless CLI seat).
///
/// `LiveSessions` turns either into `recoverySeat == "orchestrator"` on the seat's own row.
enum OrchestratorSeat {
    static let marker = "orchestrator"

    /// Desktop ids carry a `local_` prefix that hooks and `say.sh` drop.
    static func sameSession(_ a: String?, _ b: String?) -> Bool {
        guard let a = a.map(bare), let b = b.map(bare), !a.isEmpty else { return false }
        return a == b
    }
    static func bare(_ id: String) -> String { id.hasPrefix("local_") ? String(id.dropFirst(6)) : id }

    /// A desktop record is the seat when any of its ids is the registered one.
    static func matches(recordIDs: [String], registered: String?) -> Bool {
        guard let registered, !registered.isEmpty else { return false }
        return recordIDs.contains { sameSession($0, registered) }
    }

    /// The successor a rotation recorded for this record, when any of its ids is a retired seat.
    static func successor(recordIDs: [String], retiredSeats: [String: String]) -> String? {
        guard !retiredSeats.isEmpty else { return nil }
        for (seat, successor) in retiredSeats where recordIDs.contains(where: { sameSession($0, seat) }) { return successor }
        return nil
    }

    /// The registered seat id, read again only when the file changes.
    static func registeredID(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let url = home.appendingPathComponent(".claude/command-centre.json")
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        lock.lock(); defer { lock.unlock() }
        if let cached, cached.path == url.path, cached.stamp == stamp { return cached.id }
        let id = stamp == nil ? nil : CommandCentreConfig.load(from: url).0.chiefOfStaffSessionId
        cached = (url.path, stamp, id)
        return id
    }
    private nonisolated(unsafe) static var cached: (path: String, stamp: Date?, id: String?)?
    private static let lock = NSLock()
}

extension LiveSession {
    /// Pulsar's own session: drawn as the hub, never as a session beside him.
    var isOrchestratorSeat: Bool { parentId == nil && !isAgent && recoverySeat?.lowercased() == OrchestratorSeat.marker }
}
