import Foundation

/// Coalesces slow telemetry/identity polls onto one clock. Never drives session
/// refreshes: consumers must establish a changed input or an elapsed deadline.
actor LiveLayerClock {
    static let shared = LiveLayerClock()
    private struct Subscriber {
        var every: Int
        var continuation: AsyncStream<Date>.Continuation
    }
    private var subscribers: [UUID: Subscriber] = [:]
    private var task: Task<Void, Never>?
    private var tick = 0

    func ticks(every seconds: Int) -> AsyncStream<Date> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[id] = Subscriber(every: max(1, seconds), continuation: continuation)
            continuation.yield(Date())
            continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
            if task == nil {
                task = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await SafeSleep.sleep(nanoseconds: 1_000_000_000) } catch { return }
                        guard let self else { return }
                        await self.advance()
                    }
                }
            }
        }
    }
    private func advance() {
        tick += 1
        let now = Date()
        for subscriber in subscribers.values where tick % subscriber.every == 0 {
            subscriber.continuation.yield(now)
        }
    }
    private func remove(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty { task?.cancel(); task = nil; tick = 0 }
    }
}
