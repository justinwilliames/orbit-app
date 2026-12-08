import Foundation

struct MissionSettings: Equatable, Sendable {
    var asksLog = "~/.claude/pulsar/asks-log.md"
    var doneHideHours: Double = 24
    var parkedDays: Double = 3
    var prioritisedCap = 5
    var visibleCap = 15

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        var value = Self()
        value.asksLog = defaults.string(forKey: "missions.asksLog") ?? value.asksLog
        if defaults.object(forKey: "missions.doneHideHours") != nil { value.doneHideHours = max(0, defaults.double(forKey: "missions.doneHideHours")) }
        if defaults.object(forKey: "missions.parkedDays") != nil { value.parkedDays = max(0, defaults.double(forKey: "missions.parkedDays")) }
        if defaults.object(forKey: "missions.prioritisedCap") != nil { value.prioritisedCap = max(0, defaults.integer(forKey: "missions.prioritisedCap")) }
        if defaults.object(forKey: "missions.visibleCap") != nil { value.visibleCap = max(0, defaults.integer(forKey: "missions.visibleCap")) }
        return value
    }
}

struct MissionAsk: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var words = ""
    var createdAt: Date
    var updatedAt: Date
    var status: String
    var ownerID: String?
    var ownerTitle: String?
    var sessions: [String] = []
    var section = ""
    var lastUpdate = ""
    var question: String?
    var needsSince: Date?
    var links: [String] = []
    var doneAt: Date?
    var priority: Double?
    var excluded = false
    var mission: String? = nil
    /// Set for work-log rows: the Orchestrator's own state decides the column, never text heuristics.
    var column: MissionColumn? = nil
    var statusLine: String { lastUpdate.isEmpty ? status : lastUpdate }
}

enum MissionColumn: String, CaseIterable, Sendable {
    case waiting = "Waiting on you", active = "Active", prioritised = "Prioritised", done = "Done", parked = "Parked"
}

struct Mission: Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var history: [MissionAsk]
    var column: MissionColumn
    var liveSessions: [LiveSession] = []
    /// The open row's ask when any row waits on the user (e.g. "Waiting on you: yes to upload").
    var waitingOn: String? = nil
    var accountNames: [String] = []
    var accountLabels: String {
        let labels = Set(accountNames.isEmpty ? liveSessions.map(\.accountLabel) : accountNames).sorted()
        return labels.isEmpty ? ClaudeAccount.default.label : labels.joined(separator: ", ")
    }
    var latest: MissionAsk { history.last! }
    var summary: String {
        if let waitingOn { return waitingOn }
        if let question = latest.question { return question }
        if column == .active, latest.lastUpdate.isEmpty,
           let current = liveSessions.max(by: { $0.lastActivityAt < $1.lastActivityAt }),
           !current.status.isEmpty, current.status != "Ready" { return current.status }
        return latest.statusLine
    }
    var sessionIDs: Set<String> { Set(history.flatMap { $0.sessions + [$0.ownerID].compactMap { $0 } }) }
    var priority: Double { latest.priority ?? .greatestFiniteMagnitude }
    static func trimmed(_ text: String, limit: Int = 180) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        var result = ""
        for word in words {
            let next = result.isEmpty ? String(word) : result + " " + word
            if next.count > limit { return (result.isEmpty ? String(word) : result) + "…" }
            result = next
        }
        return result
    }
}

struct MissionBoard: Equatable, Sendable {
    var missions: [Mission] = []
    var settings = MissionSettings()
    var source: String?
    var error: String?
    var now = Date.distantPast
    /// The newest time the source says it changed (work log: its newest `updatedAt`), never a load time.
    var updatedAt: Date? = nil

    func cards(_ column: MissionColumn, showDone: Bool = false) -> [Mission] {
        let rows = missions.filter { $0.column == column }
        if column == .waiting || column == .active || column == .parked { return rows }
        if column == .done && showDone { return rows }
        let protectedCount = missions.filter { $0.column == .waiting || $0.column == .active }.count
        let budget = max(0, settings.visibleCap - protectedCount)
        if column == .prioritised { return Array(rows.prefix(min(settings.prioritisedCap, budget))) }
        let priorityCount = cards(.prioritised).count
        return Array(rows.filter { now.timeIntervalSince($0.latest.doneAt ?? $0.latest.updatedAt) < settings.doneHideHours * 3600 }
            .prefix(max(0, budget - priorityCount)))
    }
    var visible: [Mission] { [MissionColumn.waiting, .active, .prioritised, .done].flatMap { cards($0) } }
}

enum MissionParser {
    /// Regex cleaning runs for every live title on every poll; cache results (titles repeat).
    private static let cleanCache: NSCache<NSString, NSString> = { let c = NSCache<NSString, NSString>(); c.countLimit = 4096; return c }()
    static func clean(_ text: String) -> String {
        if let hit = cleanCache.object(forKey: text as NSString) { return hit as String }
        let value = cleanUncached(text)
        cleanCache.setObject(value as NSString, forKey: text as NSString)
        return value
    }
    private static func cleanUncached(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"[*`_~]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func date(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            let seconds = number.doubleValue
            return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
        }
        guard let text = value as? String else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
    static func json(_ data: Data, fallbackDate: Date) throws -> [MissionAsk] {
        let raw = try JSONSerialization.jsonObject(with: data)
        guard let root = raw as? [String: Any], let asks = root["asks"] as? [[String: Any]] else {
            throw NSError(domain: "Missions", code: 1, userInfo: [NSLocalizedDescriptionKey: "The asks file has no asks array."])
        }
        return asks.enumerated().compactMap { index, row in
            let title = SessionTitle.plain(clean(row["title"] as? String ?? row["mission"] as? String ?? row["question"] as? String ?? row["words"] as? String ?? ""))
            guard !title.isEmpty else { return nil }
            let owner = row["owner"] as? [String: Any] ?? [:]
            let target = row["target"] as? [String: Any] ?? [:]
            let needs = row["needsUser"] as? [String: Any]
            let update = row["lastUpdate"] as? [String: Any]
            let sessions = (row["sessions"] as? [Any] ?? []).compactMap { value -> String? in
                if let id = value as? String { return id }
                let object = value as? [String: Any]
                return object?["sessionId"] as? String ?? object?["id"] as? String
            }
            return MissionAsk(id: row["id"] as? String ?? "ask-\(index)", title: title,
                words: row["words"] as? String ?? "", createdAt: date(row["createdAt"]) ?? fallbackDate,
                updatedAt: date(row["updatedAt"]) ?? date(update?["at"]) ?? date(row["createdAt"]) ?? fallbackDate,
                status: clean((row["status"] as? String ?? "").replacingOccurrences(of: "_", with: " ")), ownerID: owner["sessionId"] as? String ?? target["session_local_id"] as? String,
                ownerTitle: owner["title"] as? String, sessions: sessions + [target["cli_session_id"] as? String].compactMap { $0 }, section: row["section"] as? String ?? "",
                lastUpdate: clean(row["lastUpdate"] as? String ?? update?["text"] as? String ?? ""),
                question: needs.map { $0["question"] as? String ?? "Waiting for your input" } ?? (row["waiting_on"] as? String == "user" ? row["question"] as? String : nil), needsSince: date(needs?["since"]),
                links: (row["links"] as? [Any] ?? []).compactMap { ($0 as? String) ?? ($0 as? [String: Any])?["url"] as? String },
                doneAt: date(row["doneAt"]), priority: (row["priority"] as? NSNumber)?.doubleValue,
                excluded: ScheduledRun.routine(in: row) != nil || row["isFixture"] as? Bool == true || row["isTest"] as? Bool == true,
                mission: row["mission"] as? String ?? (row["mission"] as? [String: Any])?["id"] as? String)
        }
    }

    static func logDate(_ text: String, relativeTo now: Date) -> Date? {
        if let iso = date(text) { return iso }
        // Running logs sometimes intentionally redact the final minute digit as “x”.
        let text = clean(text).replacingOccurrences(of: "x", with: "0")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let calendar = Calendar.current
        let year = calendar.component(.year, from: now)
        for format in ["yyyy d MMM HH:mm", "yyyy d MMM H:mm", "yyyy d MMM", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            let hasYear = text.range(of: #"^\d{4}-"#, options: .regularExpression) != nil
            if let date = formatter.date(from: hasYear ? text : "\(year) " + text) {
                return date.timeIntervalSince(now) > 86400 ? calendar.date(byAdding: .year, value: -1, to: date) : date
            }
        }
        return nil
    }

    static func markdown(_ text: String, fallbackDate: Date) -> [MissionAsk] {
        var section = "", rows: [MissionAsk] = []
        for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") { section = clean(String(line.dropFirst(3))); continue }
            guard !section.lowercased().hasPrefix("timeline"), line.hasPrefix("|"), line.hasSuffix("|") else { continue }
            let cells = line.dropFirst().dropLast().components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count == 2 || cells.count == 4,
                  !cells.allSatisfy({ $0.range(of: #"^[\s:-]*$"#, options: .regularExpression) != nil }) else { continue }
            let ask = clean(cells[cells.count == 4 ? 1 : 0])
            guard !ask.isEmpty, !["ask", "date"].contains(ask.lowercased()) else { continue }
            let status = clean(cells.last ?? "")
            let owner = cells.count == 4 ? clean(cells[2]) : ""
            let ownerID = cells.count == 4 ? cells[2].range(of: #"(?:local_[\w-]+|[0-9a-fA-F]{8}-[0-9a-fA-F-]{27,})"#, options: .regularExpression).map { String(cells[2][$0]) } : nil
            let timestamp = cells.count == 4 ? logDate(cells[0], relativeTo: fallbackDate) ?? fallbackDate : fallbackDate
            rows.append(MissionAsk(id: "log-\(index)", title: ask, createdAt: timestamp, updatedAt: timestamp,
                status: status, ownerID: ownerID, ownerTitle: owner.isEmpty ? nil : owner, section: section,
                lastUpdate: status.isEmpty ? section : status))
        }
        return rows
    }
}

struct MissionReader: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser
    /// One mission per open work-log row: needs_you, then working, then waiting. Done rows stay off.
    static func board(_ log: WorkLog, settings: MissionSettings, source: String?, now: Date = Date()) -> MissionBoard {
        let order: [WorkLogRow.State] = [.needsYou, .working, .waiting]
        let missions = log.rows.filter { $0.state != .done }.map { row -> Mission in
            let at = row.updatedAt ?? log.curatedAt
            let column: MissionColumn = row.state == .needsYou ? .waiting : row.state == .working ? .active : .prioritised
            let ask = MissionAsk(id: row.id, title: row.title, createdAt: at, updatedAt: at, status: row.state.word,
                sessions: row.sessions.sorted(), lastUpdate: row.state == .needsYou ? (row.needs ?? row.line) : row.line,
                question: row.state == .needsYou ? row.needs : nil, links: row.link.map { [$0.absoluteString] } ?? [],
                mission: row.id, column: column)
            return Mission(id: row.id, title: row.title, history: [ask], column: column)
        }.enumerated().sorted { lhs, rhs in
            let left = order.firstIndex(of: log.rows.first { $0.id == lhs.element.id }?.state ?? .waiting) ?? 0
            let right = order.firstIndex(of: log.rows.first { $0.id == rhs.element.id }?.state ?? .waiting) ?? 0
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
        return MissionBoard(missions: missions, settings: settings, source: source, now: now, updatedAt: log.latestUpdate)
    }

    /// The work log is the one source. The older asks files are read only when it is missing.
    func read(settings: MissionSettings, now: Date = Date()) -> MissionBoard {
        let workLog = home.appendingPathComponent(".claude/pulsar/work-log.json")
        switch WorkLogStore.read(workLog) {
        case .good(let log): return Self.board(log, settings: settings, source: workLog.path, now: now)
        case .bad(let message): return MissionBoard(settings: settings, source: workLog.path, error: message, now: now)
        case .missing: break
        }
        let json = home.appendingPathComponent(".claude/pulsar/asks.json")
        let configured = settings.asksLog.hasPrefix("~/")
            ? home.appendingPathComponent(String(settings.asksLog.dropFirst(2)))
            : URL(fileURLWithPath: settings.asksLog)
        let candidates = [json, configured, home.appendingPathComponent(".claude/handovers/asks-log.md")]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return MissionBoard(settings: settings, now: now)
        }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
        do {
            let data = try Data(contentsOf: url)
            let asks = try url == json ? MissionParser.json(data, fallbackDate: modified)
                : MissionParser.markdown(String(decoding: data, as: UTF8.self), fallbackDate: modified)
            return MissionBoard(missions: MissionEngine.group(asks), settings: settings, source: url.path, now: now,
                updatedAt: asks.map(\.updatedAt).max() ?? modified)
        } catch {
            return MissionBoard(settings: settings, source: url.path, error: error.localizedDescription, now: now)
        }
    }
}

enum MissionEngine {
    private static let stopWords: Set<String> = ["a", "an", "the", "to", "of", "for", "and", "in", "on", "with", "please", "can", "you", "we", "i", "my", "our", "your", "this", "that"]
    static func significant(_ text: String) -> [String] {
        MissionParser.clean(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) }
    }
    static func topic(_ text: String) -> String {
        let clean = MissionParser.clean(text)
        let cuts = [":", " — ", " -> "].compactMap { clean.range(of: $0)?.lowerBound }
        if let cut = cuts.min(), cut > clean.startIndex { return String(clean[..<cut]).trimmingCharacters(in: .whitespaces) }
        let words = clean.split(separator: " ")
        var count = 0, end = 0
        for (index, word) in words.enumerated() {
            if !significant(String(word)).isEmpty { count += 1 }
            end = index + 1
            if count == 5 { break }
        }
        return words.prefix(end).joined(separator: " ")
    }
    static func excludedText(_ text: String) -> Bool {
        let value = MissionParser.clean(text).lowercased()
        return value.range(of: #"\b(scheduled[ -]task|scheduled[ -]run|fixture|test[ -]row|test[ -]session|retired[ -]seat)\b"#, options: .regularExpression) != nil
            || ["pulsar", "orchestrator", "command centre", "command center"].contains(significant(value).joined(separator: " "))
    }
    static func group(_ asks: [MissionAsk]) -> [Mission] {
        var groups: [[MissionAsk]] = []
        // A row owned by a seat (e.g. the Orchestrator) is still the user's work; only rows that ARE
        // scheduled runs, fixtures or retired seats are left out.
        for ask in asks where !ask.excluded && !excludedText(ask.title) {
            let phrase = topic(ask.title), words = Set(significant(phrase))
            let matches = groups.indices.filter { index in
                groups[index].contains { row in
                    if ask.mission != nil || row.mission != nil { return ask.mission == row.mission }
                    let other = Set(significant(topic(row.title)))
                    let sameOwner = (ask.ownerID != nil && ask.ownerID == row.ownerID)
                        || (ask.ownerTitle?.isEmpty == false && ask.ownerTitle == row.ownerTitle)
                    let overlap = Double(words.intersection(other).count) / Double(max(1, max(words.count, other.count)))
                    return (!words.isEmpty && significant(phrase) == significant(topic(row.title)))
                        || (sameOwner && overlap >= 0.6)
                }
            }
            if let first = matches.first {
                groups[first].append(ask)
                for index in matches.dropFirst().reversed() { groups[first] += groups.remove(at: index) }
            } else { groups.append([ask]) }
        }
        return groups.map { rows in
            let ordered = rows.enumerated().sorted { $0.element.updatedAt == $1.element.updatedAt ? $0.offset < $1.offset : $0.element.updatedAt < $1.element.updatedAt }.map(\.element)
            let titles = rows.map { topic($0.title) }
            let title = titles.min { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }!
            let identity = rows.min { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }!.id
            return Mission(id: rows.compactMap(\.mission).first ?? "mission:" + identity, title: title, history: ordered, column: .prioritised)
        }
    }
    static func waiting(_ text: String) -> Bool {
        let value = text.lowercased()
        return ["your call", "your yes", "needs your test", "waiting on you", "waiting for you"].contains { value.contains($0) }
            || value.range(of: #"\bapprove\b"#, options: .regularExpression) != nil
            || value.range(of: #"waiting on (?!a slot\b|slot\b|an agent\b|agent\b|session\b|build\b|ci\b)\S+"#, options: .regularExpression) != nil
    }
    static func reconcile(_ source: MissionBoard, live: LiveSessionsSnapshot, excludedIDs: Set<String> = [], now: Date = Date()) -> MissionBoard {
        func alias(_ id: String) -> String { id.hasPrefix("local_") ? String(id.dropFirst(6)) : id }
        let excluded = Set(excludedIDs.map(alias)).union(live.sessions.filter(\.isExcluded).flatMap { [$0.id, $0.cliSessionId].compactMap { $0 }.map(alias) })
        let excludedTitles = Set(live.sessions.filter(\.isExcluded).map { MissionParser.clean($0.title).lowercased() }.filter { !$0.isEmpty })
        var result = source
        result.now = now
        var linkedSource = source.missions
        for row in live.sessions where row.mission != nil && row.isLive(at: now) {
            let missionID = row.mission!
            if !linkedSource.contains(where: { $0.id == missionID || $0.history.contains { $0.id == missionID } }) {
                let ask = MissionAsk(id: missionID, title: row.title, createdAt: row.startedAt,
                    updatedAt: row.lastActivityAt, status: "Active", sessions: [row.id])
                linkedSource.append(Mission(id: missionID, title: row.title, history: [ask], column: .active))
            }
        }
        // Loop invariants, computed once per reconcile rather than once per mission.
        // Rows owned by a seat (the Orchestrator, a retired seat) are the user's work and stay.
        // Rows owned by a scheduled run (an excluded session that is not a seat) are routine
        // output and leave.
        let seats = Set(excludedIDs.map(alias))
        let routine = live.sessions.filter { $0.isExcluded && !([$0.id, $0.cliSessionId].compactMap { $0 }.map(alias).contains { seats.contains($0) }) }
        let routineIDs = Set(routine.flatMap { [$0.id, $0.cliSessionId].compactMap { $0 }.map(alias) })
        let routineTitles = Set(routine.map { MissionParser.clean($0.title).lowercased() }.filter { !$0.isEmpty })
        var cleanTitles: [String: String] = [:]
        for row in live.sessions { cleanTitles[row.id] = MissionParser.clean(row.title).lowercased() }
        let candidateOwners = live.sessions.filter { !$0.isExcluded && !([$0.id, $0.cliSessionId].compactMap { $0 }.map(alias).contains { seats.contains($0) }) }
        // Non-seat children by parent, built once: the descendant walk below was O(n²) per mission.
        var childrenByParent: [String: [String]] = [:]
        for child in live.sessions where !([child.id, child.cliSessionId].compactMap { $0 }.map(alias).contains { seats.contains($0) }) {
            if let parent = child.parentId { childrenByParent[parent, default: []].append(child.id) }
        }
        result.missions = linkedSource.compactMap { value in
            var mission = value
            // Re-filter individual rows before regrouping on the next source refresh.
            _ = excluded; _ = excludedTitles
            mission.history = mission.history.filter { row in
                let refs = [row.ownerID].compactMap { $0 } + row.sessions
                let titleRoutine = row.ownerTitle.map { routineTitles.contains(MissionParser.clean($0).lowercased()) } ?? false
                return !titleRoutine && !refs.contains { routineIDs.contains(alias($0)) }
            }
            guard !mission.history.isEmpty else { return nil }
            let ids = Set(mission.sessionIDs.map(alias))
            let titles = Set(mission.history.compactMap(\.ownerTitle).map { MissionParser.clean($0).lowercased() })
            // A seat (the Orchestrator) owns many asks as their router, not as the worker, so it and
            // its sub-agents never become a mission's faces by ownership; only explicit session links
            // and non-seat owners do. Cards show agents that are live now, never earlier ones.
            let owners = candidateOwners.filter { row in
                (row.mission == mission.id || mission.history.contains { $0.id == row.mission }) || ids.contains(alias(row.id)) || row.cliSessionId.map { ids.contains(alias($0)) } == true
                    || titles.contains(cleanTitles[row.id] ?? MissionParser.clean(row.title).lowercased())
            }
            var linkedIDs = Set(owners.map(\.id))
            // Follow descendants as well as the owner, including nested sub-agents.
            var frontier = Array(linkedIDs)
            while let parent = frontier.popLast() {
                for child in childrenByParent[parent] ?? [] where linkedIDs.insert(child).inserted { frontier.append(child) }
            }
            mission.liveSessions = live.sessions.filter { linkedIDs.contains($0.id) && $0.isLive(at: now) }.sorted { $0.id < $1.id }
            mission.accountNames = Set(live.sessions.filter { linkedIDs.contains($0.id) }.map(\.accountLabel)).sorted()
            let latest = mission.latest
            // Work-log rows carry the Orchestrator's state; free-text rules below are for older asks files.
            if let column = latest.column {
                mission.column = column
                mission.waitingOn = column == .waiting ? latest.question : nil
                return mission
            }
            let status = latest.status.lowercased(), line = latest.statusLine.lowercased(), section = latest.section.lowercased()
            let state = status + " " + line + " " + section
            func isDone(_ row: MissionAsk) -> Bool {
                [row.status, row.statusLine, row.section].map { $0.lowercased() }
                    .contains { value in ["done", "merged", "shipped", "landed"].contains { value.hasPrefix($0) } }
            }
            // Any still-open row that waits on the user puts the whole mission in Waiting on you,
            // and that row becomes the card's line, even when a later row is merely queued.
            let waitingRow = mission.history.last { row in
                row.question != nil || (!isDone(row) && waiting(row.status + " " + row.statusLine + " " + row.section))
            }
            mission.waitingOn = waitingRow.map { $0.question ?? $0.status }
            if waitingRow != nil { mission.column = .waiting }
            else if [status, line, section].contains(where: { value in ["done", "merged", "shipped", "landed"].contains { value.hasPrefix($0) } }) { mission.column = .done }
            else if !mission.liveSessions.isEmpty { mission.column = .active }
            else if now.timeIntervalSince(latest.updatedAt) >= source.settings.parkedDays * 86400
                || ["decided against", "deferred", "parked"].contains(where: { state.contains($0) }) { mission.column = .parked }
            else if ["in progress", "in build", "running"].contains(where: { state.contains($0) })
                || mission.history.contains(where: { !isDone($0) && $0.status.lowercased().hasPrefix("active") }) { mission.column = .active }
            else { mission.column = .prioritised }
            return mission
        }.sorted(by: ordered)
        return result
    }

    static func ordered(_ lhs: Mission, _ rhs: Mission) -> Bool {
        // Waiting on you first, then active, prioritised, done and parked.
        let rank = MissionColumn.allCases
        if lhs.column != rhs.column, let left = rank.firstIndex(of: lhs.column), let right = rank.firstIndex(of: rhs.column) { return left < right }
        if lhs.column == .prioritised && rhs.column == .prioritised && lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        if lhs.latest.updatedAt != rhs.latest.updatedAt { return lhs.latest.updatedAt > rhs.latest.updatedAt }
        return lhs.id < rhs.id
    }
}
