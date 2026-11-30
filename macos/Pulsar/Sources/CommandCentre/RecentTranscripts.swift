import Foundation

/// Claude's session record is rewritten at turn edges, not during a turn, so a
/// session in the middle of a long turn looked idle. Its CLI transcript
/// (~/.claude/projects/<project>/<cliSessionId>.jsonl) is appended on every
/// tool call, so a recent write there means the session is working now.
enum RecentTranscripts {
    static let windowSeconds: TimeInterval = 180
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: (at: Date, ids: Set<String>)?

    static func activeCliIDs(now: Date = Date(),
                             root: URL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent(".claude/projects")) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        if let cache, now.timeIntervalSince(cache.at) < 15 { return cache.ids }
        var ids = Set<String>()
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
            where file.pathExtension == "jsonl" {
                guard let modified = (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate,
                      now.timeIntervalSince(modified) < windowSeconds else { continue }
                ids.insert(file.deletingPathExtension().lastPathComponent)
            }
        }
        cache = (now, ids)
        return ids
    }
}
