import AppKit
import Carbon
import Combine
import SwiftUI

@MainActor
final class VoiceChatService: ObservableObject {
    static let shared = VoiceChatService()
    let meeting = MeetingAutoMute.shared
    lazy var devices = MeetingDeviceMonitor(controller: meeting)
    lazy var talk = injectedTalk ?? PushToTalk(recognizer: OnDeviceSpeechRecognizer { [weak self] in self?.devices.ownMicrophoneChanged($0) }, permissions: SystemVoicePermissions(),
        route: { text, reply in
            ModuleLayoutStore.shared.reveal(.chat)
            if NativeChatSettings.enabled() {
                VoiceInputLog.event("route chosen: native Orchestrator")
                NativeChatModel.shared.stageVoiceText(text, reply: reply)
                return nil
            }
            VoiceInputLog.event("route chosen: web Orchestrator")
            return await ChiefOfStaffWebModel.shared.stageVoiceText(text, reply: reply)
        }, enqueue: { [weak self] text in self?.speak(text) })
    private lazy var hud = VoiceInputHUDController(talk: talk)
    private let defaults: UserDefaults
    private let injectedTalk: PushToTalk?
    init(defaults: UserDefaults = UISnapshotMode.defaults, talk: PushToTalk? = nil) {
        self.defaults = defaults; injectedTalk = talk
    }
    var hotkeyEnabled: Bool { VoiceChatSettings.hotkeyEnabled(in: defaults) }
    var shortcutRegistered: Bool { hotkey != nil }
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var queue: AudioQueueActor?
    private var broadcaster: SSEBroadcaster?
    private var meetingSubscription: AnyCancellable?
    var shortcutDescription: String {
        let modifiers = defaults.object(forKey: "voice.shortcutModifiers") as? Int ?? Int(optionKey)
        let key = defaults.object(forKey: "voice.shortcutKey") as? Int ?? Int(kVK_Space)
        return (modifiers & Int(controlKey) != 0 ? "⌃" : "") + (modifiers & Int(cmdKey) != 0 ? "⌘" : "") +
            (modifiers & Int(optionKey) != 0 ? "⌥" : "") + (key == kVK_Space ? "Space" : key == kVK_ANSI_V ? "V" : "B")
    }
    func start(queue: AudioQueueActor, broadcaster: SSEBroadcaster) {
        self.queue = queue; self.broadcaster = broadcaster
        meetingSubscription = meeting.$isMuted.removeDuplicates().sink { [weak self] muted in
            guard let self else { return }
            self.talk.setMeetingMuted(muted)
            // @Published emits before storage changes; set the thread-safe gate immediately.
            PulsarConfig.shared.setMeetingMuted(muted)
            Task {
                if muted { await queue.muteForMeeting() } else { await queue.resumeAfterUnmute() }
                await PulsarHTTPServer.broadcastRuntimeSettings(on: broadcaster)
                await broadcaster.broadcast(event: "icon-state", json: "{\"type\":\"icon-state\",\"muted\":\(PulsarConfig.shared.isMuted)}")
            }
        }
        registerShortcut(); devices.start()
    }
    func stop() {
        talk.cancel(); talk.showsHelp = false; hud.stop(); devices.stop(); meetingSubscription?.cancel(); meetingSubscription = nil
        if let hotkey { UnregisterEventHotKey(hotkey) }; hotkey = nil
        if let handler { RemoveEventHandler(handler) }; handler = nil
    }
    func registerShortcut() {
        talk.cancel()
        if let hotkey { UnregisterEventHotKey(hotkey) }; hotkey = nil
        shortcutError = nil
        guard hotkeyEnabled else {
            talk.showsHelp = false; hud.stop()
            if let handler { RemoveEventHandler(handler) }; handler = nil
            return
        }
        hud.start()
        if handler == nil {
            var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                          EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
            InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                    identifier.signature == 0x50554C53, identifier.id == 7 else { return OSStatus(eventNotHandledErr) }
                let service = Unmanaged<VoiceChatService>.fromOpaque(context).takeUnretainedValue()
                let kind = GetEventKind(event)
                MainActor.assumeIsolated {
                    service.handleShortcut(pressed: kind == kEventHotKeyPressed)
                }
                return noErr
            }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let key = defaults.object(forKey: "voice.shortcutKey") as? Int ?? kVK_Space
        let modifiers = defaults.object(forKey: "voice.shortcutModifiers") as? Int ?? Int(optionKey)
        let validKeys = [kVK_Space, kVK_ANSI_V, kVK_ANSI_B]
        let validModifiers = [Int(optionKey), Int(controlKey | optionKey), Int(cmdKey | optionKey)]
        let safeKey = validKeys.contains(key) ? key : kVK_Space
        let safeModifiers = validModifiers.contains(modifiers) ? modifiers : Int(optionKey)
        let result = RegisterEventHotKey(UInt32(safeKey), UInt32(safeModifiers), EventHotKeyID(signature: 0x50554C53, id: 7), GetApplicationEventTarget(), 0, &hotkey)
        shortcutError = result == noErr ? nil : "That shortcut is unavailable. Choose another in Settings."
    }
    @Published private(set) var shortcutError: String?
    func handleShortcut(pressed: Bool) {
        guard hotkeyEnabled else { return }
        if pressed { talk.press() } else { talk.release() }
    }
    func enqueueReply(_ fullText: String) { speak(PushToTalk.summary(fullText)) }
    private func speak(_ text: String) {
        guard let queue, let broadcaster else { return }
        Task {
            // Existing local queue/synth path, with exactly the same mute guards as /speak.
            _ = try? await PulsarHTTPServer.handleSpeakBody(["text": text, "agent": "pulsar", "source": "voice-chat"], audioQueue: queue, sseBroadcaster: broadcaster)
        }
    }
}

struct VoiceChatSettingsView: View {
    @ObservedObject private var meeting = MeetingAutoMute.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PushToTalkHotkeySettingsView()
            Toggle("Auto-mute during meetings", isOn: $meeting.enabled)
            Toggle("Microphone used by another app", isOn: $meeting.microphoneEnabled)
            Toggle("Default camera in use", isOn: $meeting.cameraEnabled)
            Toggle("Calendar events with attendees", isOn: Binding(get: { meeting.calendarEnabled }, set: { value in
                Task { await meeting.setCalendarEnabled(value) }
            }))
            Text("Device detection reads only in-use flags. Calendar is optional and asks for access when enabled. Voice resumes 30 seconds after meeting signals clear.").font(.caption)
            if let notice = meeting.calendarNotice { Text(notice).font(.caption) }
        }
    }
}

struct PushToTalkHotkeySettingsView: View {
    @ObservedObject private var service = VoiceChatService.shared
    @AppStorage private var enabled: Bool
    @AppStorage private var key: Int
    @AppStorage private var modifiers: Int
    private let shortcutChanged: @MainActor () -> Void
    init(defaults: UserDefaults = UISnapshotMode.defaults,
         shortcutChanged: @escaping @MainActor () -> Void = { VoiceChatService.shared.registerShortcut() }) {
        _enabled = AppStorage(wrappedValue: false, VoiceChatSettings.hotkeyEnabledKey, store: defaults)
        _key = AppStorage(wrappedValue: kVK_Space, "voice.shortcutKey", store: defaults)
        _modifiers = AppStorage(wrappedValue: Int(optionKey), "voice.shortcutModifiers", store: defaults)
        self.shortcutChanged = shortcutChanged
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Push-to-talk hotkey", isOn: $enabled)
                .accessibilityIdentifier("push-to-talk-hotkey")
            Text("Hold the hotkey to dictate; release to insert a draft in the Orchestrator composer. Review it and press Enter to send. Status and permission help appear in a floating window. Microphone audio stays on this Mac and is never saved.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            Picker("Shortcut key", selection: $key) {
                Text("Space").tag(kVK_Space); Text("V").tag(kVK_ANSI_V); Text("B").tag(kVK_ANSI_B)
            }.disabled(!enabled)
            Picker("Shortcut modifiers", selection: $modifiers) {
                Text("Option").tag(Int(optionKey))
                Text("Control + Option").tag(Int(controlKey | optionKey))
                Text("Command + Option").tag(Int(cmdKey | optionKey))
            }.disabled(!enabled)
            Text("For dictation in claude.ai, use its composer microphone.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if let error = service.shortcutError { Text(error).font(.caption) }
        }
        .onChange(of: enabled) { _, _ in shortcutChanged() }
        .onChange(of: key) { _, _ in shortcutChanged() }
        .onChange(of: modifiers) { _, _ in shortcutChanged() }
    }
}
