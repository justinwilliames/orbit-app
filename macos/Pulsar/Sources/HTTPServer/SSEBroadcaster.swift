import Foundation

actor SSEBroadcaster: SSEBroadcasterProtocol {
    private var continuations: [UUID: AsyncStream<String>.Continuation] = [:]

    var clientCount: Int { continuations.count }

    func makeStream() -> AsyncStream<String> {
        let id = UUID()
        // Bound each client to 64 events. A full buffer closes the stream below:
        // reconnect replays a full reset, preserving correctness of session diffs.
        return AsyncStream<String>(bufferingPolicy: .bufferingNewest(64)) { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [id] _ in
                Task {
                    await self.removeContinuation(id: id)
                }
            }
        }
    }

    func broadcast(event: String, json: String) async {
        let payload = "event: \(event)\ndata: \(json)\n\n"
        var overflowed: [UUID] = []
        for (id, continuation) in continuations {
            if case .dropped = continuation.yield(payload) {
                // Session diffs must be lossless. Close a lagging stream so its
                // reconnect obtains a full reset rather than keeping missing rows.
                continuation.finish(); overflowed.append(id)
            }
        }
        for id in overflowed { continuations[id] = nil }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}
