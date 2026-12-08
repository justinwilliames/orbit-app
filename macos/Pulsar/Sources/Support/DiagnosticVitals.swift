import Foundation
import Darwin

/// Self-only readings keep diagnostics alive with every window closed without
/// waking the session/process-tree readers. At most four small reads per minute.
final class DiagnosticVitals: @unchecked Sendable {
    static let shared = DiagnosticVitals()
    private var timer: DispatchSourceTimer?
    private var previous: ProcessReading?
    private var previousTime: TimeInterval?
    private var exceeded: [String: TimeInterval] = [:]
    private var reported: Set<String> = []
    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "Pulsar.diagnostic-vitals", qos: .utility))
        source.schedule(deadline: .now(), repeating: 15, leeway: .seconds(2))
        source.setEventHandler { [weak self] in self?.sample() }
        timer = source; source.resume()
    }
    private func sample() {
        EventInbox.collect()
        let now = ProcessInfo.processInfo.systemUptime
        guard let current = ProcessTable.read(pid: getpid()) else { return }
        let cpu = HealthMath.cpu(previous: previous?.cpuNanoseconds, current: current.cpuNanoseconds, elapsed: now - (previousTime ?? now))
        let metrics = [("cpu", cpu ?? 0, 2.0), ("memory", Double(current.footprint ?? 0), 400_000_000.0)]
        for (metric, value, threshold) in metrics {
            if value <= threshold { exceeded.removeValue(forKey: metric); reported.remove(metric); continue }
            if exceeded[metric] == nil { exceeded[metric] = now }
            if now - exceeded[metric]! >= 60, reported.insert(metric).inserted {
                LocalEvents.shared.record("health.threshold", surface: "app", target: metric, props: ["value": value, "threshold": threshold, "sustained_seconds": now - exceeded[metric]!])
            }
        }
        previous = current; previousTime = now
    }
    deinit { timer?.cancel() }
}
