import Foundation

/// An append-only, local metadata index. No transcript bodies or account credentials.
/// Cursors consume only complete appended JSONL lines; Today queries never scan transcripts.
actor LiveMapHistory {
    static let shared = LiveMapHistory(root: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/pulsar/map-activity"))
    struct Event: Codable, Equatable, Sendable { let at: Date; let row: LiveSession }
    private let root: URL?
    private var day: Date?
    private var offset: UInt64 = 0
    private var events: [Event] = []
    private var latest: [String: LiveSession] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    init(root: URL? = nil) { self.root = root }
    private func file(_ day: Date) -> URL? { root?.appendingPathComponent("\(Int(day.timeIntervalSince1970)).jsonl") }
    private func load(now: Date, calendar: Calendar) {
        let start = calendar.startOfDay(for: now)
        if day != start { day = start; offset = 0; events = []; latest = [:] }
        guard let url = file(start), let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return }
        if size < offset { offset = 0; events = []; latest = [:] }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd() else { return }
        var consumed = 0
        for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast() {
            consumed += line.count + 1
            if let event = try? decoder.decode(Event.self, from: Data(line)) { events.append(event); latest[event.row.id] = event.row }
        }
        offset += UInt64(consumed)
    }
    func record(_ snapshot: LiveSessionsSnapshot, now: Date = Date(), calendar: Calendar = .current) {
        load(now: now, calendar: calendar)
        let start = calendar.startOfDay(for: now)
        var appended = Data()
        for row in snapshot.sessions.sorted(by: { $0.id < $1.id }) where !row.isArchived && !row.isExcluded && row.lastActivityAt >= start {
            // Elapsed/live are derived clock values, not new activity events.
            var comparable = row; comparable.elapsed = 0; comparable.live = false
            if latest[row.id] == comparable { continue }
            let event = Event(at: min(now, row.lastActivityAt), row: comparable)
            events.append(event); latest[row.id] = comparable
            if let data = try? encoder.encode(event) { appended.append(data); appended.append(10) }
        }
        guard !appended.isEmpty, let url = file(start), let root else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: appended)
            offset = try handle.offset()
        } catch { /* Readable in-memory history survives an unwritable index. */ }
    }
    func read(now: Date = Date(), calendar: Calendar = .current) -> [Event] {
        load(now: now, calendar: calendar)
        return events.sorted { $0.at == $1.at ? $0.row.id < $1.row.id : $0.at < $1.at }
    }
    static func rows(_ events: [Event], at time: Date) -> [LiveSession] {
        var rows: [String: LiveSession] = [:]
        for event in events where event.at <= time && event.row.startedAt <= time { rows[event.row.id] = event.row }
        return rows.values.sorted { $0.id < $1.id }
    }
    struct Summary: Equatable {
        let sessions: Int; let agents: Int; let peak: Int; let peakAt: Date
        var label: String { "Today: \(sessions) sessions · \(agents) sub-agents · peak \(peak) at once (\(peakAt.formatted(date: .omitted, time: .shortened)))" }
    }
    static func summary(_ events: [Event], now: Date, calendar: Calendar = .current) -> Summary {
        let rows = rows(events, at: now), start = calendar.startOfDay(for: now)
        // Peak uses observed live windows, not an entire session lifetime that may
        // include hours of idle time. Merge each member's windows before the sweep.
        let spans = Dictionary(grouping: events.filter { $0.at <= now }, by: { $0.row.id }).values.flatMap { values -> [(Date, Int)] in
            var windows: [(Date, Date)] = []
            for event in values.sorted(by: { $0.at < $1.at }) {
                let began = max(start, event.row.lastActivityAt)
                let ended = max(began.addingTimeInterval(0.001), min(now, began.addingTimeInterval(event.row.state == .ended ? 0 : 600)))
                if event.row.state == .ended, let last = windows.last, began <= last.1 {
                    windows[windows.count - 1].1 = min(last.1, ended)
                } else if let last = windows.last, began <= last.1 {
                    windows[windows.count - 1].1 = max(last.1, ended)
                } else { windows.append((began, ended)) }
            }
            return windows.flatMap { [($0.0, 1), ($0.1, -1)] }
        }.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        var count = 0, peak = 0, peakAt = start
        for (at, delta) in spans { count += delta; if count > peak { peak = count; peakAt = at } }
        return Summary(sessions: rows.filter { $0.parentId == nil }.count, agents: rows.filter { $0.parentId != nil }.count, peak: peak, peakAt: peakAt)
    }
}

/// Binary-searchable per-session replay index, prepared when new log events arrive.
struct LiveMapTimeline {
    let series: [String: [LiveMapHistory.Event]]
    let summary: LiveMapHistory.Summary
    init(events: [LiveMapHistory.Event], now: Date = Date()) {
        series = Dictionary(grouping: events, by: { $0.row.id }).mapValues { $0.sorted { $0.at < $1.at } }
        summary = LiveMapHistory.summary(events, now: now)
    }
    func rows(at cursor: Date) -> [LiveSession] {
        series.values.compactMap { events in
            var low = 0, high = events.count
            while low < high {
                let mid = (low + high) / 2
                if events[mid].at <= cursor { low = mid + 1 } else { high = mid }
            }
            guard low > 0, events[low - 1].row.startedAt <= cursor else { return nil }
            return events[low - 1].row
        }.sorted { $0.id < $1.id }
    }
}
