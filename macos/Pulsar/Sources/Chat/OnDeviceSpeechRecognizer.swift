import AVFoundation
// Speech buffer requests are fed from CoreAudio taps; the framework predates Sendable.
@preconcurrency import Speech

/// A buffer-only pipeline. No recording, audio files, network recognizer or fallback.
@MainActor
final class OnDeviceSpeechRecognizer: PushToTalkRecognizing {
    enum Failure: LocalizedError {
        case unavailable, permissions, noInput
        var errorDescription: String? {
            switch self {
            case .unavailable: return "On-device speech recognition isn't available for this Mac or language. No audio was sent to a server."
            case .permissions: return "Push-to-talk needs microphone and speech recognition access. Allow them in System Settings to use it."
            case .noInput: return "No microphone is available."
            }
        }
    }
    var failureOccurred: ((Error) -> Void)?
    var inputLevelChanged: ((Float) -> Void)?
    /// The running transcript and whether the recognition task has ended. Hands-free prompting streams it.
    var transcriptChanged: ((String, Bool) -> Void)?
    private var input: SpeechCaptureInput?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var waiter: CheckedContinuation<String, Never>?
    private var text = ""
    private var final = false
    private var token = UUID()
    private let micChanged: (Bool) -> Void
    init(micChanged: @escaping (Bool) -> Void) { self.micChanged = micChanged }

    func start() async throws {
        cancel(); let capture = UUID(); token = capture
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.supportsOnDeviceRecognition,
              recognizer.isAvailable else { throw Failure.unavailable }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              SFSpeechRecognizer.authorizationStatus() == .authorized else { throw Failure.permissions }
        // Availability can change while the permission prompt is open.
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else { throw Failure.unavailable }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request; text = ""; final = false
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let value = result?.bestTranscription.formattedString
            let done = result?.isFinal == true || error != nil
            Task { @MainActor in
                guard let self, self.token == capture else { return }
                if let value { self.text = value }
                if value != nil || done { self.transcriptChanged?(self.text, done) }
                if done { self.final = true; self.resolve() }
                if let error { self.failureOccurred?(error) }
            }
        }
        let input = SpeechCaptureInput()
        self.input = input; micChanged(true)
        do {
            try await input.start(request: request) { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.token == capture else { return }
                    self.inputLevelChanged?(level)
                }
            }
            guard token == capture, !Task.isCancelled else { throw CancellationError() }
        } catch {
            input.stop()
            if token == capture { cancel() }
            throw error
        }
    }
    private func stopInput() {
        if let input { input.stop(); self.input = nil; micChanged(false) }
    }
    func finish() async throws -> String {
        stopInput()
        if final { let result = text; cancel(); return result }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter = continuation
                timeout = Task { [weak self] in
                    do { try await SafeSleep.sleep(.seconds(2)) } catch { return }
                    self?.resolve()
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.cancel() } }
        cancel(); return result
    }
    private func resolve() { let pending = waiter; waiter = nil; pending?.resume(returning: text) }
    func cancel() {
        token = UUID(); stopInput(); timeout?.cancel(); timeout = nil
        recognition?.cancel(); recognition = nil; request = nil
        resolve(); text = ""; final = false
    }
}

/// Device discovery, engine preparation and start/stop may block while CoreAudio
/// opens hardware. A serial capture queue keeps them off the UI's feedback path.
private final class SpeechCaptureInput: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "pulsar.voice-capture", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var tapped = false
    func start(request: SFSpeechAudioBufferRecognitionRequest, level: @escaping @Sendable (Float) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.queue.async { [self] in
                do {
                    let engine = AVAudioEngine(); self.engine = engine; self.request = request
                    let format = engine.inputNode.outputFormat(forBus: 0)
                    guard format.sampleRate > 0, format.channelCount > 0 else {
                        throw OnDeviceSpeechRecognizer.Failure.noInput
                    }
                    engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                        request.append(buffer)
                        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
                        var sum: Float = 0
                        for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
                        level(min(1, sqrt(sum / Float(buffer.frameLength)) * 8))
                    }
                    tapped = true
                    engine.prepare(); try engine.start()
                    continuation.resume()
                } catch { stopOnQueue(); continuation.resume(throwing: error) }
            }
        }
    }
    func stop() { Self.queue.async { [self] in stopOnQueue() } }
    private func stopOnQueue() {
        if let engine {
            engine.stop()
            if tapped { engine.inputNode.removeTap(onBus: 0) }
        }
        engine = nil; tapped = false; request?.endAudio(); request = nil
    }
}
