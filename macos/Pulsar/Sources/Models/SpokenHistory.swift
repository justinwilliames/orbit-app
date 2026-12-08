import Foundation
import CryptoKit

struct LoggedSpokenLine: Sendable {
    let id: String
    let timestamp: Date
    let category: String
    let text: String
    var sessionRef: String? = nil
    var sessionTitle: String? = nil
    var status: String? = nil
}

enum SpokenHistory {
    static func timestamp(_ raw: String?) -> Date {
        guard let raw else { return .distantPast }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw) ?? .distantPast
    }
    static func timeLabel(_ date: Date, now: Date = Date()) -> String {
        guard date != .distantPast else { return "" }
        if now.timeIntervalSince(date) < 60 && now >= date { return "now" }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
    static func startsDay(_ date: Date, after newer: Date?, calendar: Calendar = .current) -> Bool {
        guard date != .distantPast, let newer, newer != .distantPast else { return false }
        return !calendar.isDate(date, inSameDayAs: newer)
    }

    /// Today, Yesterday, or the date.
    static func dayLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    static func read(from url: URL, limit: Int = 50) -> [LoggedSpokenLine] {
        guard let file = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? file.close() }
        // Bound startup IO even after a long-running installation.
        let size = (try? file.seekToEnd()) ?? 0
        let offset = size > 2_097_152 ? size - 2_097_152 : 0
        try? file.seek(toOffset: offset)
        let data = (try? file.readToEnd()) ?? Data()
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        var position = offset
        let records = lines.enumerated().compactMap { index, line -> LoggedSpokenLine? in
            let lineOffset = position
            position += UInt64(line.count + 1)
            guard !(offset > 0 && index == 0), let raw = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  raw["muted"] as? Bool != true, raw["test"] as? Bool != true,
                  !["muted", "test", "test-accepted"].contains(raw["status"] as? String ?? ""),
                  let text = raw["text"] as? String, !text.isEmpty else { return nil }
            return LoggedSpokenLine(id: raw["id"] as? String ?? "log-\(lineOffset)-\(SHA256.hash(data: Data(line)))",
                timestamp: timestamp(raw["ts"] as? String ?? raw["timestamp"] as? String), category: DroneRegistry.resolvedCategory(raw["resolved_category"] as? String ?? raw["agent"] as? String), text: text, sessionRef: raw["session_ref"] as? String, sessionTitle: raw["session"] as? String, status: raw["status"] as? String)
        }
        var seen = Set<String>()
        return Array(records.reversed().filter { seen.insert($0.id).inserted }.prefix(limit))
    }
}
