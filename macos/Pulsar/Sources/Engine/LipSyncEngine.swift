import Foundation

@Observable
@MainActor
final class LipSyncEngine {

    private(set) var amplitude: Float = 0
    private(set) var activeVoice: String?
    private(set) var isActive = false

    private var envelope: [Float] = []
    private var visemes: [SpeechViseme] = []
    private var chunkMs: Int = 50
    private var startTime: TimeInterval = 0
    private var smoothedAmp: Float = 0
    private var lastTickTime: TimeInterval = 0
    private var timer: Timer?
    private var paused = false
    private var pauseTime: TimeInterval = 0

    let startDelay: TimeInterval = 0

    func start(voiceName: String, envelope: [Float], chunkMs: Int = 50, elapsed: Double = 0, visemes: [SpeechViseme] = []) {
        stop()
        guard !envelope.isEmpty else { return }
        self.envelope = envelope
        self.visemes = visemes
        self.chunkMs = max(1, chunkMs)
        self.activeVoice = voiceName
        self.smoothedAmp = 0
        self.lastTickTime = 0
        self.startTime = ProcessInfo.processInfo.systemUptime - elapsed
        self.isActive = true
        tick()
        if isActive { startTimer() }
    }

    func synchronize(elapsed: Double) {
        startTime = ProcessInfo.processInfo.systemUptime - elapsed
    }

    func stop() {
        stopTimer()
        paused = false
        pauseTime = 0
        activeVoice = nil
        envelope = []; visemes = []
        smoothedAmp = 0
        amplitude = 0
        isActive = false
        lastTickTime = 0
    }

    func pause() {
        guard !paused, !envelope.isEmpty else { return }
        paused = true
        pauseTime = ProcessInfo.processInfo.systemUptime
        stopTimer()
        amplitude = 0
    }

    func resume() {
        guard paused, !envelope.isEmpty else { return }
        let pauseDuration = ProcessInfo.processInfo.systemUptime - pauseTime
        startTime += pauseDuration
        paused = false
        pauseTime = 0
        lastTickTime = 0
        startTimer()
    }

    // MARK: - Private

    private func startTimer() {
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        sample(elapsed: ProcessInfo.processInfo.systemUptime - startTime)
    }

    /// Deterministic clock seam; production and fixtures sample the same envelope.
    /// One fast attack/release filter, no invented jaw closures or second view filter.
    func sample(elapsed: Double) {
        guard isActive, !paused, elapsed.isFinite, elapsed >= 0 else { return }
        let now = startTime + elapsed
        let dt = lastTickTime > 0 ? max(0, now - lastTickTime) : 1.0 / 60
        lastTickTime = now
        let position = elapsed * 1000 / Double(chunkMs)
        let index = Int(position)
        guard index < envelope.count else { stop(); return }
        let aperture = visemes.first { $0.start <= elapsed && elapsed < $0.end }?.aperture ?? 1
        let raw = max(0, min(1, envelope[index])) * aperture
        if raw < 0.015 { smoothedAmp = 0 } // Silence closes immediately.
        else {
            let tau = raw > smoothedAmp ? 0.008 : 0.012
            smoothedAmp += (raw - smoothedAmp) * Float(1 - exp(-dt / tau))
        }
        amplitude = smoothedAmp
    }
}

/// Shared mouth mapping for SwiftUI portraits and the Canvas map faces.
struct MouthFrames {
    let lower: Int
    let upper: Int
    let blend: Double
    init(amplitude: Float) {
        let position = Double(max(0, min(1, amplitude.isFinite ? amplitude : 0))) * 4
        lower = Int(position.rounded(.down)); upper = min(lower + 1, 4)
        blend = position - Double(lower)
    }
}
