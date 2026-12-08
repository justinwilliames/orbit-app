import SwiftUI

/// Bounded durable activity history. Actions never present transient notifications.
@MainActor
final class ActionActivity: ObservableObject {
    struct Entry: Codable, Equatable, Identifiable {
        let id: String
        var time: Date
        let kind: String
        let title: String
        var outcome: String
        var fallbackRequests: [MarkDoneQueue.Request]? = nil
        var fallbackURL: URL? = nil
    }
    static let shared = ActionActivity(url: (UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent("Library/Application Support/Pulsar/action-activity.json"))
    @Published private(set) var entries: [Entry] = []
    private(set) var retry: [String: () -> Void] = [:]
    private let url: URL

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            // Entries saved before the scrubber existed are scrubbed as they load.
            entries = Array(saved.suffix(50)).map { saved in
                Entry(id: saved.id, time: saved.time, kind: saved.kind,
                      title: ActivityScrubber.scrub(saved.title), outcome: ActivityScrubber.scrub(saved.outcome),
                      fallbackRequests: saved.fallbackRequests, fallbackURL: saved.fallbackURL)
            }
        }
        for entry in entries {
            if let requests = entry.fallbackRequests, let queue = entry.fallbackURL {
                retry[entry.id] = fallbackRetry(id: entry.id, title: entry.title, requests: requests, queue: queue)
            }
        }
    }

    func restore(id: String, kind: String, title: String, outcome: String, time: Date, retry: (() -> Void)? = nil) {
        if entries.contains(where: { $0.id == id }) { self.retry[id] = retry; return }
        record(id: id, kind: kind, title: title, outcome: outcome, retry: retry, time: time)
    }

    func record(id: String = UUID().uuidString, kind: String, title: String, outcome: String,
                retry: (() -> Void)? = nil,
                time: Date = Date(), fallbackRequests: [MarkDoneQueue.Request]? = nil, fallbackURL: URL? = nil) {
        // Titles and outcomes are free text (chat titles, error messages). Scrub secret-shaped
        // values before anything is kept in memory or written to disk.
        let entry = Entry(id: id, time: time, kind: kind,
                          title: ActivityScrubber.scrub(title), outcome: ActivityScrubber.scrub(outcome),
                          fallbackRequests: fallbackRequests, fallbackURL: fallbackURL)
        entries.removeAll { $0.id == id }
        entries.append(entry)
        entries.sort { $0.time < $1.time }
        entries = Array(entries.suffix(50))
        self.retry[id] = retry
        let retained = Set(entries.map(\.id))
        self.retry = self.retry.filter { retained.contains($0.key) }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        } catch { NSLog("[Pulsar] activity save fail") }
    }

    func recordFallback(id: String, title: String, requests: [MarkDoneQueue.Request], queue: URL, saved: Bool) {
        record(id: id, kind: "Remove", title: title,
               outcome: saved ? "Removed locally · queued for Orchestrator" : "Removed locally · couldn't save fallback",
               retry: saved ? nil : fallbackRetry(id: id, title: title, requests: requests, queue: queue),
               fallbackRequests: saved ? nil : requests, fallbackURL: saved ? nil : queue)
    }

    private func fallbackRetry(id: String, title: String, requests: [MarkDoneQueue.Request], queue: URL) -> () -> Void {
        { [weak self] in
            Task {
                let saved = await Task.detached(priority: .utility) {
                    do { try MarkDoneQueue.append(requests, to: queue); return true } catch { return false }
                }.value
                OrchestratorSender.log("remove", "fallback-retry", saved)
                self?.recordFallback(id: id, title: title, requests: requests, queue: queue, saved: saved)
            }
        }
    }
}

/// Value-pattern scrubber for the activity log. `LocalEvents` redacts by key name only; an
/// activity title or outcome is free text (chat titles, error messages), so secrets are found
/// by what they look like instead. Matches become `[redacted]` before anything is kept or
/// written to disk.
enum ActivityScrubber {
    static let replacement = "[redacted]"
    /// Registered values shorter than this are ignored, so a short common word can never be
    /// registered and then scrubbed from every entry.
    static let minimumRegisteredLength = 8

    private static let lock = NSLock()
    nonisolated(unsafe) private static var registered: Set<String> = []

    /// Registers a known secret value (for example a key read from the Keychain) so it is
    /// scrubbed wherever it appears, whatever its shape.
    static func register(secret: String) {
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count >= minimumRegisteredLength else { return }
        lock.lock(); defer { lock.unlock() }
        registered.insert(value)
    }

    static func unregister(secret: String) {
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        registered.remove(value)
    }

    /// Patterns in the order they apply. Prefixed tokens go first so their prefix is kept as
    /// context ("Bearer [redacted]") and the generic runs below do not split them.
    private static let patterns: [(NSRegularExpression, String)] = [
        // Authorization header values.
        (#"(?i)\b(Bearer)\s+[A-Za-z0-9._~+/=\-]{4,}"#, "$1 " + replacement),
        // Anthropic, OpenAI and similar API keys: sk-..., sk-ant-..., sk-proj-...
        (#"\bsk-[A-Za-z0-9_\-]{12,}"#, replacement),
        // Slack tokens: xoxb-, xoxp-, xoxa-, xoxr-, xoxs-, xoxe- and xoxe.xoxp-.
        (#"\bxox[a-z](?:\.xox[a-z])?-[A-Za-z0-9\-]{8,}"#, replacement),
        // Long hex runs: 32 or more hex digits (API keys, signing secrets, digests).
        (#"\b[0-9A-Fa-f]{32,}\b"#, replacement),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Candidate base64 runs. Each candidate is checked by `looksLikeBase64Secret` so long
    /// file paths and identifiers made of words survive.
    private static let base64Candidate = try! NSRegularExpression(pattern: #"[A-Za-z0-9+/_\-]{40,}={0,2}"#)

    static func scrub(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        lock.lock(); let secrets = registered.sorted { $0.count > $1.count }; lock.unlock()
        for secret in secrets where result.contains(secret) {
            result = result.replacingOccurrences(of: secret, with: replacement)
        }
        for (pattern, template) in patterns {
            let range = NSRange(result.startIndex..., in: result)
            result = pattern.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        let range = NSRange(result.startIndex..., in: result)
        for match in base64Candidate.matches(in: result, range: range).reversed() {
            guard let swiftRange = Range(match.range, in: result) else { continue }
            if looksLikeBase64Secret(result[swiftRange]) {
                result.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return result
    }

    /// A random base64 run of 40+ characters almost always mixes upper case, lower case and
    /// digits, and rarely has a `/` within 20 characters of the last one. A file path has short
    /// segments between slashes, so it fails the second check.
    static func looksLikeBase64Secret(_ run: Substring) -> Bool {
        var upper = false, lower = false, digit = false
        for scalar in run.unicodeScalars {
            switch scalar {
            case "A"..."Z": upper = true
            case "a"..."z": lower = true
            case "0"..."9": digit = true
            default: break
            }
        }
        guard upper, lower, digit else { return false }
        let longestSegment = run.split(separator: "/").map(\.count).max() ?? 0
        return longestSegment >= 20
    }
}
