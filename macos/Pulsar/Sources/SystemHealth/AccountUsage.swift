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

    /// One line per account: "default" first, labelled "Main".
    static func lines(accounts: [String], home: URL, now: Date = Date(), timeZone: TimeZone = .current) -> [String] {
        var seen = Set<String>()
        return (["default"] + accounts).filter { seen.insert($0).inserted }.compactMap { name in
            guard let account = ClaudeAccount(name) else { return nil }
            return line(label: account.label, record: read(account: name, home: home), now: now, timeZone: timeZone)
        }
    }

    /// The lines System health shows: every account, read from disk.
    static func healthLines(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) -> [String] {
        let accounts = (try? ClaudeAccounts(home: home).load().accounts) ?? []
        return lines(accounts: accounts, home: home, now: now)
    }

    static func line(label: String, record: AccountUsageRecord?, now: Date, timeZone: TimeZone) -> String {
        guard let record else { return label + " · no usage seen yet" }
        let seen = Date(timeIntervalSince1970: record.seenAt)
        return [label,
                window("Session", record.fiveHour, now: now, timeZone: timeZone),
                window("Weekly", record.sevenDay, now: now, timeZone: timeZone, weekday: true),
                "seen " + age(now.timeIntervalSince(seen))].joined(separator: " · ")
    }

    private static func window(_ title: String, _ value: AccountUsageRecord.Window?, now: Date, timeZone: TimeZone,
                               weekday: Bool = false) -> String {
        let percent = value?.usedPercentage.map { "\(Int($0.rounded()))%" } ?? "unknown"
        guard let resets = value?.resetsAt else { return "\(title) \(percent)" }
        let date = Date(timeIntervalSince1970: resets)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = !weekday && calendar.isDate(date, inSameDayAs: now) ? "h:mm a" : "EEE h:mm a"
        formatter.amSymbol = "am"; formatter.pmSymbol = "pm"
        let when = formatter.string(from: date)
        return "\(title) \(percent) · " + (date > now ? "resets " : "reset ") + when
    }

    static func age(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) d ago"
    }
}
