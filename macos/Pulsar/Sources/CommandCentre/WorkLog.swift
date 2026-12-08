import Darwin
import Foundation

/// One piece of work, as the Orchestrator wrote it. Never derived from sessions or asks.
struct WorkLogRow: Identifiable, Equatable, Sendable {
    enum State: String, CaseIterable, Sendable {
        case needsYou = "needs_you", working, waiting, done
        /// The word beside the symbol on each row.
        var word: String {
            switch self {
            case .needsYou: return "Needs you"
            case .working: return "Working"
            case .waiting: return "Waiting"
            case .done: return "Done"
            }
        }
        var heading: String {
            switch self {
            case .needsYou: return "Needs you"
            case .working: return "Working"
            case .waiting: return "Waiting on others"
            case .done: return "Done today"
            }
        }
        var symbol: String {
            switch self {
            case .needsYou: return "hand.raised.fill"
            case .working: return "arrow.triangle.2.circlepath"
            case .waiting: return "hourglass"
            case .done: return "checkmark.circle.fill"
            }
        }
    }
    /// The groups on screen: finished work leaves the list.
    static let shownStates: [State] = State.allCases.filter { $0 != .done }
    var id: String
    var title: String
    var state: State
    var line: String
    var updatedAt: Date?
    var link: URL?
    var needs: String?
    /// Optional: the sessions doing this work, so they show as waiting with it.
    var sessions: Set<String> = []
}

struct WorkLog: Equatable, Sendable {
    static let staleAfter: TimeInterval = 45 * 60
    static let doneFor: TimeInterval = 24 * 3600
    var curatedAt: Date
    var rows: [WorkLogRow]
    /// The file's own top-level `updatedAt`, when it has one.
    var updatedAt: Date? = nil
    /// Rows that could not be read. The rest of the list still shows.
    var skipped = 0

    func rows(_ state: WorkLogRow.State, now: Date) -> [WorkLogRow] {
        rows.filter { row in
            row.state == state && (state != .done || row.updatedAt.map { now.timeIntervalSince($0) < Self.doneFor } != false)
        }
    }
    /// The newest change the file records: `curatedAt`, its `updatedAt` or any row's `updatedAt`.
    var latestUpdate: Date { ([curatedAt, updatedAt].compactMap { $0 } + rows.compactMap(\.updatedAt)).max() ?? curatedAt }
    func isStale(now: Date) -> Bool { now.timeIntervalSince(latestUpdate) > Self.staleAfter }
    func header(now: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_GB")
        let latest = latestUpdate
        guard isStale(now: now) else {
            formatter.dateFormat = "HH:mm"
            return "Updated \(formatter.string(from: latest)) by Orchestrator"
        }
        formatter.dateFormat = calendar.isDate(latest, inSameDayAs: now) ? "HH:mm" : "d MMM, HH:mm"
        return "Not updated since \(formatter.string(from: latest))"
    }

    struct Unreadable: LocalizedError, Equatable {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    static func decode(_ data: Data) throws -> WorkLog {
        guard let raw = try? JSONSerialization.jsonObject(with: data) else {
            throw Unreadable("The work log is incomplete or damaged.")
        }
        guard let root = raw as? [String: Any] else { throw Unreadable("The work log isn’t in the expected format.") }
        // `version` is the documented key; `schema` is accepted as a synonym.
        guard (root["version"] ?? root["schema"]) as? Int == 1 else {
            throw Unreadable("This version of Orbit can’t read the work log’s format.")
        }
        guard let curatedAt = MissionParser.date(root["curatedAt"]) else {
            throw Unreadable("The work log doesn’t say when it was last updated.")
        }
        guard let values = root["rows"] as? [Any] else { throw Unreadable("The work log has no list of work.") }
        var seen = Set<String>(), log = WorkLog(curatedAt: curatedAt, rows: [], updatedAt: MissionParser.date(root["updatedAt"]))
        for value in values {
            guard let row = row(value), seen.insert(row.id).inserted else { log.skipped += 1; continue }
            log.rows.append(row)
        }
        return log
    }

    private static func row(_ value: Any) -> WorkLogRow? {
        guard let value = value as? [String: Any] else { return nil }
        func text(_ key: String) -> String? {
            let words = (value[key] as? String)?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return words?.isEmpty == false ? words : nil
        }
        guard let id = text("id"), let title = text("title"),
              let state = (value["state"] as? String).flatMap(WorkLogRow.State.init) else { return nil }
        // With nothing for the user to do, it isn't waiting on them.
        let needs = state == .needsYou ? text("needs") : nil
        return WorkLogRow(id: id, title: title, state: state == .needsYou && needs == nil ? .waiting : state, line: text("line") ?? "",
            updatedAt: MissionParser.date(value["updatedAt"]), link: text("link").flatMap(safeLink),
            needs: needs,
            sessions: Set((value["sessions"] as? [Any] ?? [value["session"] as Any]).compactMap { $0 as? String }.filter { !$0.isEmpty }))
    }

    /// The preview link policy, narrowed to web pages: no files, no app schemes, no embedded sign-in.
    static func safeLink(_ raw: String) -> URL? {
        guard let url = MissionPreview.url(raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

/// Reads `~/.claude/pulsar/work-log.json` and nothing else, when the file changes.
@MainActor
final class WorkLogStore: ObservableObject {
    static let shared = WorkLogStore(home: UISnapshotMode.enabled
        ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser)
    nonisolated static let sizeLimit = 1_048_576
    @Published private(set) var log: WorkLog?
    /// Set when the latest file could not be read; `log` then holds the last good list.
    @Published private(set) var problem: String?
    /// False until the file has been read once, found missing or failed.
    @Published private(set) var loaded = false
    let file: URL
    private let home: URL
    private var watcher: WorkLogWatcher?

    init(home: URL) {
        self.home = home
        file = home.appendingPathComponent(".claude/pulsar/work-log.json")
    }

    func start() {
        guard watcher == nil else { return }
        // Read on the watcher's queue; a missing file stays the empty state.
        watcher = WorkLogWatcher(home: home, file: file) { [weak self, file] in
            let loaded = Self.read(file)
            Task { @MainActor in self?.apply(loaded) }
        }
    }

    func reload() { apply(Self.read(file)) }

    enum Loaded: Sendable { case missing, good(WorkLog), bad(String) }
    /// A regular file, never waited on, and never more than the limit.
    nonisolated static func read(_ file: URL) -> Loaded {
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .bad("The work log can’t be opened.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .bad("The work log can’t be opened.") }
        guard info.st_size <= Int64(sizeLimit) else { return .bad("The work log is too large to read.") }
        do {
            let data = try handle.read(upToCount: sizeLimit + 1) ?? Data()
            guard data.count <= sizeLimit else { return .bad("The work log is too large to read.") }
            return .good(try WorkLog.decode(data))
        } catch let error as WorkLog.Unreadable {
            return .bad(error.errorDescription ?? "The work log can’t be read.")
        } catch { return .bad("The work log can’t be opened.") }
    }
    private func apply(_ loaded: Loaded) {
        if !self.loaded { self.loaded = true }
        switch loaded {
        case .missing: publish(nil, nil)
        case .good(let next): publish(next, nil)
        case .bad(let message): publish(log, message)
        }
    }

    private func publish(_ next: WorkLog?, _ message: String?) {
        if log != next { log = next }
        if problem != message { problem = message }
    }
}

/// Watches the folder (for temp-file renames) and the file (for in-place writes).
/// A missing folder is found through its nearest existing parents. No polling.
private final class WorkLogWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Pulsar.workLog", qos: .utility)
    private let home: URL, file: URL
    private let changed: @Sendable () -> Void
    // Confined to queue.
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    /// Nil until the first look, so a log that is missing from the start still reports once.
    private var signature: [Int64]?

    init(home: URL, file: URL, changed: @escaping @Sendable () -> Void) {
        self.home = home; self.file = file; self.changed = changed
        queue.async { [weak self] in self?.arm() }
    }
    deinit { sources.forEach { $0.cancel() } }

    private func arm() {
        sources.forEach { $0.cancel() }
        sources = []
        let folder = file.deletingLastPathComponent()
        var paths = [file, folder]
        // The home and .claude folders change often, so watch them only while the log's folder is missing.
        if !FileManager.default.fileExists(atPath: folder.path) { paths += [folder.deletingLastPathComponent(), home] }
        for path in paths {
            let descriptor = Darwin.open(path.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .extend, .rename, .delete, .revoke], queue: queue)
            source.setCancelHandler { Darwin.close(descriptor) }
            source.setEventHandler { [weak self] in self?.schedule() }
            sources.append(source)
            source.resume()
        }
        // Compare after arming, so a write during re-arming is never missed.
        var info = stat()
        let next = stat(file.path, &info) == 0
            ? [Int64(info.st_ino), Int64(info.st_size), Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)] : []
        if next != signature { signature = next; changed() }
    }

    private func schedule() {
        guard pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pending = nil
            self.arm()
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
}
