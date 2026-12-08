import Foundation

/// Session (five-hour) and weekly (seven-day) usage per Claude account, as
/// Claude Code last reported it to the status line. `usage-record.sh` writes
/// one small file per account; this only reads them. No tokens, no network,
/// no CLI launch.
struct AccountUsageRecord: Decodable, Equatable, Sendable {
    struct Window: Decodable, Equatable, Sendable {
        var usedPercentage: Double?
        var resetsAt: Double?
        enum CodingKeys: String, CodingKey { case usedPercentage = "used_percentage", resetsAt = "resets_at" }
    }
    var account: String?
    var fiveHour: Window?
    var sevenDay: Window?
    var seenAt: Double
    enum CodingKeys: String, CodingKey { case account, fiveHour = "five_hour", sevenDay = "seven_day", seenAt = "seen_at" }
}

/// The last time an account hit its usage limit, as the chat saw it. One small file per
/// account, `<account>.limit.json`, next to the status-line readings.
struct AccountUsageLimit: Codable, Equatable, Sendable {
    var account: String
    var at: Double
    /// "five_hour", "seven_day" or another window name Claude Code reports; nil when unknown.
    var window: String?
    var resetsAt: Double?
    enum CodingKeys: String, CodingKey { case account, at, window, resetsAt = "resets_at" }
}

enum AccountUsage {
    /// A reading older than this is still shown, with its age.
    static let staleAfter: TimeInterval = 6 * 3600

    static func directory(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/Pulsar/usage", isDirectory: true)
    }

    static func read(account: String, home: URL) -> AccountUsageRecord? {
        guard ClaudeAccount(account) != nil else { return nil }
        let file = directory(home: home).appendingPathComponent(account + ".json")
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
              size.intValue <= 4096, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(AccountUsageRecord.self, from: data)
    }

    /// A limit older than this is no longer shown in the usage row.
    static let limitShownFor: TimeInterval = 7 * 86_400

    static func limitFile(account: String, home: URL) -> URL {
        directory(home: home).appendingPathComponent(account + ".limit.json")
    }

    /// Window and reset time from a Claude Code `rate_limit_event`, when it carries them.
    static func limitDetails(_ object: [String: Any]?) -> (window: String?, resetsAt: Double?) {
        guard let info = object?["rate_limit_info"] as? [String: Any] else { return (nil, nil) }
        let window = (info["rateLimitType"] ?? info["rate_limit_type"]) as? String
        var resets = ((info["resetsAt"] ?? info["resets_at"]) as? NSNumber)?.doubleValue
        if let value = resets, value > 100_000_000_000 { resets = value / 1000 }
        return (window.map { String($0.prefix(32)) }, resets)
    }

    /// Records the moment an account hits its usage limit: a `usage.limit` local event, and
    /// the per-account limit file the System health usage row reads.
    static func recordLimit(account: String, object: [String: Any]? = nil, home: URL,
                            events: LocalEvents = .shared, now: Date = Date()) {
        guard ClaudeAccount(account) != nil else { return }
        let details = limitDetails(object)
        var props: [String: Any] = ["account": account]
        if let window = details.window { props["window"] = window }
        if let resets = details.resetsAt { props["resets_at"] = resets }
        events.record("usage.limit", surface: "usage", target: account, props: props, at: now)
        let record = AccountUsageLimit(account: account, at: now.timeIntervalSince1970,
                                       window: details.window, resetsAt: details.resetsAt)
        do {
            try FileManager.default.createDirectory(at: directory(home: home), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = limitFile(account: account, home: home)
            try JSONEncoder().encode(record).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { NSLog("[Pulsar] usage limit save fail") }
    }

    static func readLimit(account: String, home: URL) -> AccountUsageLimit? {
        guard ClaudeAccount(account) != nil else { return nil }
        let file = limitFile(account: account, home: home)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
              size.intValue <= 4096, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(AccountUsageLimit.self, from: data)
    }

    /// One line per account: "default" first, labelled "Main".
    static func lines(accounts: [String], home: URL, now: Date = Date(), timeZone: TimeZone = .current) -> [String] {
        var seen = Set<String>()
        return (["default"] + accounts).filter { seen.insert($0).inserted }.compactMap { name in
            guard let account = ClaudeAccount(name) else { return nil }
            return line(label: account.label, record: read(account: name, home: home), now: now, timeZone: timeZone,
                        limit: readLimit(account: name, home: home))
        }
    }

    /// The lines System health shows: every account, read from disk.
    static func healthLines(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) -> [String] {
        let accounts = (try? ClaudeAccounts(home: home).load().accounts) ?? []
        return lines(accounts: accounts, home: home, now: now)
    }

    static func line(label: String, record: AccountUsageRecord?, now: Date, timeZone: TimeZone,
                     limit: AccountUsageLimit? = nil) -> String {
        var parts = [label]
        if let record {
            let seen = Date(timeIntervalSince1970: record.seenAt)
            parts += [window("Session", record.fiveHour, now: now, timeZone: timeZone),
                      window("Weekly", record.sevenDay, now: now, timeZone: timeZone, weekday: true),
                      "seen " + age(now.timeIntervalSince(seen))]
        } else {
            parts.append("no usage seen yet")
        }
        if let limit {
            let hit = Date(timeIntervalSince1970: limit.at)
            if (0..<limitShownFor).contains(now.timeIntervalSince(hit)) {
                parts.append("limit hit " + time(hit, now: now, timeZone: timeZone))
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func window(_ title: String, _ value: AccountUsageRecord.Window?, now: Date, timeZone: TimeZone,
                               weekday: Bool = false) -> String {
        let percent = value?.usedPercentage.map { "\(Int($0.rounded()))%" } ?? "unknown"
        guard let resets = value?.resetsAt else { return "\(title) \(percent)" }
        let date = Date(timeIntervalSince1970: resets)
        let when = time(date, now: now, timeZone: timeZone, weekday: weekday)
        return "\(title) \(percent) · " + (date > now ? "resets " : "reset ") + when
    }

    /// "3:10 pm" on the same day as `now`, otherwise "Thu 9:00 am". `weekday` always adds the day.
    private static func time(_ date: Date, now: Date, timeZone: TimeZone, weekday: Bool = false) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = !weekday && calendar.isDate(date, inSameDayAs: now) ? "h:mm a" : "EEE h:mm a"
        formatter.amSymbol = "am"; formatter.pmSymbol = "pm"
        return formatter.string(from: date)
    }

    static func age(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) d ago"
    }
}
