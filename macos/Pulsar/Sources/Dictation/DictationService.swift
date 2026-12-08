import AppKit
import Combine
import Foundation

/// Orbit Dictation: global shortcuts that turn speech into text in the frontmost app,
/// plus optional hands-free prompting. Off by default. While off, nothing here touches the
/// microphone, asks for permission or registers a shortcut.
@MainActor
final class DictationService: ObservableObject {
    static let shared = DictationService()

    enum HandsFree: Equatable { case off, waiting, capturing }
    struct Status: Equatable {
        var title: String
        var detail: String?
        var symbol: String
        var listening: Bool
    }

    @Published private(set) var handsFree: HandsFree = .off
    @Published private(set) var notice: String?
    @Published private(set) var lastInserted: String?
    @Published private(set) var partial = ""
    @Published private(set) var registered: Set<DictationAction> = []
    @Published private(set) var shortcutErrors: [DictationAction: String] = [:]
    @Published private(set) var talkState: PushToTalk.State = .idle
    @Published private(set) var inputLevel: Float = 0

    let defaults: UserDefaults
    private let hotkeys: any DictationHotkeyRegistering
    private let inserter: any TextInserting
    private let permissions: any VoicePermissionProviding
    let accessibility: any AccessibilityTrusting
    private let makeRecognizer: () -> any PushToTalkRecognizing
    private let makeStream: () -> any TranscriptStreaming
    private let now: () -> Date
    private let runsTicker: Bool

    private var talkStorage: PushToTalk?
    private var stream: (any TranscriptStreaming)?
    private var session = HandsFreeSession()
    private var streamGeneration = UUID()
    private var ticker: Task<Void, Never>?
    private var lastActivity = Date.distantPast
    private var talkSubscriptions: Set<AnyCancellable> = []
    private var noticeClear: DispatchWorkItem?
    /// Armed and idle this long turns hands-free off, as Comet did.
    var idleDisarm: TimeInterval = 15 * 60

    init(defaults: UserDefaults = UISnapshotMode.defaults,
         hotkeys: (any DictationHotkeyRegistering)? = nil,
         inserter: (any TextInserting)? = nil,
         permissions: (any VoicePermissionProviding)? = nil,
         accessibility: (any AccessibilityTrusting)? = nil,
         makeRecognizer: (() -> any PushToTalkRecognizing)? = nil,
         makeStream: (() -> any TranscriptStreaming)? = nil,
         now: @escaping () -> Date = Date.init,
         runsTicker: Bool = true) {
        self.defaults = defaults
        let trust = accessibility ?? SystemAccessibilityTrust()
        self.accessibility = trust
        self.hotkeys = hotkeys ?? CarbonDictationHotkeys()
        self.inserter = inserter ?? PasteboardTextInserter(accessibility: trust,
            preserveClipboard: { DictationSettings.preserveClipboard(in: defaults) })
        self.permissions = permissions ?? SystemVoicePermissions()
        let mic: (Bool) -> Void = { running in VoiceChatService.shared.devices.ownMicrophoneChanged(running) }
        self.makeRecognizer = makeRecognizer ?? { OnDeviceSpeechRecognizer(micChanged: mic) }
        self.makeStream = makeStream ?? { OnDeviceTranscriptStream(micChanged: mic) }
        self.now = now
        self.runsTicker = runsTicker
        self.hotkeys.onEvent = { [weak self] action, pressed in self?.handleShortcut(action, pressed: pressed) }
    }

    var enabled: Bool { DictationSettings.enabled(in: defaults) }
    var handsFreeEnabled: Bool { enabled && DictationSettings.handsFreeEnabled(in: defaults) }
    /// Built on first use, so a switched-off feature never creates a recogniser.
    var talk: PushToTalk {
        if let talkStorage { return talkStorage }
        let talk = PushToTalk(recognizer: makeRecognizer(), permissions: permissions,
            route: { [weak self] text, _ in await self?.deliver(text, pressReturn: false) }, enqueue: { _ in })
        talk.$state.sink { [weak self] state in self?.talkState = state }.store(in: &talkSubscriptions)
        talk.$inputLevel.sink { [weak self] level in self?.inputLevel = level }.store(in: &talkSubscriptions)
        talk.$notice.sink { [weak self] notice in if let notice { self?.show(notice) } }.store(in: &talkSubscriptions)
        talkStorage = talk
        return talk
    }
    private lazy var hud = DictationHUDController(service: self)
    /// At launch: registers shortcuts only if dictation is on; never asks for permission.
    func start() { apply(); hud.start() }
    var hasCreatedRecognizer: Bool { talkStorage != nil || stream != nil }

    /// Called at launch and whenever a setting changes. Registers exactly the shortcuts the
    /// settings ask for, and none when dictation is off. Never asks for permission.
    func apply() {
        for action in DictationAction.allCases {
            let shortcut = DictationSettings.shortcut(action, in: defaults)
            let wanted = enabled && shortcut != .off && (action != .handsFree || handsFreeEnabled)
            if wanted {
                if hotkeys.register(action, shortcut: shortcut) {
                    registered.insert(action); shortcutErrors[action] = nil
                } else {
                    registered.remove(action)
                    shortcutErrors[action] = "\(shortcut.title) is taken by another app or shortcut. Choose another."
                }
            } else {
                if registered.contains(action) { hotkeys.unregister(action) }
                registered.remove(action); shortcutErrors[action] = nil
            }
        }
        if !enabled { talkStorage?.cancel(); notice = nil }
        if !handsFreeEnabled { disarmHandsFree() }
    }

    /// The person switched dictation on: now, and only now, ask for the microphone,
    /// speech recognition and Accessibility.
    func switchedOn() async {
        if permissions.microphone == .notDetermined { await permissions.requestMicrophone() }
        if permissions.microphone == .granted, permissions.speech == .notDetermined { await permissions.requestSpeech() }
        if !accessibility.isTrusted { accessibility.requestTrust() }
        apply()
    }

    func handleShortcut(_ action: DictationAction, pressed: Bool) {
        guard enabled, registered.contains(action) else { return }
        switch action {
        case .hold:
            if handsFree == .capturing { return }
            if pressed { talk.press() } else { talk.release() }
        case .toggle:
            if pressed, handsFree != .capturing { talk.toggle() }
        case .handsFree:
            if pressed { toggleHandsFree() }
        }
    }

    // MARK: Hands-free

    func toggleHandsFree() { handsFree == .off ? armHandsFree() : disarmHandsFree() }

    func armHandsFree() {
        guard handsFreeEnabled, handsFree == .off else { return }
        guard permissions.microphone == .granted, permissions.speech == .granted else {
            show("Hands-free prompting needs microphone and speech recognition access. Switch \(AppName.name) Dictation off and on in Settings to ask again, or allow them in System Settings → Privacy & Security.")
            return
        }
        talkStorage?.cancel()
        session.reset(); handsFree = .waiting; partial = ""; lastActivity = now()
        startStream()
        if runsTicker {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await SafeSleep.sleep(.milliseconds(250)) } catch { return }
                    self?.tick()
                }
            }
        }
    }

    func disarmHandsFree() {
        ticker?.cancel(); ticker = nil
        streamGeneration = UUID()
        stream?.stop(); stream = nil
        session.reset(); partial = ""; inputLevel = 0
        if handsFree != .off { handsFree = .off }
    }

    private func startStream() {
        let generation = UUID(); streamGeneration = generation
        let stream = self.stream ?? makeStream()
        self.stream = stream
        stream.transcriptChanged = { [weak self] text, ended in
            guard let self, self.streamGeneration == generation else { return }
            self.receive(text, ended: ended)
        }
        stream.inputLevelChanged = { [weak self] level in
            guard let self, self.streamGeneration == generation else { return }
            self.inputLevel = max(0, min(1, level))
        }
        Task { [weak self] in
            do { try await stream.start() } catch {
                guard let self, self.streamGeneration == generation else { return }
                self.disarmHandsFree(); self.show(error.localizedDescription)
            }
        }
    }

    /// Feeds one transcript update into the session. Public for tests.
    func receive(_ text: String, ended: Bool) {
        guard handsFree != .off else { return }
        let outcome = session.ingest(text, ended: ended, now: now())
        if session.phase == .capturing { partial = session.captured }
        handle(outcome)
        // Delivered and cancelled prompts restart in handle(_:); a task that simply ended restarts here.
        if ended, outcome == .none || outcome == .started { restartStream() }
    }

    func tick() {
        guard handsFree != .off else { return }
        handle(session.tick(now: now(), sendsOnPause: DictationSettings.handsFreeSends(in: defaults)))
        if handsFree == .waiting, now().timeIntervalSince(lastActivity) >= idleDisarm {
            disarmHandsFree(); show("Hands-free prompting turned off after 15 minutes without a prompt.")
        }
    }

    private func handle(_ outcome: HandsFreeSession.Outcome) {
        switch outcome {
        case .none: break
        case .started:
            handsFree = .capturing; lastActivity = now()
        case .cancelled:
            handsFree = .waiting; partial = ""; lastActivity = now(); restartStream()
        case .deliver(let text, let send):
            handsFree = .waiting; partial = ""; lastActivity = now()
            if let notice = deliver(text, pressReturn: send) { show(notice) }
            restartStream()
        }
    }

    /// A fresh recognition task, so words already heard cannot trigger again.
    private func restartStream() {
        guard handsFree != .off else { return }
        stream?.stop()
        startStream()
    }

    // MARK: Insertion

    @discardableResult
    func deliver(_ text: String, pressReturn: Bool) -> String? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let notice = inserter.insert(clean, pressReturn: pressReturn)
        LocalEvents.shared.record(notice == nil ? "dictation.insert" : "dictation.fail", surface: "dictation")
        if notice == nil { lastInserted = clean; show(nil) }
        return notice
    }

    private func show(_ text: String?) {
        noticeClear?.cancel()
        notice = text
        guard text != nil else { return }
        let clear = DispatchWorkItem { [weak self] in self?.notice = nil }
        noticeClear = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: clear)
    }

    // MARK: What the HUD and menu bar show

    var isListening: Bool { handsFree != .off || talkState == .listening || talkState == .preparing }

    var status: Status? {
        if handsFree == .capturing {
            return Status(title: "Hands-free prompting: listening", detail: partial.isEmpty ? "Say your prompt, then “Orbit stop”, or “Orbit send” to press Return." : partial,
                          symbol: "waveform", listening: true)
        }
        switch talkState {
        case .preparing: return Status(title: "\(AppName.name) Dictation: starting…", detail: nil, symbol: "mic", listening: true)
        case .listening: return Status(title: "\(AppName.name) Dictation: listening", detail: "Speak, then release or press the shortcut again to type it into the frontmost app.", symbol: "mic.fill", listening: true)
        case .finishing: return Status(title: "\(AppName.name) Dictation: typing…", detail: nil, symbol: "ellipsis.circle", listening: false)
        case .idle: break
        }
        if handsFree == .waiting {
            return Status(title: "Hands-free prompting is on", detail: notice ?? "Say “Orbit start” to begin a prompt.", symbol: "waveform.circle", listening: true)
        }
        if let notice { return Status(title: "\(AppName.name) Dictation", detail: notice, symbol: "exclamationmark.circle", listening: false) }
        return nil
    }
}
