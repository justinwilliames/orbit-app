import AVFoundation
import Speech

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
    private var engine: AVAudioEngine?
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
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard token == capture, !Task.isCancelled else { throw CancellationError() }
        guard speech else { throw Failure.permissions }
        let microphone = await AVCaptureDevice.requestAccess(for: .audio)
        guard token == capture, !Task.isCancelled else { throw CancellationError() }
        guard microphone else { throw Failure.permissions }
        // Availability can change while the permission prompt is open.
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else { throw Failure.unavailable }
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure.noInput }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.engine = engine; self.request = request; text = ""; final = false
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let value = result?.bestTranscription.formattedString
            let done = result?.isFinal == true || error != nil
            Task { @MainActor in
                guard let self, self.token == capture else { return }
                if let value { self.text = value }
                if done { self.final = true; self.resolve() }
            }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        micChanged(true)
        do { engine.prepare(); try engine.start() }
        catch { cancel(); throw error }
    }
    private func stopInput() {
        if let engine { engine.stop(); engine.inputNode.removeTap(onBus: 0); self.engine = nil; micChanged(false) }
        request?.endAudio()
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
