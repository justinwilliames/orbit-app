import Foundation
import Darwin

/// Which sessions Pulsar may read: those active in the last seven days, plus four
/// exceptions. `SessionFileIndex` asks this once, so every reader of the index shares it.
///
/// A session exactly seven days old is still in; anything older is out. Exceptions at any
/// age: a running process, the two seats, a pinned session, and the target of an open ask
/// that waits on the user.
final class SessionRecency: @unchecked Sendable {
    static let window: TimeInterval = 7 * 86_400
    static let standard = SessionRecency(home: FileManager.default.homeDirectoryForCurrentUser)

    let clock: @Sendable () -> Date
    private let sources: [(URL, @Sendable (Data) -> Set<String>?)]
    private let lock = NSLock()
    private struct Stamp: Equatable { var inode: UInt64 = 0, size: Int64 = -1, seconds = 0, nanos = 0 }
    private var stamps: [Stamp?]
    private var fileRefs: [Set<String>]
    private var running: [String: Set<String>] = [:]
    private var kept = Set<String>()
    private var keptCLIs = Set<String>()
    private var dormant = Set<String>()
    private var recentTranscripts: [String: Set<String>] = [:]
    private var version: UInt64 = 1

    init(home: URL, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
        sources = [
            (home.appendingPathComponent(".claude/command-centre.json"), Self.seats),
            (home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json"), Self.pins),
            (home.appendingPathComponent(".claude/pulsar/asks.json"), Self.asks)
        ]
        stamps = Array(repeating: nil, count: sources.count)
        fileRefs = Array(repeating: [], count: sources.count)
    }

    /// Files whose change can add or remove an exception.
    var exceptionPaths: Set<String> { Set(sources.map { $0.0.resolvingSymlinksInPath().path }) }

    static func bare(_ id: String) -> String { id.hasPrefix("local_") ? String(id.dropFirst(6)) : id }
    func inWindow(_ date: Date) -> Bool { clock().timeIntervalSince(date) <= Self.window }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    private static func seats(_ data: Data) -> Set<String>? {
        guard let raw = object(data) else { return nil }
        return Set(["chiefOfStaffSessionId", "commandCentreSessionId"].compactMap { raw[$0] as? String })
    }
    /// The desktop app's pin list. `dframe-local-slice.pinnedOrder` only remembers positions and
    /// keeps entries that are no longer pinned, so it is not evidence of a pin.
    private static func pins(_ data: Data) -> Set<String>? {
        guard let raw = object(data) else { return nil }
        let prefs = (raw["preferences"] as? [String: Any])?["epitaxyPrefs"] as? [String: Any]
        return Set((prefs?["starred-local-code-sessions"] as? [String] ?? []).map {
            $0.hasPrefix("code:") ? String($0.dropFirst(5)) : $0
        })
    }
    private static func asks(_ data: Data) -> Set<String>? {
        // One malformed ask must not lose the others' sessions.
        guard let raw = object(data), raw["schema"] as? Int == 2, let rows = raw["asks"] as? [Any] else { return nil }
        // Only objects can be asks; serialising anything else raises an exception.
        let asks = rows.compactMap { $0 as? [String: Any] }.compactMap { row in
            (try? JSONSerialization.data(withJSONObject: row)).flatMap { try? JSONDecoder().decode(InboxAsk.self, from: $0) }
        }
        return Set(asks.filter(\.needsYou).flatMap { [$0.target.session_local_id, $0.target.cli_session_id].compactMap { $0 } })
    }

    /// Re-reads an exception file only when its stamp changed. An unreadable file keeps its last answer.
    @discardableResult
    func reloadExceptions() -> UInt64 {
        lock.withLock {
            var changed = false
            for (i, source) in sources.enumerated() {
                var info = stat()
                let stamp = stat(source.0.path, &info) == 0
                    ? Stamp(inode: info.st_ino, size: Int64(info.st_size), seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec) : Stamp()
                guard stamp != stamps[i] else { continue }
                stamps[i] = stamp
                let refs = stamp == Stamp() ? [] : (try? Data(contentsOf: source.0)).flatMap(source.1)
                if let refs, refs != fileRefs[i] { fileRefs[i] = refs; changed = true }
            }
            if changed { rebuild() }
            return version
        }
    }
    private func rebuild() {
        let next = Set((fileRefs + running.values).flatMap { $0 }.filter { !$0.isEmpty }.map(Self.bare))
        if next != kept { kept = next; version &+= 1 }
    }
    /// Sessions with a live process, as one source currently sees them.
    func setRunning(_ refs: Set<String>, from source: String) {
        lock.withLock {
            guard running[source] != refs else { return }
            running[source] = refs; rebuild()
        }
    }
    var currentVersion: UInt64 { lock.withLock { version } }
    var keptRefs: Set<String> { lock.withLock { kept } }
    func isKept(_ ids: [String?]) -> Bool { lock.withLock { ids.contains { $0.map { kept.contains(Self.bare($0)) || keptCLIs.contains($0) } == true } } }
    /// Bare ids and CLI ids that belong to an exception.
    var keptTranscriptIDs: Set<String> { lock.withLock { kept.union(keptCLIs) } }
    var dormantCLIs: Set<String> { lock.withLock { dormant } }

    /// The desktop index reports which CLI ids belong to exceptions and to out-of-window records.
    func publish(keptCLIs nextKept: Set<String>, dormant nextDormant: Set<String>) {
        lock.withLock {
            guard nextKept != keptCLIs || nextDormant != dormant else { return }
            keptCLIs = nextKept; dormant = nextDormant; version &+= 1
        }
    }
    /// A transcript index reports files modified inside the window. Only a file owned by an
    /// out-of-window record can change that record's answer.
    func transcript(_ path: String, cli: String, recent: Bool, touched: Bool) {
        lock.withLock {
            let had = recentTranscripts[cli]?.contains(path) == true
            if recent { recentTranscripts[cli, default: []].insert(path) }
            else if had {
                recentTranscripts[cli]?.remove(path)
                if recentTranscripts[cli]?.isEmpty == true { recentTranscripts[cli] = nil }
            }
            if dormant.contains(cli), recent, touched || !had { version &+= 1 }
        }
    }
    func recentTranscriptPaths(_ cli: String) -> Set<String> { lock.withLock { recentTranscripts[cli] ?? [] } }
}

/// Files a reader really opened to parse since the last drain.
final class SessionReads: @unchecked Sendable {
    struct Count: Equatable, Sendable { var records = 0; var transcripts = 0 }
    private let lock = NSLock()
    private var records = Set<String>(), transcripts = Set<String>()
    func record(_ path: String) { lock.withLock { _ = records.insert(path) } }
    func transcript(_ path: String) { lock.withLock { _ = transcripts.insert(path) } }
    func drain() -> Count {
        lock.withLock {
            defer { records.removeAll(keepingCapacity: true); transcripts.removeAll(keepingCapacity: true) }
            return Count(records: records.count, transcripts: transcripts.count)
        }
    }
}

/// The three top-level fields that decide whether a desktop record is worth parsing.
/// Reads 4 KB steps, stops once all three are seen, and never goes past 64 KB. Nothing is kept
/// but the three values.
struct SessionRecordPeek {
    static let step = 4_096, limit = 65_536
    var sessionID: String?
    var cliID: String?
    var activity: Date?

    init?(path: String) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var depth = 0, inString = false, escaped = false, expectsKey = false
        var key = "", token: [UInt8] = [], number: [UInt8] = []
        func wanted(_ value: String) -> Bool { value == "sessionId" || value == "cliSessionId" || value == "lastActivityAt" }
        func endValue() {
            if key == "lastActivityAt", activity == nil, let value = Double(String(decoding: number, as: UTF8.self)),
               // Milliseconds only. Anything before 2001 is another unit or a placeholder.
               value >= 1_000_000_000_000 { activity = Date(timeIntervalSince1970: value / 1000) }
            key = ""; number.removeAll(keepingCapacity: true)
        }
        var total = 0
        var buffer = [UInt8](repeating: 0, count: Self.step)
        while total < Self.limit {
            let count = read(fd, &buffer, Self.step)
            guard count > 0 else { return }
            total += count
            for byte in buffer[0..<count] {
                if inString {
                    if escaped { escaped = false; if depth == 1 { token.append(byte) } }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 {
                        inString = false
                        guard depth == 1 else { continue }
                        if expectsKey { key = String(decoding: token, as: UTF8.self); expectsKey = false }
                        else if key == "sessionId", sessionID == nil { sessionID = String(decoding: token, as: UTF8.self) }
                        else if key == "cliSessionId", cliID == nil { cliID = String(decoding: token, as: UTF8.self) }
                    } else if depth == 1, token.count < 256 { token.append(byte) }
                    continue
                }
                switch byte {
                case 0x22: inString = true; token.removeAll(keepingCapacity: true)
                case 0x7B, 0x5B: depth += 1; if byte == 0x7B && depth == 1 { expectsKey = true }
                case 0x7D, 0x5D:
                    if depth == 1 { endValue(); return }
                    depth -= 1
                case 0x2C where depth == 1:
                    endValue(); expectsKey = true
                    if sessionID != nil, cliID != nil, activity != nil { return }
                case 0x30...0x39, 0x2B, 0x2D, 0x2E, 0x45, 0x65:
                    if depth == 1, !expectsKey, wanted(key) { number.append(byte) }
                default: break
                }
            }
        }
    }
}
