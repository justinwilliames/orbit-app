import Foundation
import Darwin

struct HealthPoint: Sendable { var time: TimeInterval; var value: Double? }
struct HealthRing: Sendable {
    private var storage = [HealthPoint?](repeating: nil, count: 300)
    private var cursor = 0
    mutating func append(_ point: HealthPoint) { storage[cursor] = point; cursor = (cursor + 1) % 300 }
    func points(now: TimeInterval) -> [HealthPoint] { (0..<300).compactMap { storage[(cursor + $0) % 300] }.filter { $0.time >= now - 600 } }
}
struct HealthProcess: Identifiable, Equatable, Sendable {
    var reading: ProcessReading
    var cpu: Double?
    var session: String?
    var runaway: Bool
    var id: String { "\(reading.pid):\(reading.identity)" }
    var confirmation: String { UserFacingText.line("Stop \(reading.name)?", fallback: "Stop this process?") }
}
struct HealthSnapshot: Sendable {
    var time: TimeInterval = 0
    var pulsarCPU: Double?
    var pulsarFootprint: UInt64?
    var pulsarGPU: Double?
    var macCPU: Double?
    var raw: HealthRawReading?
    var processes: [HealthProcess] = []
    var history: [String: HealthRing] = [:]
    var alerts: [String] = []
    var selfSample: [String] = []
    var usage: [String] = []
    var sampleCount = 0
}
struct HealthMath: Sendable {
    private var previous: HealthRawReading?
    private var overSince: [String: TimeInterval] = [:]
    private(set) var snapshot = HealthSnapshot()
    static func cpu(previous: UInt64?, current: UInt64?, elapsed: Double) -> Double? {
        guard let previous, let current, current >= previous, elapsed > 0 else { return nil }
        return Double(current - previous) / 1_000_000_000 / elapsed * 100
    }
    static func hostCPU(previous: [UInt64]?, current: [UInt64]?) -> Double? {
        guard let previous, let current, previous.count == 4, current.count == 4, zip(previous, current).allSatisfy({ $1 >= $0 }) else { return nil }
        let delta = zip(previous, current).map { $1 - $0 }, total = delta.reduce(0, +)
        return total > 0 ? Double(total - delta[Int(CPU_STATE_IDLE)]) / Double(total) * 100 : nil
    }
    static func session(pid: Int, table: [Int: ProcessReading], owners: [Int: String]) -> String? {
        var current = pid, visited = Set<Int>()
        while current > 1, visited.insert(current).inserted {
            if let session = owners[current] { return session }
            guard let parent = table[current]?.parent else { break }
            current = parent
        }
        return nil
    }
    private mutating func sustained(_ key: String, exceeded: Bool, now: Double, duration: Double) -> Bool {
        guard exceeded else { overSince.removeValue(forKey: key); return false }
        if overSince[key] == nil { overSince[key] = now }
        return now - overSince[key]! >= duration
    }
    mutating func ingest(_ reading: HealthRawReading, pulsarPID: Int, owners: [Int: String] = [:]) -> HealthSnapshot {
        let elapsed = previous.map { reading.time - $0.time } ?? 0
        if elapsed > 30 || elapsed < 0 { overSince.removeAll() }
        let old = Dictionary((previous?.processes ?? []).map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let table = Dictionary(reading.processes.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        func cpu(_ process: ProcessReading) -> Double? {
            guard old[process.pid]?.identity == process.identity else { return nil }
            return Self.cpu(previous: old[process.pid]?.cpuNanoseconds, current: process.cpuNanoseconds, elapsed: elapsed)
        }
        let own = table[pulsarPID]
        snapshot.time = reading.time; snapshot.raw = reading
        snapshot.pulsarCPU = own.flatMap(cpu); snapshot.pulsarFootprint = own?.footprint; snapshot.pulsarGPU = reading.pulsarGPU
        snapshot.macCPU = Self.hostCPU(previous: previous?.hostTicks, current: reading.hostTicks)
        snapshot.alerts = []
        if sustained("cpu", exceeded: (snapshot.pulsarCPU ?? 0) > 2, now: reading.time, duration: 60) {
            snapshot.alerts.append(String(format: "Pulsar is using %.1f%% CPU", snapshot.pulsarCPU ?? 0))
        }
        if sustained("memory", exceeded: (own?.footprint ?? 0) > 400_000_000, now: reading.time, duration: 60) {
            snapshot.alerts.append("Pulsar is using \(SystemHealthFormat.bytes(own?.footprint)) footprint")
        }
        snapshot.processes = reading.processes.filter(\.isAgent).map { process in
            let value = cpu(process), key = "runaway:\(process.pid):\(process.identity)"
            let busy = sustained(key, exceeded: (value ?? 0) > 90, now: reading.time, duration: 300)
            return HealthProcess(reading: process, cpu: value, session: Self.session(pid: process.pid, table: table, owners: owners), runaway: busy || (process.footprint ?? 0) > 2_000_000_000)
        }.sorted { ($0.cpu ?? -1) > ($1.cpu ?? -1) }
        let alive = Set(snapshot.processes.map { "runaway:\($0.reading.pid):\($0.reading.identity)" })
        overSince = overSince.filter { !$0.key.hasPrefix("runaway:") || alive.contains($0.key) }
        let values: [String: Double?] = ["pulsarCPU": snapshot.pulsarCPU, "footprint": snapshot.pulsarFootprint.map { Double($0) }, "macCPU": snapshot.macCPU, "pressure": reading.pressure.map { Double($0) }, "gpu": reading.gpu, "memoryUsed": reading.memoryUsed.map { Double($0) }, "pulsarGPU": reading.pulsarGPU]
        for (key, value) in values { snapshot.history[key, default: HealthRing()].append(HealthPoint(time: reading.time, value: value)) }
        snapshot.sampleCount += 1; previous = reading
        return snapshot
    }
}

enum HealthSamplingMode: Equatable, Sendable {
    case visible, hidden, stopped
    var interval: UInt64? { switch self { case .visible: return 5_000_000_000; case .hidden: return nil; case .stopped: return nil } }
}
/// The sole health sampling loop. Configuration cancels the previous generation before starting another.
actor SystemHealthSampler {
    static let shared = SystemHealthSampler()
    private var math = HealthMath()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private(set) var mode = HealthSamplingMode.stopped
    private var owners: [Int: String] = [:]
    private var lastUsageRead = -Double.infinity
    private var usage: [String] = []
    private var lastSelfSample = -Double.infinity
    private var selfSample: [String] = []
    private var reportedAlerts: [String] = []
    private let read: @Sendable () -> HealthRawReading
    private let lookup: @Sendable (Int32) -> ProcessReading?
    private let signal: @Sendable (Int32) -> Bool
    private let usageLines: @Sendable () -> [String]
    init(read: @escaping @Sendable () -> HealthRawReading = { SystemHealthReader.read() },
         lookup: @escaping @Sendable (Int32) -> ProcessReading? = { ProcessTable.read(pid: $0) },
         signal: @escaping @Sendable (Int32) -> Bool = { Darwin.kill($0, SIGTERM) == 0 },
         usage: @escaping @Sendable () -> [String] = { SystemHealthSampler.usageLines() }) {
        self.read = read; self.lookup = lookup; self.signal = signal; self.usageLines = usage
    }
    /// Every account's session and weekly use from Claude Code's status line,
    /// then the Codex line from already-reported CLI status.
    static func usageLines(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date()) -> [String] {
        AccountUsage.healthLines(home: home, now: now) + HealthUsageCache.shared.lines(accounts: [], now: now)
    }
    func configure(_ mode: HealthSamplingMode, publish: @escaping @MainActor @Sendable (HealthSnapshot) -> Void) {
        guard self.mode != mode else { return }
        task?.cancel(); generation = UUID(); self.mode = mode
        guard let interval = mode.interval else { task = nil; return }
        let token = generation
        task = Task { [weak self] in
            for await _ in await LiveLayerClock.shared.ticks(every: Int(interval / 1_000_000_000)) {
                guard !Task.isCancelled else { return }
                guard let self, let result = await self.sample(generation: token) else { return }
                guard !Task.isCancelled else { return }
                await publish(result)
            }
        }
    }
    func setOwners(_ owners: [Int: String]) { self.owners = owners }
    private func sample(generation token: UUID) -> HealthSnapshot? {
        guard token == generation else { return nil }
        let raw = read()
        if raw.time - lastUsageRead >= 60 || raw.time < lastUsageRead {
            usage = usageLines()
            lastUsageRead = raw.time
        }
        var result = math.ingest(raw, pulsarPID: Int(getpid()), owners: owners)
        result.usage = usage
        if result.alerts.isEmpty { selfSample = []; lastSelfSample = -.infinity }
        else if raw.time - lastSelfSample >= 300 {
            // A main-thread stack is evidence, not a claim that the CPU cost is
            // on that thread. Full profiling would be too costly for this module.
            selfSample = Array((MainThreadWatchdog.shared.cheapSelfSample() ?? []).prefix(12))
            lastSelfSample = raw.time
        }
        if result.alerts != reportedAlerts {
            if !result.alerts.isEmpty {
                let evidence: [String: Any] = ["event": "system_health", "alerts": result.alerts, "sample": selfSample]
                let home = UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser
                OrchestratorFeed.append(evidence, to: "health-alerts.jsonl", home: home)
                OrchestratorFeed.append(evidence, home: home)
            }
            reportedAlerts = result.alerts
        }
        result.selfSample = selfSample
        return result
    }
    func current() -> HealthSnapshot { math.snapshot }
    /// Called exclusively after the named confirmation is accepted. Revalidate PID identity.
    func stop(_ process: HealthProcess, confirmed: Bool) -> Bool {
        guard confirmed, process.reading.pid > 1, process.reading.pid != Int(getpid()),
              let current = lookup(Int32(process.reading.pid)), current.identity == process.reading.identity,
              current.name == process.reading.name else { return false }
        return signal(Int32(process.reading.pid))
    }
}

enum SystemHealthFormat {
    static func bytes(_ value: UInt64?) -> String { value.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .decimal) } ?? "Unavailable" }
    static func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0) } ?? "Unavailable" }
}
