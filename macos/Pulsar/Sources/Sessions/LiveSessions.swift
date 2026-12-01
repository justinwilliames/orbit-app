import Foundation
import CoreServices
import Darwin
import Combine

enum ActiveSessionRule {
    static let lifetime: TimeInterval = 600
    static func isActive(lastActivity: Date?, running: Bool = false, now: Date) -> Bool {
        // Epoch-millisecond records can round a current timestamp slightly into the future.
        running || lastActivity.map { let age = now.timeIntervalSince($0); return age >= -0.001 && age < lifetime } == true
    }
}

struct LiveSession: Codable, Hashable, Identifiable, Sendable {
    enum State: String, Codable, Sendable { case thinking, tool, waiting_on_user, idle, ended }
    var id: String
    var cliSessionId: String?
    var parentId: String?
    var title: String
    var droneCategory: String?
    var state: State = .idle
    var tool: String?
    var status = "Ready"
    var startedAt: Date
    var lastActivityAt: Date
    var isArchived = false
    var isExcluded = false
    var isRetired = false
    var isRunning = false
    var elapsed: Double = 0
    var live = false

    var castCategory: String { droneCategory ?? DroneRegistry.assignedCategory(id: id, title: title) }
    var displayTitle: String {
        id.contains("/agent-") ? DroneRegistry.speaker(for: castCategory).name : SessionTitle.display(title)
    }
    func updatedLabel(now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(lastActivityAt) / 60))
        return minutes == 0 ? "updated now" : "updated \(minutes)m ago"
    }
    var sortRank: Int {
        if state == .waiting_on_user { return 0 }
        return isRunning || state == .thinking || state == .tool || status == "Working" || status == "Running" ? 1 : 2
    }

    var openSessionId: String { id.contains("/agent-") ? (parentId ?? id) : id }

    static let liveWindow: TimeInterval = 600

    func isLive(at now: Date) -> Bool {
        !isExcluded && !isArchived && state != .ended && ActiveSessionRule.isActive(lastActivity: lastActivityAt, running: isRunning, now: now)
    }
}

struct LiveSessionsSnapshot: Codable, Equatable, Sendable {
    var sessions: [LiveSession] = []
    var live: [LiveSession] { sessions.filter(\.live) }
    var rows: [LiveSession] { rows(collapsed: []) }
    func rows(collapsed: Set<String>) -> [LiveSession] {
        let active = live.sorted {
            if $0.sortRank != $1.sortRank { return $0.sortRank < $1.sortRank }
            if $0.lastActivityAt != $1.lastActivityAt { return $0.lastActivityAt > $1.lastActivityAt }
            return $0.id < $1.id
        }
        let ids = Set(active.map(\.id))
        var result: [LiveSession] = [], seen = Set<String>()
        func walk(_ row: LiveSession) {
            guard seen.insert(row.id).inserted else { return }
            result.append(row)
            if !collapsed.contains(row.id) { active.filter { $0.parentId == row.id }.forEach(walk) }
        }
        active.filter { $0.parentId == nil || !ids.contains($0.parentId!) }.forEach(walk)
        return result
    }
    func depth(of row: LiveSession) -> Int {
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var parent = row.parentId, seen: Set<String> = [row.id], depth = 0
        while let id = parent, seen.insert(id).inserted, let owner = byID[id], owner.live {
            depth += 1; parent = owner.parentId
        }
        return depth
    }
    var visibleRows: [LiveSession] { rows }
    var overflow: Int { 0 }

    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    /// Membership and activity come only from LiveSessions. Routing enriches the fixed seats/hops.
    func applying(to flow: RoutingFlowSnapshot) -> RoutingFlowSnapshot {
        var result = flow
        result.sources = Dictionary(uniqueKeysWithValues: live.map { row in
            var source = flow.sources[row.id] ?? SessionSource(id: row.id, title: row.title, section: nil)
            source.title = row.displayTitle
            source.isRunning = true
            source.lastActivityAt = row.lastActivityAt
            source.status = row.isRetired ? "retired seat · " + row.status : row.status
            source.isRetired = row.isRetired
            source.isArchived = false
            source.parentID = row.parentId
            source.droneCategory = row.droneCategory
            return (row.id, source)
        })
        result.hops = result.hops.filter { $0.partyID.map { result.sources[$0] != nil } == true }
        return result
    }
}

enum SessionStatusSentence {
    static func make(tool: String?, input: [String: Any] = [:], assistant: String = "") -> String {
        let file = (input["file_path"] as? String ?? input["path"] as? String).map {
            URL(fileURLWithPath: $0).lastPathComponent
        } ?? "file"
        let sentence: String
        switch tool {
        case "Bash": sentence = (input["description"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? "Running a command"
        case "Edit", "Write", "MultiEdit": sentence = "Editing \(file)"
        case "Read": sentence = "Reading \(file)"
        case "Grep", "Glob": sentence = "Searching the code"
        case "Agent", "Task": sentence = "Briefing a sub-agent: \(input["description"] as? String ?? "delegating work")"
        case "WebFetch", "WebSearch": sentence = "Reading the web"
        case let name? where name.hasPrefix("mcp__"):
            sentence = "Using \(name.components(separatedBy: "__").dropFirst().first ?? "local") tools"
        default:
            sentence = assistant.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? "Thinking"
        }
        let clean = sentence.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String((clean.isEmpty ? "Thinking" : clean).prefix(80))
    }
}

/// Recursive filesystem notifications, including files created after launch. No polling.
private final class SessionFileEvents: @unchecked Sendable {
    private final class Callback {
        let changed: @Sendable ([String]) -> Void
        init(_ changed: @escaping @Sendable ([String]) -> Void) { self.changed = changed }
    }
    private var stream: FSEventStreamRef?
    private let changed: @Sendable ([String]) -> Void
    private var fallback = false
    private var sources: [String: (UInt64, DispatchSourceFileSystemObject)] = [:]
    private let queue = DispatchQueue(label: "Pulsar.sessions.vnodes", qos: .utility)
    init(roots: [URL], changed: @escaping @Sendable ([String]) -> Void) {
        self.changed = changed
        let callback = Callback(changed)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<Callback>.fromOpaque(info).retain()
                return info
            }, release: { info in
                if let info { Unmanaged<Callback>.fromOpaque(info).release() }
            }, copyDescription: nil)
        stream = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            guard let info else { return }
            Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().changed(unsafeBitCast(paths, to: NSArray.self) as? [String] ?? [])
        }, &context, roots.map(\.path) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.05, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, DispatchQueue(label: "Pulsar.sessions.files", qos: .utility))
            fallback = !FSEventStreamStart(stream)
        } else {
            fallback = true
        }
    }
    /// FSEvents may be unavailable in managed/sandboxed launches. Vnode sources
    /// keep the same event-driven semantics without an idle polling fallback.
    func update(roots: [URL]) {
        guard fallback else { return }
        var paths = Set<URL>()
        for root in roots {
            var ancestor = root
            while !FileManager.default.fileExists(atPath: ancestor.path), ancestor.path != "/" { ancestor.deleteLastPathComponent() }
            paths.insert(ancestor)
            if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
                for case let url as URL in files {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                        || url.pathExtension == "jsonl" || url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
                        paths.insert(url)
                    }
                }
            }
        }
        let existing = Set(paths.map(\.path))
        for key in sources.keys where !existing.contains(key) { sources.removeValue(forKey: key)?.1.cancel() }
        for url in paths {
            let identity = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            if sources[url.path]?.0 == identity { continue }
            sources.removeValue(forKey: url.path)?.1.cancel()
            let descriptor = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
            let changed = self.changed
            source.setEventHandler { changed([url.path]) }
            source.setCancelHandler { Darwin.close(descriptor) }
            sources[url.path] = (identity, source)
            source.resume()
        }
    }
    deinit {
        sources.values.forEach { $0.1.cancel() }
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }
}

actor LiveSessions {
    static let shared = LiveSessions(reader: .shared)
    private let home: URL
    private let reader: RoutingFlowReader
    private var sessions: [String: LiveSession] = [:]
    private struct Tail {
        var identity: UInt64
        var offset: UInt64
        var partial = Data()
    }
    private var tails: [String: Tail] = [:]
    private var transcriptTitles: [String: String] = [:]
    private var promptSummaries: [String: String] = [:]
    private var desktopTitles: [String: String] = [:]
    private var launchTitles: [String: String] = [:]

    func recordLaunched(_ record: LaunchedSession) async {
        launchTitles[record.sessionId] = record.title
        if sessions[record.sessionId] == nil {
            sessions[record.sessionId] = LiveSession(id: record.sessionId, cliSessionId: record.sessionId,
                title: record.title, state: .thinking, status: "Starting", startedAt: record.startedAt,
                lastActivityAt: record.startedAt)
        }
        let resolvedTitle = title(for: record.sessionId)
        sessions[record.sessionId]?.title = resolvedTitle
        await publish(now: Date())
    }
    func markStopped(_ cliID: String) async {
        for key in sessions.keys where key == cliID || sessions[key]?.cliSessionId == cliID {
            sessions[key]?.state = .ended; sessions[key]?.isRunning = false
            signalAt[key] = Date()
        }
        await publish(now: Date())
    }
    private func title(for id: String, cli: String? = nil) -> String {
        desktopTitles[id] ?? transcriptTitles[id] ?? launchTitles[cli ?? id] ?? promptSummaries[id] ?? "Work in progress"
    }
    private func readTitle(_ raw: [String: Any], id: String) {
        let type = raw["type"] as? String ?? ""
        let name = raw["aiTitle"] as? String ?? raw["agentName"] as? String ?? raw["customTitle"] as? String
            ?? (["summary", "ai-title", "agent-name", "custom-title", "rename", "title"].contains(type)
                ? (raw["summary"] as? String ?? raw["title"] as? String ?? raw["name"] as? String) : nil)
        if let name, SessionTitle.isMeaningful(name) { transcriptTitles[id] = SessionTitle.plain(name) }
        let message = raw["message"] as? [String: Any] ?? [:]
        if promptSummaries[id] == nil, type == "user" || message["role"] as? String == "user" {
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if !text.isEmpty { promptSummaries[id] = SessionTitle.promptSummary(text) }
        }
        let resolved = title(for: id, cli: sessions[id]?.cliSessionId)
        sessions[id]?.title = resolved
    }
    /// Index names once using bounded chunks, then the normal append cursor handles renames.
    /// Status still tails only 64 KB; a first prompt/title may be much earlier in a long transcript.
    private func indexTitle(_ url: URL, id: String) {
        guard let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        var partial = Data(), skipping = false
        while let chunk = try? file.read(upToCount: 65_536), !chunk.isEmpty {
            partial.append(chunk)
            while let newline = partial.firstIndex(of: 10) {
                let line = Data(partial[..<newline]); partial.removeSubrange(...newline)
                if skipping { skipping = false; continue }
                if let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { readTitle(raw, id: id) }
            }
            if partial.count > 1_048_576 { partial = Data(); skipping = true }
        }
    }
    private var signalAt: [String: Date] = [:]
    private var assistantSentences: [String: String] = [:]
    private struct CastEvidence {
        var type: String?
        var description: String?
        var explicit: String?
        var tools = Set<String>()
    }
    private var castEvidence: [String: CastEvidence] = [:]
    private func category(for row: LiveSession, explicit: String? = nil) -> String {
        let evidence = castEvidence[row.id] ?? CastEvidence()
        return DroneRegistry.assignedCategory(id: row.id, title: row.title,
            type: evidence.type, description: evidence.description,
            toolMix: evidence.tools.sorted(), explicit: explicit ?? evidence.explicit)
    }
    private var watcher: SessionFileEvents?
    private var debounce: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var listeners: [UUID: AsyncStream<LiveSessionsSnapshot>.Continuation] = [:]
    private var lastPublished = LiveSessionsSnapshot()
    private var broadcaster: SSEBroadcaster?
    private var refreshing = false
    private var refreshAgain = false
    private(set) var bytesRead: UInt64 = 0
    private(set) var refreshCount = 0

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, reader: RoutingFlowReader? = nil) {
        self.home = home.resolvingSymlinksInPath()
        self.reader = reader ?? RoutingFlowReader(home: home.resolvingSymlinksInPath(), minimumPollInterval: 0)
    }

    func start(broadcaster: SSEBroadcaster? = nil) async {
        if let broadcaster { self.broadcaster = broadcaster }
        guard watcher == nil else { return }
        // Watch nearest existing ancestors so first-time users need no pre-existing folders.
        let roots = [home.appendingPathComponent(".claude"),
                     home.appendingPathComponent("Library/Application Support/Claude")].map { root in
            var url = root
            while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
            return url
        }
        let projects = home.appendingPathComponent(".claude/projects").path
        let desktop = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions").path
        let config = home.appendingPathComponent(".claude/command-centre.json").path
        watcher = SessionFileEvents(roots: Array(Set(roots))) { [weak self] paths in
            let canonical = paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
            guard canonical.contains(where: { $0.hasPrefix(projects) || $0.hasPrefix(desktop) || $0 == config
                || projects.hasPrefix($0 + "/") || desktop.hasPrefix($0 + "/") }) else { return }
            Task { await self?.filesChanged() }
        }
        watcher?.update(roots: watchRoots)
        await refresh()
    }

    private var watchRoots: [URL] {
        [home.appendingPathComponent(".claude/projects"),
         home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"),
         home.appendingPathComponent(".claude/command-centre.json")]
    }

    func stop() {
        watcher = nil
        debounce?.cancel(); expiry?.cancel()
        debounce = nil; expiry = nil
        for listener in listeners.values { listener.finish() }
        listeners = [:]
    }

    private func filesChanged() {
        guard debounce == nil else { return }
        debounce = Task { [weak self] in
            try? await SafeSleep.sleep(nanoseconds: 30_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshFromEvent()
        }
    }
    private func refreshFromEvent() async { debounce = nil; await refresh() }

    func updates() -> AsyncStream<LiveSessionsSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            listeners[id] = continuation
            continuation.yield(snapshot())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        }
    }
    private func removeListener(_ id: UUID) { listeners[id] = nil }

    func snapshot(now: Date = Date()) -> LiveSessionsSnapshot {
        LiveSessionsSnapshot(sessions: sessions.values.map { value in
            var row = value
            var ancestor = row.parentId, visited: Set<String> = [row.id]
            while row.id.contains("/agent-"), let id = ancestor, visited.insert(id).inserted, let owner = sessions[id] {
                row.isExcluded = row.isExcluded || owner.isExcluded
                row.isArchived = row.isArchived || owner.isArchived
                ancestor = owner.parentId
            }
            row.live = row.isLive(at: now)
            row.title = row.displayTitle
            row.elapsed = max(0, now.timeIntervalSince(row.startedAt))
            return row
        }.sorted { $0.id < $1.id })
    }

    /// Shared desktop parsing is mtime cached in RoutingFlowReader. JSONL cursors read appended bytes only.
    func refresh(now: Date = Date()) async {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        refreshCount += 1
        repeat {
            refreshAgain = false
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            if let data = try? Data(contentsOf: home.appendingPathComponent(".claude/pulsar/session-requests/launches.json")),
               let launches = try? decoder.decode([LaunchedSession].self, from: data) {
                for record in launches {
                    launchTitles[record.sessionId] = record.title
                    if sessions[record.sessionId] == nil, !record.ended, record.confirmed {
                        sessions[record.sessionId] = LiveSession(id: record.sessionId, cliSessionId: record.sessionId,
                            title: record.title, state: .thinking, status: "Starting", startedAt: record.startedAt,
                            lastActivityAt: record.startedAt)
                    }
                }
            }
            let records = await reader.desktopRecords()
            desktopTitles = Dictionary(uniqueKeysWithValues: records.filter { SessionTitle.isMeaningful($0.title) }.map { ($0.id, $0.title) })
            let containerIDs = await reader.containerSessionIDs(records: records)
            let recordStatuses = Set(records.filter { $0.status != nil }.map(\.id))
            let (config, _) = CommandCentreConfig.load(from: home.appendingPathComponent(".claude/command-centre.json"))
            let retired = Set(config.retiredSessionIds)
            var cliOwners: [String: String] = [:]
            for record in records {
                record.cliIDs.forEach { cliOwners[$0] = record.id }
                for alias in record.cliIDs + [String(record.id.dropFirst(record.id.hasPrefix("local_") ? 6 : 0))] where alias != record.id {
                    for key in Array(sessions.keys) where key == alias || key.hasPrefix(alias + "/") {
                        guard var migrated = sessions.removeValue(forKey: key) else { continue }
                        let newID = record.id + key.dropFirst(alias.count)
                        migrated.id = newID
                        if migrated.parentId == alias { migrated.parentId = record.id }
                        if sessions[newID] == nil || sessions[newID]!.lastActivityAt < migrated.lastActivityAt {
                            sessions[newID] = migrated
                            signalAt[newID] = signalAt[key]
                            assistantSentences[newID] = assistantSentences[key]
                            castEvidence[newID] = castEvidence[key]
                            transcriptTitles[newID] = transcriptTitles[key]
                            promptSummaries[newID] = promptSummaries[key]
                        }
                        signalAt[key] = nil
                        assistantSentences[key] = nil
                        castEvidence[key] = nil
                    }
                }
                var row = sessions[record.id] ?? LiveSession(id: record.id, cliSessionId: record.cliIDs.first,
                    parentId: record.parent, title: title(for: record.id, cli: record.cliIDs.first),
                    startedAt: record.startedAt ?? record.lastActivityAt ?? now,
                    lastActivityAt: record.lastActivityAt.map { min($0, now) } ?? .distantPast)
                row.title = title(for: record.id, cli: record.cliIDs.first)
                row.parentId = record.parent
                row.cliSessionId = record.cliIDs.first
                let orchestrator = config.chiefOfStaffSessionId.map { seat in
                    ([record.id, String(record.id.dropFirst(6))] + record.cliIDs).contains(seat)
                } ?? false
                if let explicit = record.droneCategory ?? config.drones[record.id] ?? (orchestrator ? "pulsar" : nil) {
                    castEvidence[row.id, default: CastEvidence()].explicit = explicit
                }
                row.droneCategory = category(for: row)
                row.isArchived = record.isArchived
                row.isExcluded = record.routine != nil || (!orchestrator && (record.isContainer || containerIDs.contains(record.id) || record.cliIDs.contains { containerIDs.contains($0) }))
                row.isRetired = ([record.id, String(record.id.dropFirst(6))] + record.cliIDs).contains { retired.contains($0) }
                row.isRunning = record.isRunning
                if let activity = record.lastActivityAt { row.lastActivityAt = max(row.lastActivityAt, min(activity, now)) }
                if signalAt[row.id] == nil {
                    row.state = record.needsUser ? .waiting_on_user : record.isRunning ? .thinking : .idle
                    row.status = record.status ?? (record.isRunning || row.isLive(at: now) ? "Working" : "Idle")
                }
                sessions[row.id] = row
            }
            let root = home.appendingPathComponent(".claude/projects")
            var existing = Set<String>()
            if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let url as URL in files where url.pathExtension == "jsonl" {
                    let isSubagent = url.deletingLastPathComponent().lastPathComponent == "subagents"
                    let cli = isSubagent ? url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent
                    let owner = cliOwners[cli] ?? cli
                    let id = isSubagent ? owner + "/" + url.deletingPathExtension().lastPathComponent : owner
                    existing.insert(url.path)
                    if sessions[id] == nil {
                        sessions[id] = LiveSession(id: id, cliSessionId: cli, parentId: isSubagent ? owner : nil,
                            title: title(for: id, cli: cli), startedAt: now, lastActivityAt: .distantPast)
                    }
                    if isSubagent, let parent = sessions[owner] {
                        sessions[id]?.isExcluded = parent.isExcluded
                        sessions[id]?.isArchived = parent.isArchived
                    }
                    readAppend(url, id: id, now: now)
                    if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                       var row = sessions[id] {
                        row.lastActivityAt = max(row.lastActivityAt, min(modified, now))
                        sessions[id] = row
                    }
                    if var row = sessions[id] {
                        let metaURL = url.deletingPathExtension().appendingPathExtension("meta.json")
                        let meta = isSubagent ? ((try? Data(contentsOf: metaURL)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]) : [:]
                        if let title = meta["description"] as? String, !title.isEmpty { row.title = String(title.prefix(80)) }
                        var evidence = castEvidence[id] ?? CastEvidence()
                        evidence.type = meta["agentType"] as? String ?? evidence.type
                        evidence.description = meta["description"] as? String ?? evidence.description
                        castEvidence[id] = evidence
                        row.droneCategory = category(for: row, explicit: isSubagent ? nil : row.droneCategory)
                        sessions[id] = row
                    }
                }
            }
            for row in sessions.values where row.state != .ended {
                if let parent = row.parentId, var owner = sessions[parent], owner.state != .ended {
                    owner.lastActivityAt = max(owner.lastActivityAt, row.lastActivityAt)
                    sessions[parent] = owner
                }
            }
            for (id, var row) in sessions where signalAt[id] == nil && !recordStatuses.contains(id) {
                row.status = row.isLive(at: now) ? "Working" : "Idle"
                sessions[id] = row
            }
            tails = tails.filter { existing.contains($0.key) }
        } while refreshAgain
        refreshing = false
        watcher?.update(roots: watchRoots)
        await publish(now: now)
    }

    private func readAppend(_ url: URL, id: String, now: Date) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else { return }
        let identity = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        if let tail = tails[url.path], tail.identity == identity, tail.offset == size { return }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var tail = tails[url.path] ?? Tail(identity: identity, offset: 0)
        let firstOpen = tails[url.path] == nil || tail.identity != identity || size < tail.offset
        if firstOpen {
            transcriptTitles[id] = nil; promptSummaries[id] = nil
            indexTitle(url, id: id)
            tail = Tail(identity: identity, offset: size > 65_536 ? size - 65_536 : 0)
        }
        try? handle.seek(toOffset: tail.offset)
        var skipFragment = firstOpen && tail.offset > 0
        while let data = try? handle.read(upToCount: 65_536), !data.isEmpty {
            bytesRead += UInt64(data.count)
            tail.offset += UInt64(data.count)
            tail.partial.append(data)
            while let newline = tail.partial.firstIndex(of: 10) {
                let line = Data(tail.partial[..<newline])
                tail.partial = Data(tail.partial[tail.partial.index(after: newline)...])
                if skipFragment { skipFragment = false; continue }
                parse(line, id: id, now: now)
            }
            // A corrupt/huge unfinished line cannot grow memory without bound.
            if tail.partial.count > 1_048_576 { tail.partial = Data(); skipFragment = true }
        }
        tails[url.path] = tail
    }

    private static func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private func parse(_ data: Data, id: String, now: Date) {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        readTitle(raw, id: id)
        guard var row = sessions[id] else { return }
        let timestamp = min(Self.date(raw["timestamp"]) ?? now, now)
        // Old prefixes and replayed records cannot undo a newer hook end/start edge.
        guard timestamp >= (signalAt[id] ?? .distantPast) else { return }
        let message = raw["message"] as? [String: Any] ?? [:]
        let type = raw["type"] as? String ?? ""
        let role = message["role"] as? String ?? type
        guard ["assistant", "user", "session_end", "result"].contains(role) || type == "session_end" else { return }
        signalAt[id] = timestamp
        if row.lastActivityAt == .distantPast { row.startedAt = timestamp }
        row.lastActivityAt = max(row.lastActivityAt, timestamp)
        if let category = raw["agent"] as? String, DroneRegistry.drones.contains(where: { $0.category == category }) { row.droneCategory = category }
        let blocks = message["content"] as? [[String: Any]] ?? []
        if type == "session_end" || type == "result" {
            row.state = .ended; row.tool = nil
        } else if role == "assistant" {
            let text = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
            if !text.isEmpty { assistantSentences[id] = SessionStatusSentence.make(tool: nil, assistant: text) }
            if let tool = blocks.last(where: { $0["type"] as? String == "tool_use" }) {
                row.tool = tool["name"] as? String
                row.state = row.tool == "AskUserQuestion" ? .waiting_on_user : .tool
                row.status = SessionStatusSentence.make(tool: row.tool, input: tool["input"] as? [String: Any] ?? [:], assistant: assistantSentences[id] ?? "")
            } else {
                row.tool = nil
                row.state = message["stop_reason"] as? String == "end_turn" ? .waiting_on_user : .thinking
                if !text.isEmpty { row.status = SessionStatusSentence.make(tool: nil, assistant: text) }
            }
        } else {
            row.state = .thinking; row.tool = nil; row.status = "Thinking"
        }
        let description = message["content"] as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        var evidence = castEvidence[id] ?? CastEvidence()
        evidence.type = raw["agent_type"] as? String ?? evidence.type
        if evidence.description == nil, !description.isEmpty { evidence.description = String(description.prefix(4000)) }
        evidence.explicit = raw["agent"] as? String ?? evidence.explicit
        if let tool = row.tool { evidence.tools.insert(tool) }
        castEvidence[id] = evidence
        row.droneCategory = category(for: row)
        sessions[id] = row
        if let parent = row.parentId, var owner = sessions[parent], !owner.isArchived, owner.state != .ended {
            owner.lastActivityAt = max(owner.lastActivityAt, row.lastActivityAt)
            sessions[parent] = owner
        }
    }

    /// Hook payloads are the same local JSON objects already used by lifecycle routes.
    func hook(_ event: String, body: [String: Any], now: Date = Date()) async {
        await refresh(now: now)
        let ref = body["session_ref"] as? String ?? body["session_id"] as? String ?? body["sessionId"] as? String
        let existingAgent = (body["agent_id"] as? String).flatMap { agent in
            sessions.values.first { $0.id.hasSuffix("/" + (agent.hasPrefix("agent-") ? agent : "agent-" + agent)) }
        }
        guard let ref = ref ?? existingAgent?.parentId, SessionLink.canOpen(ref) else { return }
        let owner = sessions.values.first { $0.id == ref || $0.id == "local_" + ref || ($0.parentId == nil && $0.cliSessionId == ref) }?.id ?? ref
        let agent = (body["agent_id"] as? String).map { $0.hasPrefix("agent-") ? String($0.dropFirst(6)) : $0 }
        let id = event.hasPrefix("Subagent") ? owner + "/agent-" + (agent ?? "unknown") : owner
        var row = sessions[id] ?? LiveSession(id: id, cliSessionId: ref, parentId: event.hasPrefix("Subagent") ? owner : nil,
            title: title(for: id, cli: ref), startedAt: now, lastActivityAt: now)
        row.lastActivityAt = now
        row.isRunning = false
        var evidence = castEvidence[id] ?? CastEvidence()
        evidence.type = body["agent_type"] as? String ?? body["subagent_type"] as? String ?? evidence.type
        evidence.description = body["description"] as? String ?? evidence.description
        evidence.explicit = body["category"] as? String ?? evidence.explicit
        if let tool = body["tool_name"] as? String { evidence.tools.insert(tool) }
        castEvidence[id] = evidence
        if let description = body["description"] as? String, !description.isEmpty, id != owner { row.title = String(description.prefix(80)) }
        row.droneCategory = category(for: row)
        if let parent = sessions[owner], id != owner { row.isExcluded = parent.isExcluded; row.isArchived = parent.isArchived }
        switch event {
        case "Stop", "SubagentStop", "SessionEnd": row.state = .ended; row.tool = nil
        case "PreToolUse":
            row.tool = body["tool_name"] as? String
            row.state = row.tool == "AskUserQuestion" ? .waiting_on_user : .tool
            row.status = SessionStatusSentence.make(tool: row.tool, input: body["tool_input"] as? [String: Any] ?? [:], assistant: assistantSentences[id] ?? "")
        default:
            if row.state == .ended { row.startedAt = now }
            row.state = .thinking; row.tool = nil
        }
        sessions[id] = row
        if event == "PreToolUse", row.tool == "Agent" || row.tool == "Task" {
            let input = body["tool_input"] as? [String: Any] ?? [:]
            if let agentID = body["agent_id"] as? String ?? input["agent_id"] as? String {
                let childID = owner + "/" + (agentID.hasPrefix("agent-") ? agentID : "agent-" + agentID)
                var child = sessions[childID] ?? LiveSession(id: childID, cliSessionId: row.cliSessionId, parentId: owner,
                    title: input["description"] as? String ?? "Agent", startedAt: now, lastActivityAt: now)
                child.lastActivityAt = now; child.state = .thinking
                var childEvidence = castEvidence[childID] ?? CastEvidence()
                childEvidence.type = input["subagent_type"] as? String ?? childEvidence.type
                childEvidence.description = input["prompt"] as? String ?? childEvidence.description
                castEvidence[childID] = childEvidence
                child.droneCategory = category(for: child)
                sessions[childID] = child
            }
        }
        signalAt[id] = now
        await publish(now: now)
    }

    private func publish(now: Date) async {
        let next = snapshot(now: now)
        // Elapsed is derived on request; it must not generate periodic UI/SSE traffic.
        var comparable = next
        comparable.sessions = comparable.sessions.map { var row = $0; row.elapsed = 0; return row }
        if comparable != lastPublished {
            lastPublished = comparable
            for listener in listeners.values { listener.yield(next) }
            if let broadcaster, let json = try? next.json() { await broadcaster.broadcast(event: "sessions", json: json) }
        }
        expiry?.cancel(); expiry = nil
        if let deadline = next.live.filter({ !$0.isRunning }).map({ $0.lastActivityAt.addingTimeInterval(ActiveSessionRule.lifetime) }).min() {
            let delay = max(0.01, deadline.timeIntervalSince(now))
            expiry = Task { [weak self] in
                try? await SafeSleep.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.publish(now: Date())
            }
        }
    }
}

@MainActor
final class LiveSessionStore: ObservableObject {
    static let shared = LiveSessionStore()
    @Published private(set) var snapshot = LiveSessionsSnapshot()
    private var task: Task<Void, Never>?
    init(snapshot: LiveSessionsSnapshot = LiveSessionsSnapshot()) { self.snapshot = snapshot }
    func title(sessionRef: String?, fallback: String?) -> String? {
        if let sessionRef, let row = snapshot.sessions.first(where: { $0.id == sessionRef || $0.id == "local_" + sessionRef || $0.cliSessionId == sessionRef }) { return row.displayTitle }
        return fallback.flatMap { SessionTitle.isMeaningful($0) ? SessionTitle.plain($0) : nil }
    }
    func start() {
        guard task == nil else { return }
        task = Task {
            await LiveSessions.shared.start()
            for await next in await LiveSessions.shared.updates() { snapshot = next }
        }
    }
}
