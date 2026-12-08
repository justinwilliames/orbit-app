import Foundation
import OSLog

/// Local diagnostics only. Producers enqueue bounded metadata; encoding and IO belong
/// to the utility queue. No request payload, message, path or credential belongs here.
final class LocalEvents: @unchecked Sendable {
    static let shared: LocalEvents = {
        let env = ProcessInfo.processInfo.environment
        let isTest = ProcessInfo.processInfo.arguments.contains { $0.contains(".xctest") } || env["XCTestConfigurationFilePath"] != nil
        if isTest || UISnapshotMode.enabled {
            return LocalEvents(directory: UISnapshotMode.isolatedHome.appendingPathComponent("events"), mirror: false)
        }
        if let storage = env["PULSAR_STORAGE"] { return LocalEvents(directory: URL(fileURLWithPath: storage), mirror: false) }
        return LocalEvents()
    }()
    static let build = Bundle.main.object(forInfoDictionaryKey: "PulsarGitCommit") as? String ?? PulsarBuild.commit
    private let queue = DispatchQueue(label: "team.yourorbit.Pulsar.events", qos: .utility)
    private let lock = NSLock()
    private var pending: [[String: Any]] = []
    private var scheduled = false
    private var dropped = 0
    private var samples: [String: TimeInterval] = [:]
    private let directory: URL
    private let clock: () -> Date
    private let mirror: Bool
    private var day: String?
    private var bytes = 0
    private var capped = false
    private var lastDrainSucceeded = true
    private let maximumBytes: Int
    private let logger = Logger(subsystem: "team.yourorbit.Pulsar", category: "events")
    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulsar"),
         maximumBytes: Int = 8 * 1024 * 1024, mirror: Bool = true, clock: @escaping () -> Date = Date.init) {
        self.directory = directory; self.maximumBytes = maximumBytes; self.mirror = mirror; self.clock = clock
    }
    static func sensitive(_ key: String) -> Bool {
        let key = key.lowercased()
        return ["token", "api_key", "apikey", "credential", "secret", "cookie", "password", "authorization", "transcript", "content", "audio", "filename", "url", "brief", "prompt"].contains { key.contains($0) }
    }
    static func redact(_ value: Any, key: String = "", depth: Int = 0) -> Any {
        var remaining = 64
        return redactValue(value, key: key, depth: depth, remaining: &remaining)
    }
    private static func redactValue(_ value: Any, key: String, depth: Int, remaining: inout Int) -> Any {
        if sensitive(key) { return "[redacted]" }
        guard depth < 5, remaining > 0 else { return "[truncated]" }
        remaining -= 1
        if let object = value as? [String: Any] {
            var result: [String: Any] = [:]
            for key in object.keys.sorted().prefix(24) where remaining > 0 {
                result[String(key.prefix(80))] = redactValue(object[key]!, key: key, depth: depth + 1, remaining: &remaining)
            }
            return result
        }
        if let array = value as? [Any] {
            var result: [Any] = []
            for item in array.prefix(24) where remaining > 0 { result.append(redactValue(item, key: "", depth: depth + 1, remaining: &remaining)) }
            return result
        }
        if let string = value as? String { return String(string.prefix(256)) }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number : NSNull() }
        if value is NSNull { return value }
        return "[unsupported]"
    }
    func record(_ name: String, surface: String, target: String? = nil, props: [String: Any] = [:], sampleEvery: TimeInterval = 0, at timestamp: Date? = nil, build: String? = nil) {
        let now = timestamp ?? clock()
        lock.lock()
        if sampleEvery > 0 {
            let key = name + ":" + surface
            if now.timeIntervalSince1970 - (samples[key] ?? -.infinity) < sampleEvery { lock.unlock(); return }
            if samples.count < 128 || samples[key] != nil { samples[key] = now.timeIntervalSince1970 }
        }
        guard pending.count < 512 else { dropped += 1; lock.unlock(); return }
        // Redact before retaining anything; bounded props keep producer cost predictable.
        pending.append(["ts": now.timeIntervalSince1970, "build": String((build ?? Self.build).prefix(64)), "name": String(name.prefix(96)),
                        "surface": String(surface.prefix(96)), "target": target.map { String($0.prefix(128)) } ?? "",
                        "props": Self.redact(props)])
        let needsSchedule = !scheduled; scheduled = true
        lock.unlock()
        if needsSchedule { queue.asyncAfter(deadline: .now() + 0.2) { self.drain() } }
    }
    /// Test/termination seam. Normal UI actions never wait for the writer.
    @discardableResult func flush() -> Bool { queue.sync { drain(); return lastDrainSucceeded } }
    private func drain() {
        lock.lock()
        var batch = pending; pending.removeAll(keepingCapacity: true)
        let lost = dropped; dropped = 0; scheduled = false
        lock.unlock()
        if lost > 0 { batch.append(["ts": clock().timeIntervalSince1970, "build": Self.build, "name": "events.dropped", "surface": "diagnostics", "target": "", "props": ["count": lost]]) }
        guard !batch.isEmpty else { return }
        lastDrainSucceeded = true
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent("events.jsonl")
            let formatter = DateFormatter(); formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"
            let today = formatter.string(from: clock())
            if day != today {
                let attributes = try? fm.attributesOfItem(atPath: file.path)
                let previous = day ?? (attributes?[.modificationDate] as? Date).map { formatter.string(from: $0) }
                if let previous, previous != today, fm.fileExists(atPath: file.path) {
                    let archive = directory.appendingPathComponent("events-\(previous).jsonl")
                    // The single-instance guard ensures one app writer. Preserve existing archives.
                    if !fm.fileExists(atPath: archive.path) { try fm.moveItem(at: file, to: archive) }
                    else {
                        let size = ((try? fm.attributesOfItem(atPath: archive.path)[.size]) as? NSNumber)?.intValue ?? maximumBytes
                        if size < maximumBytes {
                            let source = try FileHandle(forReadingFrom: file); defer { try? source.close() }
                            let target = try FileHandle(forWritingTo: archive); defer { try? target.close() }
                            try target.seekToEnd()
                            // Copy complete records only, within the daily budget.
                            let data = try source.read(upToCount: maximumBytes - size) ?? Data()
                            if let end = data.lastIndex(of: 10) { try target.write(contentsOf: data[...end]) }
                        }
                        try fm.removeItem(at: file)
                    }
                }
                day = today; capped = false
                bytes = ((try? fm.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.intValue ?? 0
                let cutoff = formatter.string(from: clock().addingTimeInterval(-13 * 86400))
                for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    let name = url.lastPathComponent
                    if name.hasPrefix("events-"), name.hasSuffix(".jsonl") {
                        let stamp = String(name.dropFirst(7).dropLast(6))
                        if formatter.date(from: stamp) != nil && stamp < cutoff { try fm.removeItem(at: url) }
                    }
                }
            }
            var output = Data()
            for event in batch {
                var line = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]); line.append(10)
                guard bytes + output.count + line.count <= maximumBytes else {
                    if !capped { logger.notice("Daily local event limit reached"); capped = true }
                    continue
                }
                output.append(line)
                if mirror, let text = String(data: line, encoding: .utf8) { logger.info("\(text, privacy: .public)") }
            }
            guard !output.isEmpty else { return }
            if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: output); bytes += output.count
        } catch { lastDrainSucceeded = false; logger.error("Local event write failed") }
    }
}

enum EventAction {
    static func perform(_ id: String, surface: String, target: String? = nil, events: LocalEvents = .shared, action: () -> Void) {
        events.record("action", surface: surface, target: target, props: ["action_id": id])
        action()
    }
}
