import AVFoundation
import Foundation

/// AVAudioPlayer's progressing audio clock is the start signal; launch time is not.
/// The lock also lets application teardown stop audio synchronously.
final class ClockedAudioPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private let player: AVAudioPlayer
    init(url: URL) throws { player = try AVAudioPlayer(contentsOf: url) }
    func start() -> Bool { lock.withLock { player.prepareToPlay(); return player.play() } }
    var elapsed: TimeInterval { lock.withLock { player.currentTime } }
    var isPlaying: Bool { lock.withLock { player.isPlaying } }
    func fadeOut() { lock.withLock { player.setVolume(0, fadeDuration: 0.15) } }
    func stop() { lock.withLock { player.stop() } }
}

/// Pure seam for delayed devices, failed starts and exactly-once presentation.
struct AudioPresentationGate {
    enum Signal: Equatable { case started(at: TimeInterval), fallback, clock(at: TimeInterval) }
    let scheduledAt: TimeInterval
    private(set) var presented = false
    private(set) var observedStart = false
    mutating func update(now: TimeInterval, audioElapsed: TimeInterval) -> Signal? {
        if audioElapsed > 0, !observedStart {
            observedStart = true
            let start = now - audioElapsed
            if presented { return .clock(at: start) }
            presented = true
            return .started(at: start)
        }
        if !presented, now - scheduledAt >= 0.3 {
            presented = true
            return .fallback
        }
        return nil
    }
}
