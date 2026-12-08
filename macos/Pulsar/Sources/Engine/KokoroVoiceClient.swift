import Foundation
import Kokoro
import MLX

/// On-device neural TTS via Kokoro-82M (Apache-2.0), running through MLX on the
/// Apple Silicon GPU. One shared model serves the whole cast.
///
/// Threading — READ THIS BEFORE EDITING. `KPipeline.synthesize` is SYNCHRONOUS
/// and CPU/GPU-heavy (hundreds of ms). Calling it from a `Task.detached` parks a
/// cooperative-pool thread for the whole synth, which is the exact pool-exhaustion
/// stall NativeVoiceClient's `terminationHandler` comment documents. Every synth
/// therefore runs on `synthQueue`, a dedicated serial queue OFF the cooperative
/// pool, bridged back with a continuation. Serial is deliberate: one MLX pipeline,
/// one GPU stream, and Pulsar speaks one line at a time anyway.
enum KokoroVoiceClient {

    /// Kokoro's native output rate. Fixed by the model.
    static let sampleRate = 24_000

    /// Speech speed multiplier. Kokoro's `speed` is not word-per-minute; 1.0 is
    /// the model's natural pace and reads close to NativeVoiceClient's 168 wpm.
    static let defaultSpeed: Float = 1.0

    static var droneVoices: [String: String] {
        Dictionary(uniqueKeysWithValues: DroneRegistry.drones.filter { $0.category != "pulsar" }.map { ($0.category, $0.kokoroVoice) })
    }
    static var pulsarVoice: String { DroneRegistry.speaker(for: "pulsar").kokoroVoice }
    static var requiredVoices: [String] { DroneRegistry.drones.map(\.kokoroVoice).sorted() }
    static var englishVoices: [String] { VoiceDownloader.availableVoices.filter { $0.hasPrefix("af_") || $0.hasPrefix("am_") || $0.hasPrefix("bf_") || $0.hasPrefix("bm_") } }
    static func voice(forAgent category: String?) -> String {
        let speaker = DroneRegistry.speaker(for: category)
        let override = PulsarConfig.shared.voiceOverride(for: speaker.category)
        return resolvedVoice(forAgent: category, override: override, personasEnabled: PulsarConfig.shared.personasEnabled)
    }
    static func resolvedVoice(forAgent category: String?, override: String?, personasEnabled: Bool = true) -> String {
        if !personasEnabled { return pulsarVoice }
        let speaker = DroneRegistry.speaker(for: category)
        guard let override, englishVoices.contains(override) else { return speaker.kokoroVoice }
        return override
    }
    static func isVoiceInstalled(_ voice: String) -> Bool {
        let url = ConvertedWeightsManifest(directory: modelDirectory).voicesDirectoryURL.appendingPathComponent("\(voice).npy")
        return ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
    }

    /// Can this machine run Kokoro at all? MLX is Apple-Silicon-only, so on an
    /// Intel Mac the engine must be HIDDEN rather than merely disabled — offering a
    /// 315MB download that can never work is worse than not offering it.
    static var isSupported: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    // MARK: - Model location

    /// Where the weights live. Deliberately NOT `VoiceDownloader.defaultCacheDirectory()`
    /// (`~/Library/Caches/Kokoro`): macOS purges Caches under disk pressure, which
    /// would silently un-install a 350MB model the user explicitly asked for and
    /// leave the engine set to `kokoro` with nothing behind it. Application Support
    /// is user data — it survives.
    static var modelDirectory: URL {
        PulsarConfig.shared.storageRoot.appendingPathComponent("kokoro", isDirectory: true)
    }

    /// `config.json` beside the weights. Not part of `ConvertedWeightsManifest`,
    /// which only names the model + voices dir.
    static var configURL: URL {
        modelDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    /// Is Kokoro usable right now? Weights + config + EVERY required voice on disk.
    /// Deliberately strict: a partial download (interrupted mid-fetch) must read as
    /// NOT installed, otherwise the first drone with a missing voice throws at speak
    /// time — the one moment where a failure is audible.
    ///
    /// The weights are size-checked, not just existence-checked: a truncated
    /// safetensors file exists happily and fails later, inside KModel.
    static func isInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: configURL.path) else { return false }
        let manifest = ConvertedWeightsManifest(directory: modelDirectory)
        guard let size = try? fm.attributesOfItem(atPath: manifest.modelURL.path)[.size] as? Int,
              size >= expectedWeightsBytes else { return false }
        return requiredVoices.allSatisfy {
            fm.fileExists(atPath: manifest.voicesDirectoryURL
                .appendingPathComponent("\($0).npy", isDirectory: false).path)
        }
    }

    /// Exact size of `kokoro-v1_0.safetensors` on the HuggingFace repo, measured
    /// 2026-08-13. Used only as a truncation floor — an exact-equality check would
    /// break the moment upstream reuploads, which is a worse failure than a
    /// slightly-loose guard.
    static let expectedWeightsBytes = 324_752_712

    // MARK: - Pipeline lifecycle

    /// One shared pipeline. Constructing it loads ~350MB of weights onto the GPU
    /// (seconds); rebuilding per line would make every utterance unusably slow.
    /// Guarded by `synthQueue`, so it is only ever touched from that serial queue.
    nonisolated(unsafe) private static var pipeline: KPipeline?

    /// Dedicated serial queue — see the threading note in the type doc.
    ///
    /// `utility`, deliberately NOT `userInitiated`: Pulsar is a background
    /// commentator, not a foreground task. A lower QoS tells the scheduler it may
    /// yield to whatever the user is actually doing, which matters when nine queued
    /// lines arrive at once and the machine has better things to do than render
    /// them all immediately.
    private static let synthQueue = DispatchQueue(
        label: "team.yourorbit.pulsar.kokoro-synth", qos: .utility)

    /// Enforced quiet period between syntheses.
    ///
    /// Pulsar speaks one line at a time, but nine `/speak` calls enqueue nine synth
    /// jobs at once, and back-to-back GPU work gave the allocator no chance to hand
    /// memory back before the next line grabbed more. the user's call (13 Aug 2026):
    /// a slight delay before a drone speaks is fine if it buys stability. Playback
    /// of one line runs seconds long anyway, so this is almost never audible — the
    /// synth is still comfortably ahead of the speaker.
    nonisolated(unsafe) private static var lastSynthEnd: Date?

    nonisolated(unsafe) private static var pendingSyntheses: [() -> Void] = []
    nonisolated(unsafe) private static var synthesisScheduled = false

    /// Set on `synthQueue` once the app is quitting. From then on no line loads or
    /// uses the model, and the model is never released, so nothing touches MLX
    /// while the process runs its exit-time C++ destructors.
    nonisolated(unsafe) private static var terminating = false

    struct TerminatingError: Error {}

    /// Wait for the line being synthesised now to finish, then refuse every later one.
    ///
    /// Quitting mid-line crashed Orbit (8 Dec 2026, EXC_BAD_ACCESS in
    /// `setComputePipelineState`): `exit()` ran MLX's static `metal::Device` destructor
    /// on the main thread, freeing the Metal libraries while this queue was still inside
    /// `MLXArray.eval()`. The barrier below runs only after the in-flight work item,
    /// because `synthQueue` is serial. Returns false if the line did not finish in time.
    @discardableResult
    static func quiesceForTermination(timeout: TimeInterval = 5) -> Bool {
        let done = DispatchSemaphore(value: 0)
        synthQueue.async {
            terminating = true
            idleUnloadWork?.cancel(); idleUnloadWork = nil
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// True once `quiesceForTermination` has run. Read on the queue, for tests.
    static var isTerminating: Bool { synthQueue.sync { terminating } }

    /// Tests only: undo `quiesceForTermination` so later tests can synthesise.
    static func resetTerminationForTesting() { synthQueue.sync { terminating = false } }

    /// Run `work` on `synthQueue` in the same serial slot as a real line. Tests only:
    /// it stands in for a long `KPipeline.synthesize` without loading the model.
    static func enqueueSynthesisForTesting(_ work: @escaping () -> Void) {
        synthQueue.async { enqueueSynthesisOnQueue(work) }
    }

    /// Serialize cooldowns without blocking a thread or allowing concurrent callers
    /// to wake at the same deadline and bypass pacing.
    private static func enqueueSynthesisOnQueue(_ work: @escaping () -> Void) {
        pendingSyntheses.append(work)
        runNextSynthesisOnQueue()
    }
    private static func runNextSynthesisOnQueue() {
        guard !synthesisScheduled, !pendingSyntheses.isEmpty else { return }
        synthesisScheduled = true
        let cooldown = TimeInterval(PulsarConfig.shared.kokoroCooldownMs) / 1000
        let delay = max(0, cooldown - (lastSynthEnd.map { Date().timeIntervalSince($0) } ?? cooldown))
        synthQueue.asyncAfter(deadline: .now() + delay) {
            let work = pendingSyntheses.removeFirst()
            work()
            synthesisScheduled = false
            runNextSynthesisOnQueue()
        }
    }

    /// Build (or return) the shared pipeline. MUST be called on `synthQueue`.
    ///
    /// `enableDownload: false` on the VoiceLoader is deliberate — every fetch goes
    /// through KokoroModelManager so the UI can show progress and the user stays in
    /// control of a 310MB transfer. A lazy download firing mid-sentence would stall
    /// the queue behind a silent network call.
    private static func pipelineOnQueue() throws -> KPipeline {
        guard !terminating else { throw TerminatingError() }
        if let p = pipeline { return p }
        let started = ProcessInfo.processInfo.systemUptime
        configureMemoryLimits()
        let manifest = ConvertedWeightsManifest(directory: modelDirectory)
        let model = try KModel(configURL: configURL, weightsURL: manifest.modelURL)
        let voices = VoiceLoader(baseDirectory: manifest.voicesDirectoryURL,
                                 enableDownload: false)
        let p = KPipeline(model: model, voices: voices, langCode: "en-us")
        pipeline = p
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        NSLog("[Kokoro] lazy_reload_ms=%.1f budget_ms=1500 within_budget=%@", elapsed, elapsed < 1500 ? "yes" : "no")
        return p
    }

    /// Bound MLX's appetite. THIS IS NOT OPTIONAL — read before changing.
    ///
    /// MLX's `memoryLimit` defaults to 1.5x the device's max recommended working
    /// set, which on a unified-memory Mac is many gigabytes, and its buffer cache
    /// is unbounded by default. Pulsar is a menu-bar app that speaks a sentence
    /// occasionally; it has no business behaving like a training run. Left at the
    /// defaults, a burst of nine queued lines drove the machine to 13.7GB of 15.4GB
    /// swap and hung the desktop (observed 13 Aug 2026, a nine-drone roll call).
    ///
    /// Kokoro-82M is ~315MB of weights and its activations for one short utterance
    /// are small, so 1.5GB is generous headroom, not a squeeze. The cache limit
    /// follows MLX's own iOS guidance, which notes that small caches (single-digit
    /// MB) usually perform as well as unconstrained ones.
    nonisolated(unsafe) private static var mlxConfigured = false
    private static func configureMemoryLimits() {
        mlxConfigured = true
        MLX.Memory.memoryLimit = 1_536 * 1024 * 1024   // 1.5 GB ceiling
        MLX.Memory.cacheLimit = 64 * 1024 * 1024       // 64 MB of buffer reuse
        NSLog("[Kokoro] memory bounded — limit 1536MB, cache 64MB")
    }

    /// Drop the loaded model. Called when the user switches back to `say`, deletes
    /// the download, or simply stops talking for a while — ~315MB of resident memory
    /// is not something a menu-bar app should hold indefinitely.
    static func unload() {
        synthQueue.async { releasePipelineOnQueue(reason: "requested") }
    }

    static let idleUnloadSeconds: TimeInterval = 60
    nonisolated(unsafe) private static var idleUnloadWork: DispatchWorkItem?
    nonisolated(unsafe) private static var unloadGeneration: UInt64 = 0

    /// Serial with synthesis: no buffers are released while a line uses them.
    /// In mlx-swift 0.31 this is Memory.clearCache (the old GPU API is renamed).
    private static func releasePipelineOnQueue(reason: String) {
        idleUnloadWork?.cancel(); idleUnloadWork = nil; unloadGeneration &+= 1
        // Quitting: leave the model to the process exit rather than free it mid-teardown.
        guard mlxConfigured, !terminating else { return }
        let before = MLX.Memory.activeMemory
        MLX.Stream.gpu.synchronize()
        autoreleasepool { pipeline = nil }
        MLX.Memory.clearCache()
        NSLog("[Kokoro] unloaded reason=%@ active_before=%d active_after=%d cache_after=%d", reason,
              before, MLX.Memory.activeMemory, MLX.Memory.cacheMemory)
    }

    static func unloadIfIdle() {
        synthQueue.async {
            // The queue is quiescent here. A just-finished line keeps its normal
            // timeout; an unused warm-up or a quiet model can release immediately.
            guard !synthesisScheduled, pendingSyntheses.isEmpty, lastSynthEnd.map({ Date().timeIntervalSince($0) >= 1 }) ?? true else { return }
            releasePipelineOnQueue(reason: "memory-pressure")
        }
    }

    private static func scheduleIdleUnloadOnQueue() {
        idleUnloadWork?.cancel()
        unloadGeneration &+= 1
        let generation = unloadGeneration
        let work = DispatchWorkItem {
            guard generation == unloadGeneration else { return }
            releasePipelineOnQueue(reason: "idle-60s")
        }
        idleUnloadWork = work
        synthQueue.asyncAfter(deadline: .now() + idleUnloadSeconds, execute: work)
    }

    /// Load the model NOW rather than on the first spoken line. The first synth
    /// pays a multi-second weight-load; without this the user's first line after
    /// enabling Kokoro arrives late enough to feel broken.
    static func warm() {
        synthQueue.async {
            _ = try? pipelineOnQueue()
            scheduleIdleUnloadOnQueue()
        }
    }

    struct MemoryDiagnostic: Sendable {
        let reloadMilliseconds: Double
        let loadedBytes: Int
        let releasedBytes: Int
        let cacheBytes: Int
    }
    static func memoryDiagnostic() async throws -> MemoryDiagnostic {
        try await withCheckedThrowingContinuation { continuation in
            synthQueue.async {
                do {
                    releasePipelineOnQueue(reason: "diagnostic-before")
                    let started = ProcessInfo.processInfo.systemUptime
                    try autoreleasepool { _ = try pipelineOnQueue() }
                    let milliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
                    let loaded = MLX.Memory.activeMemory
                    releasePipelineOnQueue(reason: "diagnostic-after")
                    continuation.resume(returning: MemoryDiagnostic(reloadMilliseconds: milliseconds, loadedBytes: loaded,
                        releasedBytes: MLX.Memory.activeMemory, cacheBytes: MLX.Memory.cacheMemory))
                } catch { releasePipelineOnQueue(reason: "diagnostic-error"); continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: - Synthesis

    /// Synthesise `text` to a temp WAV and return its URL. Caller owns the file.
    /// Signature deliberately mirrors `NativeVoiceClient.synth` so `VoiceEngine`
    /// can swap the two without either side knowing.
    static func synth(text: String, agent: String? = nil,
                      speed: Float = defaultSpeed) async throws -> URL {
        let voice = voice(forAgent: agent)
        let gapMs = PulsarConfig.shared.kokoroSentenceGapMs
        let out = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pulsar-kokoro-\(UUID().uuidString).wav")

        return try await withCheckedThrowingContinuation { cont in
            synthQueue.async {
                enqueueSynthesisOnQueue {
                    do {
                        idleUnloadWork?.cancel(); unloadGeneration &+= 1
                        let pipe = try pipelineOnQueue()
                        // Lead-in silence, same 150ms as the `say` path. Kokoro has no
                        // `[[slnc]]` speech command, so the pad is prepended to the
                        // samples instead — without it afplay's device warm-up clips
                        // the first phoneme, the bug NativeVoiceClient.synth documents.
                        var samples = [Float](repeating: 0, count: sampleRate * 150 / 1000)

                        var visemes: [SpeechViseme] = []
                        let parts = gapMs > 0 ? sentences(in: text) : [text]
                        let gap = [Float](repeating: 0, count: sampleRate * gapMs / 1000)
                        for (i, part) in parts.enumerated() {
                            // One autoreleasepool per sentence. MLX allocates Metal
                            // buffers through Objective-C; on a plain DispatchQueue
                            // (no runloop draining a pool for us) those temporaries
                            // would otherwise accumulate across every sentence of every
                            // queued line.
                            try autoreleasepool {
                                let g2p = try SpeechG2P.processor(for: voice)
                                let entries = try PronunciationLexicon.load()
                                let normalized = SpeechNormalizer(entries: entries, g2p: g2p).normalize(part)
                                let r = try pipe.synthesize(phonemes: g2p(normalized).phonemes, voice: voice, speed: speed)
                                let audio = parts.count > 1 ? trimSilence(r.audio) : r.audio
                                let base = Double(samples.count) / Double(sampleRate)
                                let end = Double(audio.count) / Double(sampleRate)
                                visemes += r.phonemeTimings.compactMap { cue in
                                    guard cue.start < end else { return nil }
                                    return SpeechViseme(start: base + cue.start, end: base + min(cue.end, end),
                                        aperture: SpeechViseme.aperture(for: cue.phoneme))
                                }
                                samples += audio
                            }
                            if i < parts.count - 1 { samples += gap }
                        }

                        try AudioWriter.writeWAV(samples: samples, to: out, sampleRate: sampleRate)
                        try SpeechAudioMetadata.write(visemes, to: out)

                        // Hand the buffers back rather than holding them until the next
                        // line. Pulsar speaks in bursts with long gaps, so a warm cache
                        // buys little and costs resident memory the whole time.
                        MLX.Memory.clearCache()
                        lastSynthEnd = Date()
                        scheduleIdleUnloadOnQueue()

                        let peak = MLX.Memory.peakMemory / (1024 * 1024)
                        NSLog("[Kokoro] ✓ \(voice) \(parts.count) sentence(s) @ \(gapMs)ms, peak \(peak)MB → '\(text.prefix(50))'")
                        cont.resume(returning: out)
                    } catch {
                        scheduleIdleUnloadOnQueue()
                        try? FileManager.default.removeItem(at: out)
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }

    // MARK: - Pacing

    /// Split on sentence-final punctuation, keeping the punctuation with its
    /// sentence (Kokoro's prosody needs it — a chunk ending in "." falls, one
    /// ending in "?" rises).
    ///
    /// Why split at all: Kokoro renders a whole string as ONE utterance, so a full
    /// stop mid-string gets almost no pause and multi-sentence lines run together.
    /// Rendering each sentence separately and inserting real silence is the only
    /// lever that changes the gap without also slowing the words (`speed` does both).
    ///
    /// Abbreviations ("e.g.", "Dr.") will over-split. Left deliberately naive: a
    /// spurious extra pause is a much cheaper failure than a mangled sentence, and
    /// Pulsar's lines are short, spoken, and rarely carry abbreviations.
    static func sentences(in text: String) -> [String] {
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            current.append(c)
            if c == "." || c == "!" || c == "?" {
                // Absorb any run of closing punctuation ("!?", ".\"") before breaking.
                while i + 1 < chars.count, "!?.\"')]".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                let next = i + 1 < chars.count ? chars[i + 1] : " "
                if next.isWhitespace {
                    let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { out.append(t) }
                    current = ""
                }
            }
            i += 1
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { out.append(tail) }
        return out.isEmpty ? [text] : out
    }

    /// Strip leading/trailing near-silence from one rendered sentence.
    ///
    /// Each Kokoro utterance carries its own head/tail padding — roughly 1.2s of
    /// combined dead air per sentence boundary when chunks are simply concatenated,
    /// which is far too long and, worse, not adjustable. Trimming first makes the
    /// configured gap the ONLY thing that sets the pause.
    static func trimSilence(_ samples: [Float], threshold: Float = 0.004,
                            marginMs: Int = 25) -> [Float] {
        // TRAILING ONLY. The leading trim used to cut everything before the first
        // sample above 0.004, keeping 25ms of margin — and a word that OPENS on a
        // soft consonant starts below that threshold. The onset was being sliced
        // off, so the word arrived clipped or, at small volumes, effectively
        // missing. the user heard it as whole words being skipped ("pre-header").
        //
        // Only multi-sentence lines are trimmed at all, which matches the symptom:
        // it showed up on long lines and never on short ones.
        //
        // The trailing trim is the one that earns its place — it removes the dead
        // air Kokoro leaves at the end of a sentence so the inter-sentence gap is
        // the gap we asked for rather than that plus whatever it rendered. Cutting
        // the START buys nothing: the sentence has to begin somewhere, and a few
        // milliseconds of quiet before a plosive is what a plosive SOUNDS like.
        guard let last = samples.lastIndex(where: { abs($0) > threshold })
        else { return samples }
        let margin = sampleRate * marginMs / 1000
        let hi = min(samples.count - 1, last + margin)
        return Array(samples[0...hi])
    }
}
