import AVFoundation
import Foundation

/// AVAudioPlayer's progressing audio clock is the start signal; launch time is not.
/// The lock also lets application teardown stop audio synchronously.
final class ClockedAudioPlayer: @unchecked Sendable {
    private let lock = NSLock()
    private let player: AVAudioPlayer
    private let config: PulsarConfig
    private var fading = false
    init(url: URL, config: PulsarConfig = .shared) throws {
        player = try AVAudioPlayer(contentsOf: url)
        self.config = config
    }
    /// Reads the voice volume under the lock, after registration, so a change made while the
    /// line was being prepared is either read here or applied by `setVolume`.
    func start() -> Bool {
        lock.withLock {
            player.volume = Float(config.voiceVolume)
            player.prepareToPlay()
            return player.play()
        }
    }
    var volume: Float { lock.withLock { player.volume } }
    /// Changes the line playing now. A fade-out already under way wins.
    func setVolume(_ value: Double) { lock.withLock { if !fading { player.volume = Float(value) } } }
    var elapsed: TimeInterval { lock.withLock { player.currentTime } }
    var isPlaying: Bool { lock.withLock { player.isPlaying } }
    func fadeOut() { lock.withLock { fading = true; player.setVolume(0, fadeDuration: 0.15) } }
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
