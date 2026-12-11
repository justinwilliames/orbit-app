import Foundation

/// What Orbit shows for one Codex thread, read from its rollout and Codex's session index.
struct CodexRolloutSummary: Equatable, Sendable {
    var threadID: String
    /// Codex's own thread name if the person named it, else a short summary of the first
    /// message the person typed. Nil when neither is in the bounded read.
    var title: String?
    var cwd: String?
    var startedAt: Date?
    /// The rollout's modification time: Codex appends to it on every event.
    var lastActivityAt: Date
}

/// Reads Codex rollouts (`<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<time>-<thread>.jsonl`) for
/// the session rows Orbit already has, keyed by the thread id the process probe attaches.
///
/// The read is bounded so it can run on every live-sessions pass:
/// - only day folders from the last `days` days are searched, and the folder listing is
///   cached for `indexInterval` seconds;
/// - each rollout is read once for its head (at most `headBytes`), then only its size and
///   modification time are checked; the head is read again only while no title was found
///   and the file has grown;
/// - nothing but `session_meta` (cwd, start time) and the first user message is parsed, and
///   only a title of at most 80 characters is kept. No other message text is retained.
///
/// Not thread-safe: the owning actor (`LiveSessions`) calls it.
final class CodexRollouts {
    let root: URL
    let days: Int
    let headBytes: Int
    let indexInterval: TimeInterval
    private let now: () -> Date
    private var paths: [String: URL] = [:]
    private var names: [String: String] = [:]
    private var indexedAt = Date.distantPast
    private var cache: [String: (size: Int, summary: CodexRolloutSummary)] = [:]

    init(codexHome: URL = CodexRollouts.defaultHome(), days: Int = 7, headBytes: Int = 262_144,
         indexInterval: TimeInterval = 10, now: @escaping () -> Date = Date.init) {
        root = codexHome; self.days = days; self.headBytes = headBytes; self.indexInterval = indexInterval; self.now = now
    }

    /// `$CODEX_HOME` when the app was given one, else `~/.codex`.
    static func defaultHome(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let value = environment["CODEX_HOME"], value.hasPrefix("/") { return URL(fileURLWithPath: value, isDirectory: true) }
        return home.appendingPathComponent(".codex", isDirectory: true)
    }

    /// The summary for one thread, or nil when its rollout is not in the recent window.
    func summary(thread: String) -> CodexRolloutSummary? {
        let id = thread.lowercased()
        refreshIndex(force: false)
        if paths[id] == nil, now().timeIntervalSince(indexedAt) >= 1 { refreshIndex(force: true) }
        // FileManager attributes, not URL resource values: a URL caches those, which would
        // freeze the last-activity time at the first read.
        guard let url = paths[id],
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              let modified = attributes[.modificationDate] as? Date else { cache[id] = nil; return nil }
        if var hit = cache[id], hit.size == size || hit.summary.title != nil {
            hit.summary.lastActivityAt = modified
            if let name = names[id] { hit.summary.title = name }
            cache[id] = (size, hit.summary)
            return hit.summary
        }
        var summary = Self.read(url, thread: id, headBytes: headBytes)
        summary.lastActivityAt = modified
        if let name = names[id] { summary.title = name }
        cache[id] = (size, summary)
        return summary
    }

    /// Re-lists the recent day folders and the session index.
    private func refreshIndex(force: Bool) {
        guard force || now().timeIntervalSince(indexedAt) >= indexInterval else { return }
        indexedAt = now()
        var found: [String: URL] = [:]
        let calendar = Calendar(identifier: .gregorian)
        let fm = FileManager.default
        for offset in 0..<max(1, days) {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now()) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: day)
            guard let y = parts.year, let m = parts.month, let d = parts.day else { continue }
            let folder = root.appendingPathComponent(String(format: "sessions/%04d/%02d/%02d", y, m, d), isDirectory: true)
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let file = folder.appendingPathComponent(name)
                if let id = CodexCLI.threadID(rolloutPath: file.path) { found[id] = file }
            }
        }
        paths = found
        cache = cache.filter { found[$0.key] != nil }
        names = Self.threadNames(root.appendingPathComponent("session_index.jsonl"))
    }

    /// `session_index.jsonl`: one `{id, thread_name, updated_at}` per named thread; the last
    /// line for an id wins. Capped at the last 256 KB.
    static func threadNames(_ url: URL) -> [String: String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 262_144 ? end - 262_144 : 0)
        var names: [String: String] = [:]
        for line in String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self).split(separator: "\n") {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = row["id"] as? String, let name = row["thread_name"] as? String else { continue }
            let title = SessionTitle.plain(String(name.prefix(80)))
            if SessionTitle.isMeaningful(title) { names[id.lowercased()] = title }
        }
        return names
    }

    /// Parses the head of one rollout. Lines past `headBytes` are never read; a line cut by
    /// the cap is ignored.
    static func read(_ url: URL, thread: String, headBytes: Int) -> CodexRolloutSummary {
        var summary = CodexRolloutSummary(threadID: thread, lastActivityAt: .distantPast)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return summary }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: headBytes)) ?? Data()
        var lines = data.split(separator: 0x0a, omittingEmptySubsequences: true)
        if data.count == headBytes, data.last != 0x0a, !lines.isEmpty { lines.removeLast() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for line in lines {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let payload = row["payload"] as? [String: Any] else { continue }
            switch row["type"] as? String {
            case "session_meta":
                summary.cwd = payload["cwd"] as? String
                summary.startedAt = (payload["timestamp"] as? String).flatMap { formatter.date(from: $0) }
            case "response_item" where payload["type"] as? String == "message" && payload["role"] as? String == "user":
                guard summary.title == nil else { continue }
                for part in payload["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "input_text" {
                    if let title = title(fromUserText: part["text"] as? String ?? "") { summary.title = title; break }
                }
            default: continue
            }
            if summary.title != nil && summary.cwd != nil { break }
        }
        return summary
    }

    /// A title from what the person typed. Codex records its own context as user messages
    /// too (`<environment_context>`, `<user_instructions>`, AGENTS.md blocks); those are skipped.
    static func title(fromUserText text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("<"), !trimmed.hasPrefix("# AGENTS.md") else { return nil }
        let summary = SessionTitle.promptSummary(String(trimmed.prefix(400)))
        return summary == "Work in progress" ? nil : summary
    }
}
