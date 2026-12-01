import Foundation

/// Only already-reported CLI status enters this cache. Health never launches a CLI,
/// reads credentials or guesses a quota from process activity.
final class HealthUsageCache: @unchecked Sendable {
    static let shared = HealthUsageCache()
    private let lock = NSLock()
    private var entries: [String: (Date, String)] = [:]
    func record(_ status: ClaudeCLIStatus) {
        guard let date = status.verifiedAt else { return }
        record(key: "Claude · " + status.account.name, at: date,
            text: (status.loggedIn ? "Connected" : "Not connected") + " · Plan: " + (status.subscription ?? "unknown") + " · Limit: " + (status.usage ?? "unknown"))
    }
    func record(key: String, at date: Date, text: String) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = (date, String(text.prefix(240)))
    }
    func lines(accounts: [String], now: Date = Date()) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return (accounts.map { "Claude · " + $0 } + ["Codex"]).map { key in
            guard let (date, text) = entries[key], (0..<300).contains(now.timeIntervalSince(date)) else { return key + " · unknown" }
            return key + " · " + text
        }
    }
}
