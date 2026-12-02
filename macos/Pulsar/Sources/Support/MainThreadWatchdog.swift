import Foundation
import HangBacktrace

struct CapturedHang: Codable, Sendable {
    var time: Date
    var stallSeconds: Double
    var mainThreadStack: [String]
    var buildCommit: String
    var kind = "hang"
}

/// A monotonic background heartbeat; one report per stall, rearmed on recovery.
final class MainThreadWatchdog: @unchecked Sendable {
    static let shared = MainThreadWatchdog()
    private let lock = NSLock()
    private let captureLock = NSLock()
    private let clock: () -> UInt64
    private var acknowledged: UInt64
    private var pending = false
    private var reported = false
    private var timer: DispatchSourceTimer?
    private let destination: URL
    private let commit: String
    private let onHang: ((Double, [String]) -> Void)?
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         commit: String = LocalEvents.build,
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         onHang: ((Double, [String]) -> Void)? = nil) {
        self.onHang = onHang
        self.clock = clock; acknowledged = clock()
        destination = home.appendingPathComponent(".claude/pulsar/crashes")
        self.commit = commit
    }
    /// Must be installed from the main thread, never a test's worker thread.
    func start() {
        precondition(Thread.isMainThread)
        guard timer == nil else { return }
        pulsar_watch_main_thread()
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Pulsar.main-watchdog", qos: .utility))
        source.schedule(deadline: .now() + 0.25, repeating: 0.25)
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source; source.resume()
    }
    func stop() { timer?.cancel(); timer = nil }
    func tick() {
        lock.lock()
        let elapsed = Double(clock() - acknowledged) / 1_000_000_000
        let capture = elapsed > 2 && !reported
        if capture { reported = true }
        let ping = !pending
        if ping { pending = true }
        lock.unlock()
        if ping {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.acknowledged = self.clock()
                self.pending = false; self.reported = false
                self.lock.unlock()
            }
        }
        if capture {
            let stack = cheapSelfSample() ?? ["Main-thread backtrace unavailable (signal blocked or already owned)"]
            onHang?(elapsed, stack)
            do { _ = try write(stallSeconds: elapsed, stack: Array(stack.prefix(12))) }
            catch { NSLog("[Pulsar] hang capture failed: %@", error.localizedDescription) }
        }
    }
    /// Reuse the installed, prewarmed in-process capture. Never compete with another
    /// capture or install a signal handler from the sampler's worker thread.
    func cheapSelfSample() -> [String]? {
        guard captureLock.try() else { return nil }
        defer { captureLock.unlock() }
        var buffer = [CChar](repeating: 0, count: 65_536)
        guard pulsar_capture_main_stack(&buffer, buffer.count) > 0 else { return nil }
        return String(cString: buffer).split(separator: "\n").map(String.init)
    }
    @discardableResult func write(stallSeconds: Double, stack: [String], now: Date = Date()) throws -> URL {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = destination.appendingPathComponent("\(Int(now.timeIntervalSince1970 * 1000))-hang.json")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(CapturedHang(time: now, stallSeconds: stallSeconds, mainThreadStack: stack, buildCommit: commit)).write(to: file, options: .atomic)
        LocalEvents.shared.record("health.hang", surface: "app", props: ["seconds": stallSeconds, "stack": Array(stack.prefix(12))])
        return file
    }
    deinit { timer?.cancel() }
}
