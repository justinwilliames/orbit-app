import Foundation

/// Time and repeating wakeups travel together so animation can be driven by a
/// player, a run loop, or a manually advanced timeline without changing sampling.
@MainActor
struct AnimationTimeline {
    var now: () -> Date
    var uptime: () -> TimeInterval
    var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    static let live = AnimationTimeline(now: Date.init, uptime: { ProcessInfo.processInfo.systemUptime }, schedule: { interval, tick in
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    })
}
