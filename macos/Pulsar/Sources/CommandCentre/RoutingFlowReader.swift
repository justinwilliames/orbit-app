import Foundation

struct SessionSource: Hashable, Sendable {
    let id: String
    var title: String?
    var section: String?
    var sectionEmoji: String? = nil
    var sectionColor: String? = nil
    var isRetired = false
    var account: String? = nil
    var isHeadless = false
    var isRunning = false
    var isArchived = false
    var isTucked = false
    var isSuperseded = false
    var isContainer = false
    var isScheduled = false
    var lastActivityAt: Date? = nil
    var status: String? = nil

    var activity: LiveSession.Activity {
        if status == "Waiting on you" || status == "Waiting" { return .waiting }
        if status == "Done" { return .done }
        return isRunning && lastActivityAt.map { Date().timeIntervalSince($0) < 90 } == true ? .working : .idle
    }
    static func ordered(_ lhs: SessionSource, _ rhs: SessionSource) -> Bool {
        if lhs.activityRank != rhs.activityRank { return lhs.activityRank < rhs.activityRank }
        if lhs.lastActivityAt != rhs.lastActivityAt { return (lhs.lastActivityAt ?? .distantPast) > (rhs.lastActivityAt ?? .distantPast) }
        return lhs.id < rhs.id
    }
    var activityRank: Int {
        if status == "Waiting on you" || status == "Waiting" { return 0 }
        return isRunning && lastActivityAt.map { Date().timeIntervalSince($0) < 90 } == true ? 1 : 2
    }
    var parentID: String? = nil
    var droneCategory: String? = nil

    func isActive(now: Date = Date()) -> Bool {
        ActiveSessionRule.isActive(lastActivity: lastActivityAt, running: isRunning, now: now)
    }

    /// A session needs only a title to be shown; its status line falls back to its activity.
    var isReadable: Bool {
        title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    var excludedFromFlow: Bool { isArchived || isScheduled || isContainer }

    var label: String {
        if id.contains("/agent-") { return DroneRegistry.speaker(for: droneCategory ?? DroneRegistry.assignedCategory(id: id)).name }
        return title.map(SessionTitle.plain) ?? "source unknown"
    }
    var openRef: String {
        let ref = id.contains("/agent-") ? (parentID ?? id) : id
        return ref.hasPrefix("local_") ? String(ref.dropFirst(6)) : ref
    }
}

struct RoutingHop: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable { case out, incoming, start }
    var id: String
    let timestamp: Date
    let kind: Kind
    var partyID: String?
    var name: String?
    let summary: String
    var droneID: String? = nil
    var droneCategory: String? = nil
}

struct RoutingFlowSnapshot: Equatable, Sendable {
    var seat: SessionSource?
    var team: SessionSource?
    var sources: [String: SessionSource] = [:]
    var hops: [RoutingHop] = []
    var reason: String?

    static let fixedNodes = ["Orchestrator", "Command Centre"]

    var targets: [SessionSource] {
        return sources.values.filter {
            !$0.excludedFromFlow && $0.isReadable && $0.id != seat?.id && $0.id != team?.id
                && $0.isActive()
        }.sorted(by: SessionSource.ordered)
    }
    var countLabel: String {
        let active = sources.values.filter { !$0.excludedFromFlow && $0.isActive() }
        return CountLabel.work(sessions: active.filter { $0.parentID == nil }.count, agents: active.filter { $0.parentID != nil }.count)
    }

    /// Live registered work is also evidence of an active session, even before
    /// the desktop session record's next activity update.
    func includingDrones(_ metadata: AgentMapSnapshot) -> RoutingFlowSnapshot {
        var result = self
        for id in Set(metadata.drones.compactMap(\.sessionID)) {
            // Registration can mark a known readable record running, never invent a card.
            guard result.sources[id]?.isReadable == true else { continue }
            result.sources[id]?.isRunning = true
        }
        return result
    }

    var status: String { plural(targets.count, "active", "active") }

    mutating func activeOnly(now: Date = Date()) {
        hops = hops.filter {
            let age = now.timeIntervalSince($0.timestamp)
            guard let id = $0.partyID, let source = sources[id] else { return false }
            return age >= 0 && age < 600 && !source.excludedFromFlow && source.isReadable && source.isActive(now: now)
        }
    }
}

/// The retained flow polls from launch, including while hidden. Disk IO and JSON parsing stay on
/// this actor, away from the main actor. No message bodies survive a read.
actor RoutingFlowReader {
    static let shared = RoutingFlowReader()

    struct Record: Sendable, Equatable {
        let id: String
        let title: String
        let cliIDs: [String]
        let names: [String]
        let scope: String
        let parent: String?
        let isRunning: Bool
        let lastActivityAt: Date?
        let status: String?
        let isArchived: Bool
        let routine: String?
        let startedAt: Date?
        let droneCategory: String?
        var isContainer = false
        var needsUser = false
        var awaitingPerson = false
        var containerReferences: [String] = []
        var remoteControl = false
        var bridgeSessionId: String? = nil
    }
    /// IDs always win over names. A name is evidence only when it identifies
    /// exactly one desktop session; duplicate titles must never merge sessions.
    private struct Resolver {
        let ids: Set<String>
        private var cliIDs: [String: Set<String>] = [:]
        private var names: [String: Set<String>] = [:]
        private var normalizedNames: [String: Set<String>] = [:]
        private var shortNames: [String: Set<String>] = [:]

        private static func words(_ value: String) -> [String] {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        }

        init(byID: [String: Record]) {
            ids = Set(byID.keys)
            for record in byID.values {
                for cli in record.cliIDs { cliIDs[cli, default: []].insert(record.id) }
                for name in record.names {
                    names[name, default: []].insert(record.id)
                    let words = Self.words(name)
                    guard !words.isEmpty else { continue }
                    normalizedNames[words.joined(separator: " "), default: []].insert(record.id)
                    // Short names are whole-word title prefixes, never arbitrary
                    // substring matches. Build indexes once per metadata read.
                    for count in 1..<words.count {
                        shortNames[words.prefix(count).joined(separator: " "), default: []].insert(record.id)
                    }
                }
            }
        }

        func resolve(_ values: [String]) -> String? {
            let values = values.filter { !$0.isEmpty }
            for value in values where ids.contains(value) { return value }
            for value in values where !value.hasPrefix("local_") {
                if ids.contains("local_" + value) { return "local_" + value }
            }
            // A missing desktop id is never a title or prefix query.
            if values.contains(where: { $0.hasPrefix("local_") }) { return nil }
            let normalized = values.map { Self.words($0).joined(separator: " ") }.filter { !$0.isEmpty }
            for (index, candidates) in [(cliIDs, values), (names, values),
                                        (normalizedNames, normalized), (shortNames, normalized)] {
                var ambiguous = false
                for candidate in candidates {
                    guard let matches = index[candidate] else { continue }
                    if matches.count == 1 { return matches.first }
                    ambiguous = true
                }
                // Do not turn an ambiguous exact name into a weaker prefix guess.
                if ambiguous { return nil }
            }
            return nil
        }
    }

    private struct CachedRecord {
        let modified: Date
        let size: UInt64
        /// nil: valid JSON kept beside the records (schedules, task lists), not a session.
        let record: Record?
    }

    private let home: URL
    private let minimumPollInterval: TimeInterval
    private var lastRead: Date?
    private var lastSnapshot = RoutingFlowSnapshot()
    private var records: BoundedCache<String, CachedRecord>
    private var recordCursor: UInt64 = 0
    private var recordRows: [Record] = []
    private var recordRowsError: String?
    private var desktopRows: [Record] = []
    private var recordsVersion: UInt64 = 0
    private var desktopVersion: UInt64? = nil
    private var nextRecordExpiry = Date.distantFuture
    private(set) var recordFileChecks = 0
    private let transcriptIndex: SessionFileIndex
    private let recordIndex: SessionFileIndex
    nonisolated let recency: SessionRecency
    private let reads = SessionReads()
    /// Files parsed by the last desktopRecords() and the last read().
    private(set) var lastRecordReads = SessionReads.Count()
    private(set) var lastFlowReads = SessionReads.Count()
    var recordPeeks: Int { recordIndex.peeks }
    private var flowWindow: UInt64 = 0
    private var recordWindow: UInt64 = 0
    /// Both indexes, transcripts first: a transcript can wake a record and a record can
    /// exempt a transcript. The result changes when the window's membership does.
    func windowVersion() -> UInt64 {
        _ = transcriptIndex.files(cliIDs: [])
        let version = recordIndex.windowVersion()
        _ = transcriptIndex.files(cliIDs: [])
        return version
    }
    var nextAgeOut: Date? { recordIndex.ageOut }
    private struct Cursor {
        var transcript: URL?
        var fileIdentity: UInt64?
        var offset: UInt64 = 0
        var anchorHash: UInt64?
        var hops: [RoutingHop] = []
        var seen = Set<String>()
        var starts: [String: Int] = [:]
        var pendingSends: [String: RoutingHop] = [:]
    }
    private var cursors: [String: Cursor] = [:]
    private var transcript: URL?
    private var seatID: String?
    private var fileIdentity: UInt64?
    private var offset: UInt64 = 0
    private var anchorHash: UInt64?
    private var hops: [RoutingHop] = []
    private var seen = Set<String>()
    private var starts: [String: Int] = [:]
    private var pendingSends: [String: RoutingHop] = [:]
    private let dates = ISO8601DateFormatter()
    private let fractionalDates: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, minimumPollInterval: TimeInterval = 3, recordCacheCapacity: Int = 8192, recency: SessionRecency? = nil) {
        self.home = home
        self.records = BoundedCache(capacity: recordCacheCapacity)
        self.minimumPollInterval = minimumPollInterval
        let standard = home.resolvingSymlinksInPath() == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let recency = standard ? SessionRecency.standard : recency ?? SessionRecency(home: home)
        self.recency = recency
        transcriptIndex = standard ? .projects : SessionFileIndex(root: home.appendingPathComponent(".claude/projects"), kind: .transcripts, recency: recency)
        recordIndex = standard ? .desktop : SessionFileIndex(root: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"), kind: .desktop, recency: recency)
    }

    func containerSessionIDs(records supplied: [Record]? = nil) -> Set<String> {
        let records = supplied ?? desktopRecords()
        let app = home.appendingPathComponent("Library/Application Support/Claude")
        let prefs = (json(app.appendingPathComponent("claude_desktop_config.json"))?["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any] ?? [:]
        let scopes = prefs["dframe-group-scopes"] as? [String: Any] ?? [:]
        var ids = Set<String>()
        func add(_ raw: String) {
            let id = raw.hasPrefix("code:") ? String(raw.dropFirst(5)) : raw
            ids.insert(id)
            ids.insert(id.hasPrefix("local_") ? String(id.dropFirst(6)) : "local_" + id)
        }
        for case let slot as [String: Any] in scopes.values {
            let assignments = slot["assignments"] as? [String: String] ?? [:]
            let groupIDs = Set((slot["groups"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
            func group(for id: String) -> String? { assignments["code:" + id] ?? assignments[id] }
            // Desktop versions without explicit host fields encode an area's seat as
            // the root of same-section spawn chains. Membership alone never hides work.
            for record in records {
                guard let gid = group(for: record.id), groupIDs.contains(gid) else { continue }
                for host in record.containerReferences where host != record.id && group(for: host) == gid { add(host) }
            }
            for group in slot["groups"] as? [[String: Any]] ?? [] {
                for key in ["sessionId", "sessionID", "codeSessionId", "areaSessionId", "containerSessionId", "hostSessionId", "seatSessionId"] {
                    if let id = group[key] as? String { add(id) }
                }
                if let id = group["id"] as? String {
                    if id.hasPrefix("local_") || id.hasPrefix("code:") { add(id) }
                    // Some desktop versions key the area's seat assignment by group ID.
                    if let seat = assignments[id], seat.hasPrefix("code:") || seat.hasPrefix("local_") { add(seat) }
                }
            }
        }
        return ids
    }

    private var resolvedRecords: [String: Record] = [:]
    private var cachedResolver: Resolver?
    private var sourceCache: [String: (record: Record, source: SessionSource)] = [:]
    private var sourceMetadataStamp: [Date?] = []
    private var lastLiveInput: LiveSessionsSnapshot?
    private var flowChangedPaths: Set<String>?
    private var flowTranscriptCursor: UInt64 = 0
    private var flowRecordCursor: UInt64 = 0
    private var lastFlowCheck = Date.distantPast
    private var flowMetadataStamp: [Date?] = []

    func read(live: LiveSessionsSnapshot? = nil) -> RoutingFlowSnapshot { autoreleasepool { readOnPool(live: live) } }

    private func readOnPool(live: LiveSessionsSnapshot?) -> RoutingFlowSnapshot {
        guard !Task.isCancelled else { return lastSnapshot }
        // Shared across tab lifetimes: rapid tab/window changes cannot increase
        // the disk polling rate or throw away the incremental transcript cursor.
        if let lastRead, Date().timeIntervalSince(lastRead) < minimumPollInterval { return lastSnapshot }
        lastRead = Date()
        if let live {
            recency.setRunning(Set(live.sessions.filter(\.isRunning).flatMap { [$0.id, $0.cliSessionId].compactMap { $0 } }), from: "flow")
            let window = windowVersion()
            let transcripts = transcriptIndex.changes(since: flowTranscriptCursor)
            let desktop = recordIndex.changes(since: flowRecordCursor)
            flowTranscriptCursor = transcripts.cursor; flowRecordCursor = desktop.cursor
            flowChangedPaths = transcripts.paths
            let stamp = [".claude/command-centre.json", "Library/Application Support/Claude/claude_desktop_config.json", "Library/Application Support/Pulsar/cleared.json"].map {
                (try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent($0).path))?[.modificationDate] as? Date
            }
            if lastLiveInput == live, window == flowWindow, transcripts.paths?.isEmpty == true, desktop.paths?.isEmpty == true,
               stamp == flowMetadataStamp, Date().timeIntervalSince(lastFlowCheck) < 60 { return lastSnapshot }
            flowMetadataStamp = stamp; lastLiveInput = live; lastFlowCheck = Date(); flowWindow = window
        }
        lastSnapshot = build(live: live)
        lastFlowReads = reads.drain()
        return lastSnapshot
    }

    private func build(live: LiveSessionsSnapshot?) -> RoutingFlowSnapshot {
        guard !Task.isCancelled else { return RoutingFlowSnapshot() }
        let config = json(home.appendingPathComponent(".claude/command-centre.json")) ?? [:]
        guard let seat = config["commandCentreSessionId"] as? String, !seat.isEmpty else {
            reset(); cursors = [:]; seatID = nil
            return RoutingFlowSnapshot(reason: "No Command Centre seat set")
        }
        if seatID != seat { reset(); cursors = [:]; seatID = seat }
        let app = home.appendingPathComponent("Library/Application Support/Claude")
        let all = sessionRecords(in: app.appendingPathComponent("claude-code-sessions"), trustWarmEvents: live != nil)
        guard !Task.isCancelled else { return RoutingFlowSnapshot() }
        let prefs = (json(app.appendingPathComponent("claude_desktop_config.json"))?["preferences"]
            as? [String: Any])?["epitaxyPrefs"] as? [String: Any] ?? [:]
        let scopes = prefs["dframe-group-scopes"] as? [String: Any] ?? [:]
        // Session sync keeps a copy of each record in every account folder. Keep the copy with
        // the newest activity, so a stale or older copy never hides a session that is working.
        var byID: [String: Record] = [:]
        for record in all {
            if let kept = byID[record.id],
               (kept.lastActivityAt ?? .distantPast) >= (record.lastActivityAt ?? .distantPast) { continue }
            byID[record.id] = record
        }
        let containerIDs = containerSessionIDs(records: all)
        let resolver: Resolver
        if live != nil, resolvedRecords == byID, let cachedResolver { resolver = cachedResolver }
        else {
            resolver = Resolver(byID: byID)
            if live != nil { resolvedRecords = byID; cachedResolver = resolver }
        }
        if live == nil || sourceMetadataStamp != flowMetadataStamp { sourceCache.removeAll(); sourceMetadataStamp = flowMetadataStamp }
        func section(_ record: Record) -> (label: String?, emoji: String?, color: String?) {
            let slot = scopes[record.scope] as? [String: Any] ?? [:]
            let assignments = slot["assignments"] as? [String: String] ?? [:]
            let groups = slot["groups"] as? [[String: Any]] ?? []
            var current: Record? = record
            var visited = Set<String>()
            while let r = current, visited.insert(r.id).inserted {
                if let gid = assignments["code:" + r.id] ?? assignments[r.id],
                   let group = groups.first(where: { $0["id"] as? String == gid }) {
                    let name = group["name"] as? String ?? "Section"
                    let emoji = group["emoji"] as? String ?? ""
                    let label = emoji.isEmpty || name.hasPrefix(emoji) ? name : "\(emoji) \(name)"
                    // Some sidebar groups store their emoji in the name itself.
                    let prefix = name.first.map(String.init)
                    let nameEmoji = prefix.flatMap { first in
                        first.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }
                            ? first : nil
                    }
                    return (label, emoji.isEmpty ? nameEmoji : emoji, group["color"] as? String)
                }
                current = r.parent.flatMap { resolver.resolve([$0]) }.flatMap { byID[$0] }
            }
            return (nil, nil, nil)
        }
        let retired = Set((config["retiredSessionIds"] as? [String] ?? []).map {
            resolver.resolve([$0]) ?? $0
        })
        let cleared = (try? TuckAway.load(from: home.appendingPathComponent("Library/Application Support/Pulsar/cleared.json"))) ?? [:]
        let routeIDs = Set([config["commandCentreSessionId"] as? String, config["chiefOfStaffSessionId"] as? String]
            .compactMap { $0 }.compactMap { resolver.resolve([$0]) })
        let candidates = live == nil ? byID.values.filter { !$0.isArchived } : routeIDs.compactMap { byID[$0] }
        let transcriptFiles = transcriptFiles(cliIDs: Set(candidates.flatMap(\.cliIDs)))
        let liveByID = live.map { Dictionary(uniqueKeysWithValues: $0.sessions.map { ($0.id, $0) }) }
        var sources: [String: SessionSource] = [:]
        for record in byID.values.sorted(by: { $0.id < $1.id }) {
            guard !record.title.isEmpty else { continue }
            let title = record.title
            // The CLI transcript is the live signal: desktop records often lag by hours and
            // many carry no status or running flag at all.
            let transcriptActivity = liveByID != nil ? liveByID?[record.id]?.lastActivityAt : record.cliIDs.compactMap { cli in
                transcriptFiles[cli].flatMap { RecentTranscripts.lastActivity(in: $0, reads: reads) }
            }.max()
            let activity = [record.lastActivityAt, transcriptActivity].compactMap { $0 }.max()
            let recent = activity.map { Date().timeIntervalSince($0) < 600 } ?? false
            let status = record.status ?? (record.isRunning || recent ? "Working" : "Idle")
            if live != nil, let hit = sourceCache[record.id], hit.record == record {
                var source = hit.source
                source.lastActivityAt = activity; source.status = status
                sources[record.id] = source
                continue
            }
            let group = section(record)
            sources[record.id] = SessionSource(id: record.id, title: title, section: group.label,
                                              sectionEmoji: group.emoji, sectionColor: group.color, isRetired: retired.contains(record.id),
                                              isRunning: record.isRunning, isArchived: record.isArchived,
                                              isTucked: cleared[record.id]?.tucked == true || cleared.values.contains {
                                                  $0.tucked && $0.scheduledTaskId != nil && $0.scheduledTaskId == record.routine
                                              },
                                              isContainer: record.isContainer || containerIDs.contains(record.id) || record.cliIDs.contains { containerIDs.contains($0) },
                                              isScheduled: record.routine != nil, lastActivityAt: activity, status: status, parentID: record.parent,
                                              droneCategory: DroneRegistry.assignedCategory(id: record.id, title: title, explicit: record.droneCategory))
            if live != nil { sourceCache[record.id] = (record, sources[record.id]!) }
        }
        sourceCache = sourceCache.filter { byID[$0.key] != nil }
        func source(_ raw: String) -> SessionSource {
            let id = resolver.resolve([raw]) ?? raw
            return sources[id] ?? SessionSource(id: id, title: nil, section: nil, isRetired: retired.contains(id), isTucked: cleared[id]?.tucked == true)
        }
        var snapshot = RoutingFlowSnapshot(
            seat: source(seat),
            team: (config["chiefOfStaffSessionId"] as? String).map { source($0) }, sources: sources)
        snapshot.seat?.account = try? ClaudeAccounts(home: home).orchestrator().name
        // Independent incremental cursors for both command transcripts. A missing
        // Orchestrator transcript must not discard valid Command Centre traffic.
        let commandIDs = Set([snapshot.seat?.id, snapshot.team?.id].compactMap { $0 })
        var combined: [RoutingHop] = []
        var found = false
        for id in commandIDs.sorted() {
            guard let record = byID[id] else { continue }
            // A desktop session can roll to a new CLI transcript; retain each cursor.
            for cli in Set(record.cliIDs).sorted() {
                let key = id + ":" + cli
                load(cursors[key] ?? Cursor())
                guard let url = transcriptFiles[cli] else { continue }
                do {
                    if live == nil || cursors[key] == nil || flowChangedPaths.map({ $0.contains(url.path) }) != false {
                        try appendTranscript(url)
                    }
                    found = true
                    cursors[key] = cursor()
                    combined += hops.map { raw in
                        var hop = raw
                        hop.id = key + ":" + raw.id
                        // A SendMessage back to either command seat is a report
                        // from this transcript's owner, rather than an outbound route.
                        if hop.kind == .out,
                           let party = resolver.resolve([hop.partyID ?? ""]), commandIDs.contains(party) {
                            hop = RoutingHop(id: hop.id, timestamp: hop.timestamp, kind: .incoming,
                                             partyID: id, name: record.title, summary: hop.summary)
                        }
                        return hop
                    }
                } catch { cursors.removeValue(forKey: key) }
            }
        }
        if !found { snapshot.reason = "Transcript not found" }
        snapshot.hops = combined.compactMap { hop -> RoutingHop? in
            var hop = hop
            // An explicit id must resolve on its own; a display name cannot rescue
            // a missing/deleted id or silently route to a similarly named session.
            guard let id = resolver.resolve([hop.partyID ?? hop.name ?? ""]),
                  snapshot.sources[id]?.isReadable == true else { return nil }
            hop.partyID = id
            return hop
        }.sorted {
            $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp
        }
        let validCursors = Set(commandIDs.flatMap { id in (byID[id]?.cliIDs ?? []).map { id + ":" + $0 } })
        cursors = cursors.filter { validCursors.contains($0.key) }
        if cursors.count > 32 { cursors = Dictionary(uniqueKeysWithValues: cursors.sorted { $0.key < $1.key }.prefix(32).map { ($0.key, $0.value) }) }
        snapshot.activeOnly()
        return snapshot
    }

    private func json(_ url: URL) -> [String: Any]? {
        autoreleasepool {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// Desktop records may live under nested scopes and worktrees. Index every
    /// readable session file by its exact sessionId, never by a path/title guess.
    private(set) var liveReadError: String?
    private func unreadable(_ url: URL) {
        unreadablePaths.insert(url.path)
        if let record = records[url.path]?.record { lastGood[url.path] = record }
        if loggedUnreadable.insert(url.lastPathComponent).inserted { NSLog("[SessionReader] unreadable %@", url.lastPathComponent) }
    }
    private var loggedUnreadable = Set<String>()
    /// Files to read again soon, and the last good row each one had.
    private(set) var unreadablePaths = Set<String>()
    private var lastGood: [String: Record] = [:]
    var hasUnreadable: Bool { !unreadablePaths.isEmpty }
    private func sessionRecords(in root: URL, trustWarmEvents: Bool = false) -> [Record] {
        liveReadError = nil
        var result: [Record] = []
        var paths = Set<String>()
        var expiredPaths = Set<String>()
        let fm = FileManager.default
        let window = windowVersion()
        let urls = recordIndex.files(newestCopies: true)
        // Unchanged records skip the stat: the index's file events say which paths changed.
        // Without a reliable live watcher every record is revalidated.
        let (touched, cursor) = recordIndex.changes(since: recordCursor)
        recordCursor = cursor
        let trustEvents = touched != nil
        if trustWarmEvents, trustEvents, touched?.isEmpty == true, window == recordWindow, Date() < nextRecordExpiry, recordRowsError == nil, unreadablePaths.isEmpty {
            liveReadError = recordRowsError
            return recordRows
        }
        recordWindow = window
        nextRecordExpiry = .distantFuture
        unreadablePaths.removeAll(keepingCapacity: true)
        for url in urls {
            guard !Task.isCancelled else { return result }
            paths.insert(url.path)
            if let hit = records[url.path], let record = hit.record, record.isArchived {
                let expiry = (record.lastActivityAt ?? hit.modified).addingTimeInterval(7 * 86400)
                if expiry > Date() { nextRecordExpiry = min(nextRecordExpiry, expiry) }
            }
            // A supplied LiveSessions value has already observed the filesystem event. Other
            // callers still revalidate warm records so immediate manual reads remain synchronous.
            if trustEvents, let touched, !touched.contains(url.path), let hit = records[url.path],
               trustWarmEvents || Date().timeIntervalSince(hit.modified) > 600 {
                if let record = hit.record {
                    if record.isArchived && !recordIndex.isException(url.path) && Date().timeIntervalSince(record.lastActivityAt ?? hit.modified) > 7 * 86400 {
                        records[url.path] = nil; expiredPaths.insert(url.path)
                    } else { result.append(record) }
                }
                continue
            }
            recordFileChecks += 1
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let modified = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value else {
                liveReadError = "Session reader failed. Showing stale data."; continue
            }
            if let hit = records[url.path], hit.modified == modified, hit.size == size {
                if let record = hit.record {
                    if record.isArchived && !recordIndex.isException(url.path) && Date().timeIntervalSince(record.lastActivityAt ?? modified) > 7 * 86400 {
                        records[url.path] = nil; expiredPaths.insert(url.path)
                    } else { result.append(record) }
                }
                continue
            }
            reads.record(url.path)
            guard let raw = json(url) else {
                // Any other valid JSON kept here (a list, say) is not a session record.
                if !url.lastPathComponent.hasPrefix("local_"), let data = try? Data(contentsOf: url),
                   (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil {
                    records[url.path] = CachedRecord(modified: modified, size: size, record: nil)
                    continue
                }
                // Never cache a failed read: a half-written file can be completed at the
                // same size and time, so only another read can tell.
                unreadable(url)
                // One bad file costs its own row nothing it already had.
                if let last = lastGood[url.path] { result.append(last) }
                records[url.path] = nil
                continue
            }
            guard let id = raw["sessionId"] as? String, !id.isEmpty else {
                if url.lastPathComponent.hasPrefix("local_") { unreadable(url); if let last = lastGood[url.path] { result.append(last) }; records[url.path] = nil }
                else { records[url.path] = CachedRecord(modified: modified, size: size, record: nil) }
                continue
            }
            let summary = raw["postTurnSummary"] as? [String: Any] ?? [:]
            let category = summary["status_category"] as? String
            let detail = (summary["status_detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let running = raw["isRunning"] as? Bool
            let activity = (raw["lastActivityAt"] as? NSNumber)?.doubleValue
            let readableStatus = detail.flatMap { $0.isEmpty ? nil : $0 }
                ?? category.flatMap { $0.isEmpty ? nil : $0 }
                ?? running.map { $0 ? "Running" : "Idle" }
            let scope = url.pathComponents.dropFirst(root.pathComponents.count).prefix(2).joined(separator: "/")
            let record = Record(id: id,
                title: String(SessionTitle.plain(raw["title"] as? String ?? "").prefix(240)),
                cliIDs: [raw["cliSessionId"], raw["lastAssistantCliSessionId"]]
                    .compactMap { $0 as? String }.filter { !$0.isEmpty },
                names: [raw["title"], raw["name"], raw["shortName"]]
                    .compactMap { $0 as? String }.filter { !$0.isEmpty },
                scope: scope,
                parent: raw["lineageDetached"] as? Bool == true ? nil
                    : (raw["spawnedFrom"] as? [String: Any])?["sessionId"] as? String,
                isRunning: running ?? false,
                lastActivityAt: activity.map { Date(timeIntervalSince1970: $0 / 1000) },
                status: readableStatus,
                isArchived: raw["isArchived"] as? Bool ?? false,
                routine: ScheduledRun.routine(in: raw),
                startedAt: (raw["createdAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) },
                droneCategory: raw["agent"] as? String,
                isContainer: ["isGroup", "isArea", "isGroupHost", "isAreaHost", "isContainer", "isGroupSession", "isAreaSession", "isSectionHost"].contains { raw[$0] as? Bool == true },
                needsUser: ["needs_input", "review_ready", "needs_action", "waiting", "blocked"].contains(category ?? "") || raw["interruptedAwaitingPerson"] as? Bool == true,
                // Asked or blocked: a person is needed. "Waiting" and "ready to review" are summaries.
                awaitingPerson: raw["interruptedAwaitingPerson"] as? Bool == true || ["needs_input", "needs_action", "blocked"].contains(category ?? ""),
                containerReferences: [(raw["spawnedFrom"] as? [String: Any])?["sessionId"] as? String,
                    (raw["previousSpawnedFrom"] as? [String: Any])?["sessionId"] as? String,
                    (raw["startChain"] as? [String: Any])?["firstSessionId"] as? String].compactMap { $0 },
                remoteControl: raw["remoteControlUserEnabled"] as? Bool == true,
                bridgeSessionId: (raw["bridgeSessionIds"] as? [String])?.last)
            if record.isArchived {
                let expiry = (record.lastActivityAt ?? modified).addingTimeInterval(7 * 86400)
                if expiry > Date() { nextRecordExpiry = min(nextRecordExpiry, expiry) }
            }
            let expired = record.isArchived && !recordIndex.isException(url.path) && Date().timeIntervalSince(record.lastActivityAt ?? modified) > 7 * 86400
            if expired { expiredPaths.insert(url.path); records[url.path] = nil }
            else { records[url.path] = CachedRecord(modified: modified, size: size, record: record); result.append(record) }
        }
        recordIndex.forget(expiredPaths)
        records.retain(keys: paths.subtracting(expiredPaths))
        lastGood = lastGood.filter { unreadablePaths.contains($0.key) }
        // A fault in the reader itself, not one file: nothing at all could be read.
        if result.isEmpty && !unreadablePaths.isEmpty { liveReadError = "Session records unreadable. Showing last known work." }
        recordRowsError = liveReadError
        if recordRows != result { recordRows = result; recordsVersion &+= 1 }
        return recordRows
    }

    /// Shared cached desktop parser for the live session engine.
    func desktopRecords(trustEvents: Bool = false) -> [Record] { autoreleasepool { desktopRecordsOnPool(trustEvents: trustEvents) } }

    private func desktopRecordsOnPool(trustEvents: Bool) -> [Record] {
        let rows = sessionRecords(in: home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"), trustWarmEvents: trustEvents)
        lastRecordReads = reads.drain()
        if desktopVersion == recordsVersion { return desktopRows }
        var newest: [String: Record] = [:]
        for record in rows {
            if let kept = newest[record.id], (kept.lastActivityAt ?? .distantPast) >= (record.lastActivityAt ?? .distantPast) { continue }
            newest[record.id] = record
        }
        desktopRows = newest.values.sorted { $0.id < $1.id }
        desktopVersion = recordsVersion
        return desktopRows
    }

    /// The shared event-driven index is queried only for candidate CLI ids.
    /// `anyAge` is for a transcript the user asked to see.
    func transcriptURLs(cliIDs: Set<String>, anyAge: Bool = false) -> [URL] { transcriptIndex.files(cliIDs: cliIDs, anyAge: anyAge) }
    /// Transcript paths changed after `since` (nil: revalidate all). See SessionFileIndex.changes.
    func transcriptChanges(since: UInt64) -> (paths: Set<String>?, cursor: UInt64) { transcriptIndex.changes(since: since) }
    private var liveTranscriptRevision: UInt64 = 0
    func changedTranscriptURLs() -> [URL] {
        let (revision, urls) = transcriptIndex.changedURLs(since: liveTranscriptRevision)
        liveTranscriptRevision = revision
        return urls
    }

    func waitForFileEvents() async {
        await transcriptIndex.waitForFileEvents()
        await recordIndex.waitForFileEvents()
    }

    func filesChanged(_ paths: [String]) {
        transcriptIndex.changed(paths); recordIndex.changed(paths)
    }

    private func transcriptFiles(cliIDs: Set<String>) -> [String: URL] {
        var result: [String: URL] = [:]
        for url in transcriptIndex.files(cliIDs: cliIDs) where url.deletingLastPathComponent().lastPathComponent != "subagents" {
            result[url.deletingPathExtension().lastPathComponent] = url
        }
        return result
    }

    func releaseCaches() {
        records.removeAll(); cursors.removeAll(); lastLiveInput = nil
        recordRows = []; desktopRows = []; desktopVersion = nil
        recordRowsError = nil; recordCursor = 0; nextRecordExpiry = .distantFuture
        resolvedRecords = [:]; cachedResolver = nil; sourceCache = [:]; reset()
    }
    var cachedRecordCount: Int { records.count }

    private func cursor() -> Cursor {
        Cursor(transcript: transcript, fileIdentity: fileIdentity, offset: offset, anchorHash: anchorHash,
               hops: hops, seen: seen, starts: starts, pendingSends: pendingSends)
    }
    private func load(_ cursor: Cursor) {
        transcript = cursor.transcript; fileIdentity = cursor.fileIdentity; offset = cursor.offset
        anchorHash = cursor.anchorHash; hops = cursor.hops; seen = cursor.seen; starts = cursor.starts; pendingSends = cursor.pendingSends
    }

    /// Fixtures use the production parser, including duplicate tool/message ids.
    func parseFixture(_ lines: Data) -> [RoutingHop] {
        reset()
        var lineOffset: UInt64 = 0
        for line in lines.split(separator: 10) {
            parse(Data(line), at: lineOffset)
            lineOffset += UInt64(line.count + 1)
        }
        return hops
    }

    private func reset() {
        transcript = nil; fileIdentity = nil; offset = 0; anchorHash = nil
        hops = []; seen = []; starts = [:]; pendingSends = [:]
    }

    private func appendTranscript(_ url: URL) throws {
        reads.transcript(url.path)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let identity = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var changed = transcript != url || identity != fileIdentity || size < offset
        if !changed, let anchorHash {
            let count = Int(min(offset, 128))
            try handle.seek(toOffset: offset - UInt64(count))
            changed = fingerprint(try handle.read(upToCount: count) ?? Data()) != anchorHash
        }
        if changed {
            reset()
            // Routing history is a live display, not an archive reader.
            offset = size > 65_536 ? size - 65_536 : 0
        }
        transcript = url; fileIdentity = identity
        try handle.seek(toOffset: offset)
        // The incomplete last line is left on disk until its newline arrives.
        // Only a local parse buffer holds message text, never actor state.
        var buffer = Data()
        var lineOffset = offset
        var skipFragment = changed && offset > 0
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            buffer.append(chunk)
            var consumed = buffer.startIndex
            while let newline = buffer[consumed...].firstIndex(of: 10) {
                try Task.checkCancellation()
                if skipFragment { skipFragment = false }
                else { parse(Data(buffer[consumed..<newline]), at: lineOffset) }
                let count = buffer.distance(from: consumed, to: newline) + 1
                lineOffset += UInt64(count)
                consumed = buffer.index(after: newline)
            }
            buffer = Data(buffer[consumed...])
            if buffer.count >= 65_536 { lineOffset += UInt64(buffer.count); buffer.removeAll(keepingCapacity: false); skipFragment = true }
            if hops.count > 512 { hops = Array(hops.suffix(256)); starts.removeAll(); seen = Set(hops.map(\.id)) }
            if pendingSends.count > 512 { pendingSends.removeAll() }
            if seen.count > 2048 { seen = Set(hops.map(\.id)); starts.removeAll() }
        }
        offset = lineOffset
        let anchorCount = Int(min(offset, 128))
        try handle.seek(toOffset: offset - UInt64(anchorCount))
        anchorHash = fingerprint(try handle.read(upToCount: anchorCount) ?? Data())
    }

    /// A boundary fingerprint detects in-place rewrites without retaining even
    /// a fragment of a message body between reads. This is not a security hash.
    private func fingerprint(_ data: Data) -> UInt64 {
        data.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }

    private func timestamp(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        return fractionalDates.date(from: string) ?? dates.date(from: string)
    }

    private func parse(_ data: Data, at offset: UInt64) {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let message = raw["message"] as? [String: Any] else { return }
        let role = message["role"] as? String ?? raw["type"] as? String
        let blocks = message["content"] as? [[String: Any]] ?? []
        // Results may arrive without a timestamp; correlate using tool_use_id.
        if role == "user" {
            for block in blocks where block["type"] as? String == "tool_result" {
                guard let tool = block["tool_use_id"] as? String else { continue }
                if let send = pendingSends.removeValue(forKey: tool) {
                    if block["is_error"] as? Bool != true && reportsDelivery(block["content"]) { hops.append(send) }
                }
                if block["is_error"] as? Bool != true, let index = starts[tool],
                   let id = firstMatch("local_[A-Za-z0-9_-]+", in: text(block["content"])) {
                    hops[index].partyID = id
                }
            }
        }
        guard let ts = timestamp(raw["timestamp"] ?? message["timestamp"]) else { return }
        let messageID = raw["uuid"] as? String ?? message["id"] as? String ?? "line-\(offset)"
        if role == "assistant" {
            for (index, block) in blocks.enumerated() where block["type"] as? String == "tool_use" {
                guard let name = block["name"] as? String else { continue }
                let input = block["input"] as? [String: Any] ?? [:]
                let tool = block["id"] as? String ?? "\(messageID):\(index)"
                if name == "SendMessage", let to = input["to"] as? String, !to.isEmpty {
                    guard seen.insert(tool).inserted else { continue }
                    pendingSends[tool] = RoutingHop(id: tool, timestamp: ts, kind: .out, partyID: to,
                                           summary: String((input["summary"] as? String ?? "").prefix(80)))
                } else if name.contains("start_session") {
                    guard seen.insert(tool).inserted else { continue }
                    starts[tool] = hops.count
                    let title = input["title"] as? String ?? input["name"] as? String
                    hops.append(RoutingHop(id: tool, timestamp: ts, kind: .start,
                                           name: title.map { String($0.prefix(80)) }, summary: ""))
                }
            }
        } else if role == "user" {
            let body = (message["content"] as? String) ?? blocks.filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            guard let regex = try? NSRegularExpression(pattern: "<cross-session-message\\b[^>]*>") else { return }
            for (index, match) in regex.matches(in: body, range: NSRange(body.startIndex..., in: body)).enumerated() {
                guard let range = Range(match.range, in: body) else { continue }
                let tag = String(body[range])
                guard let from = attribute("from", in: tag), !from.isEmpty else { continue }
                let id = "\(messageID):in:\(index)"
                guard seen.insert(id).inserted else { continue }
                hops.append(RoutingHop(id: id, timestamp: ts, kind: .incoming, partyID: from,
                                       name: attribute("from-name", in: tag).map { String($0.prefix(80)) }, summary: "",
                                       droneID: attribute("agent-id", in: tag) ?? attribute("from-agent-id", in: tag),
                                       droneCategory: attribute("agent", in: tag) ?? attribute("from-agent", in: tag)))
            }
        }
    }

    private func reportsDelivery(_ content: Any?) -> Bool {
        if let string = content as? String {
            if let data = string.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data), !(json is String) {
                return reportsDelivery(json)
            }
            let value = string.lowercased()
            let rejected = value.range(of: #"\b(not[ _-]+(?:delivered|queued|found)|error|failed|undelivered)\b"#,
                                       options: .regularExpression) != nil
            return !rejected && value.range(of: #"\b(delivered|queued)\b"#, options: .regularExpression) != nil
        }
        if let object = content as? [String: Any] {
            if object["is_error"] as? Bool == true { return false }
            if let error = object["error"], !(error is NSNull), (error as? Bool) != false { return false }
            if let status = object["status"] as? String,
               status.range(of: #"\b(error|failed|not[ _-]+found|not[ _-]+delivered)\b"#,
                            options: [.regularExpression, .caseInsensitive]) != nil { return false }
            if object["delivered"] as? Bool == true || object["queued"] as? Bool == true { return true }
            return object.filter { !["error", "is_error", "delivered", "queued"].contains($0.key) }
                .values.contains { reportsDelivery($0) }
        }
        if let array = content as? [Any] { return array.contains { reportsDelivery($0) } }
        return false
    }

    private func attribute(_ name: String, in tag: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\s" + name + "\\s*=\\s*[\"']([^\"']*)[\"']"),
              let match = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
              let range = Range(match.range(at: 1), in: tag) else { return nil }
        return String(tag[range])
    }

    private func firstMatch(_ pattern: String, in string: String) -> String? {
        guard let range = string.range(of: pattern, options: .regularExpression) else { return nil }
        return String(string[range])
    }

    private func text(_ content: Any?) -> String {
        if let string = content as? String { return string }
        if let blocks = content as? [[String: Any]] { return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        if let content, JSONSerialization.isValidJSONObject(content),
           let data = try? JSONSerialization.data(withJSONObject: content) { return String(decoding: data, as: UTF8.self) }
        return ""
    }
}
