import Foundation

/// The one way Pulsar sleeps inside a Task. `Task.sleep(for:)` (the Duration and clock
/// overload) aborted the app with swift_task_dealloc ("freed pointer was not the last
/// allocation") in view-created tasks — twice in smoke tests on 1 Dec 2026. The nanoseconds
/// overload never did. A test fails if `Task.sleep(for:` appears anywhere in Sources.
enum SafeSleep {
    static func sleep(_ duration: Duration) async throws {
        let (seconds, attoseconds) = duration.components
        let nanos = max(0, seconds) * 1_000_000_000 + max(0, attoseconds) / 1_000_000_000
        try await sleep(nanoseconds: UInt64(nanos))
    }

    static func sleep(nanoseconds value: UInt64) async throws {
        try await Task<Never, Never>.sleep(nanoseconds: value)
    }
}
