import Combine
import Foundation

@MainActor
protocol PushToTalkRecognizing: AnyObject {
    func start() async throws
    func finish() async throws -> String
    func cancel()
    var inputLevelChanged: ((Float) -> Void)? { get set }
    var failureOccurred: ((Error) -> Void)? { get set }
}

extension PushToTalkRecognizing {
    var inputLevelChanged: ((Float) -> Void)? { get { nil } set {} }
    var failureOccurred: ((Error) -> Void)? { get { nil } set {} }
}

/// All side effects are injected; tests never open a microphone, account or speaker.
@MainActor
final class PushToTalk: ObservableObject {
    enum State: Equatable { case idle, preparing, listening, finishing }
    @Published private(set) var state: State = .idle
    @Published private(set) var notice: String?
    @Published var showsHelp = false
    @Published private(set) var permissionNeeded = false
    @Published private(set) var permissionDenied = false
    @Published private(set) var requestingPermission = false
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var meetingMuted = false
    private let permissions: any VoicePermissionProviding
    var isListening: Bool { state == .listening }
    private let recognizer: any PushToTalkRecognizing
    private let route: (String, @escaping (String) -> Void) async -> String?
    private let enqueue: (String) -> Void
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var held = false
    private var replied = Set<UUID>()

    init(recognizer: any PushToTalkRecognizing, permissions: any VoicePermissionProviding,
         route: @escaping (String, @escaping (String) -> Void) async -> String?,
         enqueue: @escaping (String) -> Void) {
        self.recognizer = recognizer; self.permissions = permissions; self.route = route; self.enqueue = enqueue
        recognizer.failureOccurred = { [weak self] error in
            guard let self, self.state == .listening else { return }
            self.cancel(); LocalEvents.shared.record("voice.fail", surface: "push-to-talk"); self.notice = error.localizedDescription; self.showsHelp = true
        }
        recognizer.inputLevelChanged = { [weak self] level in
            guard let self, self.state == .listening else { return }
            self.inputLevel = max(0, min(1, level))
        }
    }
    func toggle() {
        if state == .listening || state == .preparing { release() } else { press() }
    }
    func setMeetingMuted(_ muted: Bool) {
        meetingMuted = muted
        if muted {
            let needsFeedback = state != .idle || showsHelp
            cancel(); notice = "Muted: meeting"; showsHelp = needsFeedback
        } else if notice == "Muted: meeting" { notice = nil; showsHelp = false }
    }
    private func checkPermissions() -> Bool {
        let microphone = permissions.microphone, speech = permissions.speech
        NSLog("[VoiceInput] permissions microphone=%@ speech=%@", String(describing: microphone), String(describing: speech))
        // A microphone that has never been requested is absent from its Settings
        // pane. Offer the real request first even if speech was denied earlier.
        permissionDenied = microphone == .denied || (microphone == .granted && speech == .denied)
        permissionNeeded = microphone != .granted || speech != .granted
        if permissionNeeded {
            notice = permissionDenied
                ? "Enable Microphone and Speech Recognition for \(AppName.name) in System Settings → Privacy & Security, then try the hotkey again."
                : "Voice uses your microphone and on-device speech recognition to turn speech into text. Audio is never saved."
            showsHelp = true
        }
        return !permissionNeeded
    }
    func allowMicrophone() {
        guard !requestingPermission, !meetingMuted else { return }
        requestingPermission = true
        task = Task { [weak self] in
            guard let self else { return }
            if self.permissions.microphone == .notDetermined { await self.permissions.requestMicrophone() }
            if self.permissions.microphone == .granted, self.permissions.speech == .notDetermined {
                await self.permissions.requestSpeech()
            }
            self.requestingPermission = false
            guard !Task.isCancelled, !self.meetingMuted else { return }
            if self.checkPermissions() {
                self.notice = "Microphone ready. Hold your push-to-talk hotkey to dictate."
                self.showsHelp = true
            }
        }
    }
    func openPermissionSettings() {
        permissions.openSettings(forSpeech: permissions.microphone == .granted)
    }
    func press() {
        NSLog("[VoiceInput] press state=%@ meetingMuted=%d", String(describing: state), meetingMuted)
        guard !meetingMuted else { notice = "Muted: meeting"; showsHelp = true; return }
        guard state == .idle, !requestingPermission else { return }
        guard checkPermissions() else { return }
        showsHelp = false
        held = true; generation = UUID(); let token = generation
        LocalEvents.shared.record("voice.start", surface: "push-to-talk")
        state = .preparing; notice = "Uses your microphone to turn speech into text on this Mac. Audio is never saved."
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.recognizer.start()
                guard self.generation == token else { return }
                guard self.held, !Task.isCancelled else {
                    self.recognizer.cancel(); self.state = .idle; return
                }
                self.state = .listening; self.notice = nil
                NSLog("[VoiceInput] listening")
            } catch {
                guard self.generation == token else { return }
                self.recognizer.cancel(); self.state = .idle
                LocalEvents.shared.record("voice.fail", surface: "push-to-talk"); self.notice = error.localizedDescription; self.showsHelp = true
            }
        }
    }
    func release() {
        guard held else { return }; held = false
        LocalEvents.shared.record("voice.stop", surface: "push-to-talk")
        if state == .preparing {
            generation = UUID()
            task?.cancel(); recognizer.cancel(); state = .idle; inputLevel = 0; return
        }
        guard state == .listening else { return }
        state = .finishing; inputLevel = 0; let token = generation
        NSLog("[VoiceInput] processing")
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await self.recognizer.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                VoiceInputLog.event("transcript ready characters=\(text.count)")
                guard token == self.generation, !Task.isCancelled else {
                    VoiceInputLog.event("transcript route skipped: cancelled or superseded"); return
                }
                guard !text.isEmpty else { LocalEvents.shared.record("voice.fail", surface: "push-to-talk", props: ["reason": "empty"]); VoiceInputLog.event("transcript route skipped: empty"); self.state = .idle; self.notice = "No speech recognised. Check your microphone and try again."; self.showsHelp = true; return }
                let notice = await self.route(text) { [weak self] reply in
                    guard let self, !self.replied.contains(token) else { return }
                    self.replied.insert(token)
                    let summary = Self.summary(reply)
                    if !summary.isEmpty { self.enqueue(summary) }
                }
                guard token == self.generation, !Task.isCancelled else { return }
                LocalEvents.shared.record(notice == nil ? "voice.send" : "voice.fail", surface: "push-to-talk")
                self.notice = notice; self.showsHelp = notice != nil; self.state = .idle
            } catch {
                guard token == self.generation else { return }
                self.recognizer.cancel(); self.state = .idle; LocalEvents.shared.record("voice.fail", surface: "push-to-talk"); self.notice = error.localizedDescription; self.showsHelp = true }
        }
    }
    func cancel() {
        if state != .idle { LocalEvents.shared.record("voice.stop", surface: "push-to-talk", props: ["cancelled": true]) }
        held = false; generation = UUID(); task?.cancel(); recognizer.cancel(); state = .idle; inputLevel = 0; requestingPermission = false
    }
    /// An extractive summary: first prose sentence, one line, at most 200 Characters.
    static func summary(_ reply: String) -> String {
        let prose = reply.components(separatedBy: "```").enumerated().filter { $0.offset.isMultiple(of: 2) }
            .map(\.element).joined(separator: " ")
        let plain = prose.replacingOccurrences(of: "[#*_`>]+", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !plain.isEmpty else { return "The reply is ready in chat." }
        let sentence = plain.range(of: "[.!?](?:\\s|$)", options: .regularExpression).map { String(plain[...$0.lowerBound]) } ?? plain
        if sentence.count <= 200 { return sentence }
        let prefix = String(sentence.prefix(199))
        return (prefix.lastIndex(of: " ").map { String(prefix[..<$0]) } ?? prefix) + "…"
    }
}
