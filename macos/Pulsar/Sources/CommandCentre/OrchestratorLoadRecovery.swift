import Foundation
import Network

/// Decides when the Orchestrator page loads again after a failed load.
///
/// Retry used to go through the draft-preserving navigation. After a failed first load the
/// web view has no URL and no composer, and the draft check fails closed, so Retry never
/// loaded anything. Recovery skips that check (a failed document has no draft to keep) and
/// always asks for a fresh load. It also retries on its own: with backoff while the load
/// keeps failing, and straight away when the network path comes back.
@MainActor
final class OrchestratorLoadRecovery {
    enum Trigger: Equatable { case manual, automatic, networkReturned }

    /// Seconds before each automatic attempt; the last value repeats.
    static let backoff: [TimeInterval] = [2, 5, 10, 30, 60]

    private(set) var failed = false
    /// Automatic attempts since the last successful load.
    private(set) var automaticAttempts = 0
    private var generation = 0
    private let load: (Trigger) -> Void
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void

    init(schedule: ((TimeInterval, @escaping @MainActor () -> Void) -> Void)? = nil,
         load: @escaping (Trigger) -> Void) {
        self.load = load
        self.schedule = schedule ?? { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
        }
    }

    /// The page failed to load. Schedules the next automatic attempt.
    func didFail() {
        failed = true
        generation += 1
        let token = generation
        let delay = Self.backoff[min(automaticAttempts, Self.backoff.count - 1)]
        schedule(delay) { [weak self] in
            guard let self, self.failed, self.generation == token else { return }
            self.automaticAttempts += 1
            self.attempt(.automatic)
        }
    }

    /// The page loaded. Cancels any pending attempt and resets the backoff.
    func didSucceed() {
        failed = false
        automaticAttempts = 0
        generation += 1
    }

    /// The person pressed Retry. Always loads, even if an automatic attempt is pending.
    func retry() { attempt(.manual) }

    /// The network path became usable again after being down.
    func networkBecameAvailable() {
        guard failed else { return }
        attempt(.networkReturned)
    }

    private func attempt(_ trigger: Trigger) {
        generation += 1 // a pending automatic attempt is superseded by this one
        load(trigger)
    }
}

/// Reports when the network path goes from unusable to usable. Works on any Mac: it only
/// reads the system's path status, with no host or VPN assumptions.
final class NetworkReturnMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "pulsar.orchestrator.network")
    private var wasSatisfied: Bool?

    init(onReturn: @escaping @MainActor () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            let returned = self.wasSatisfied == false && satisfied
            self.wasSatisfied = satisfied
            if returned { DispatchQueue.main.async { MainActor.assumeIsolated { onReturn() } } }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }
}
