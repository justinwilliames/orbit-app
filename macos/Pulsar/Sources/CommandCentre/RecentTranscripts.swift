import Foundation

/// Check only a caller's candidate transcripts against the shared path index.
enum RecentTranscripts {
    static let windowSeconds: TimeInterval = 180
    private struct Stamp: Equatable {
        var inode: UInt64
        var size: UInt64
        var modified: Date
    }
    private struct Activity { var stamp: Stamp; var at: Date? }
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var values = BoundedCache<String, Activity>(capacity: 4096)
    }
    private static let cache = Cache()

    static func lastActivity(in file: URL, reads: SessionReads? = nil) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date else { return nil }
        let stamp = Stamp(inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0, modified: modified)
        if let hit = cache.lock.withLock({ cache.values[file.path] }), hit.stamp == stamp { return hit.at }
        reads?.transcript(file.path)
        let at = readLastActivity(in: file)
        cache.lock.withLock { cache.values[file.path] = Activity(stamp: stamp, at: at) }
        return at
    }

    /// The same answer from at most the last megabyte. The seven-day window asks this of a
    /// recently modified transcript whose own record says the session is old.
    static func recentActivity(in file: URL) -> Date? { readLastActivity(in: file, limit: 1_048_576) }

    /// Read backwards in bounded chunks: arbitrarily many ledger appends must not
    /// hide the last conversation entry. File dates are only filesystem metadata.
    private static func readLastActivity(in file: URL, limit: UInt64 = .max) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard var offset = try? handle.seekToEnd() else { return nil }
        let dates = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var suffix = Data(), skipping = false
        func timestamp(_ line: Data) -> Date? {
            guard let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  SessionRecoveryEvidence.isConversation(raw), let text = raw["timestamp"] as? String else { return nil }
            return fractional.date(from: text) ?? dates.date(from: text)
        }
        let floor = offset > limit ? offset - limit : 0
        while offset > floor {
            let count = min(offset, 65_536)
            offset -= count
            do {
                try handle.seek(toOffset: offset)
                guard var data = try handle.read(upToCount: Int(count)), !data.isEmpty else { return nil }
                data.append(suffix)
                while let newline = data.lastIndex(of: 10) {
                    let line = Data(data[data.index(after: newline)...])
                    data.removeSubrange(newline...)
                    if skipping { skipping = false; continue }
                    if let at = timestamp(line) { return at }
                }
                // Match the live reader's one MB record bound, including split lines.
                if data.count > 1_048_576 { suffix = Data(); skipping = true }
                else { suffix = data }
            } catch { return nil }
        }
        return skipping || offset > 0 ? nil : timestamp(suffix)
    }

    static func activeCliIDs(candidates: Set<String>, now: Date = Date(),
                             index: SessionFileIndex = .projects) -> Set<String> {
        Set(index.files(cliIDs: candidates).compactMap { file in
            guard file.deletingLastPathComponent().lastPathComponent != "subagents",
                  let activity = lastActivity(in: file),
                  now.timeIntervalSince(activity) >= 0, now.timeIntervalSince(activity) < windowSeconds else { return nil }
            return file.deletingPathExtension().lastPathComponent
        })
    }
}
