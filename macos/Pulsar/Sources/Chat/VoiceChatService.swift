import AppKit
import Carbon
import Combine
import SwiftUI

@MainActor
final class VoiceChatService {
    static let shared = VoiceChatService()
    let meeting = MeetingAutoMute.shared
    lazy var devices = MeetingDeviceMonitor(controller: meeting)
    lazy var talk = PushToTalk(recognizer: OnDeviceSpeechRecognizer { [weak self] in self?.devices.ownMicrophoneChanged($0) }, permissions: SystemVoicePermissions(),
        route: { text, reply in
            if NativeChatSettings.enabled() {
                NativeChatModel.shared.sendVoiceText(text, reply: reply)
                return nil
            }
            return await ChiefOfStaffWebModel.shared.stageVoiceText(text, reply: reply)
        }, enqueue: { [weak self] text in self?.speak(text) })
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var queue: AudioQueueActor?
    private var broadcaster: SSEBroadcaster?
    private var meetingSubscription: AnyCancellable?
    var shortcutDescription: String {
        let defaults = UserDefaults.standard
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
        talk.cancel(); devices.stop(); meetingSubscription?.cancel(); meetingSubscription = nil
        if let hotkey { UnregisterEventHotKey(hotkey) }; hotkey = nil
        if let handler { RemoveEventHandler(handler) }; handler = nil
    }
    func registerShortcut() {
        talk.cancel()
        if let hotkey { UnregisterEventHotKey(hotkey) }; hotkey = nil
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
                    if kind == kEventHotKeyPressed { service.talk.press() }
                    else if kind == kEventHotKeyReleased { service.talk.release() }
                }
                return noErr
            }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        let defaults = UserDefaults.standard
        let key = defaults.object(forKey: "voice.shortcutKey") as? Int ?? kVK_Space
        let modifiers = defaults.object(forKey: "voice.shortcutModifiers") as? Int ?? Int(optionKey)
        let validKeys = [kVK_Space, kVK_ANSI_V, kVK_ANSI_B]
        let validModifiers = [Int(optionKey), Int(controlKey | optionKey), Int(cmdKey | optionKey)]
        let safeKey = validKeys.contains(key) ? key : kVK_Space
        let safeModifiers = validModifiers.contains(modifiers) ? modifiers : Int(optionKey)
        let result = RegisterEventHotKey(UInt32(safeKey), UInt32(safeModifiers), EventHotKeyID(signature: 0x50554C53, id: 7), GetApplicationEventTarget(), 0, &hotkey)
        shortcutError = result == noErr ? nil : "That shortcut is unavailable. Choose another in Settings."
    }
    private(set) var shortcutError: String?
    func toggleFromMenu() {
        talk.toggle()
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
    @ObservedObject private var talk = VoiceChatService.shared.talk
    @AppStorage("voice.shortcutKey") private var key = kVK_Space
    @AppStorage("voice.shortcutModifiers") private var modifiers = Int(optionKey)
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Voice chat").font(.headline)
            Text("Hold to talk; release to send to native Orchestrator chat. Web chat receives a draft for review. Speech stays on this Mac; microphone audio is never saved.").font(.caption)
            Picker("Shortcut key", selection: $key) {
                Text("Space").tag(kVK_Space); Text("V").tag(kVK_ANSI_V); Text("B").tag(kVK_ANSI_B)
            }
            Picker("Shortcut modifiers", selection: $modifiers) {
                Text("Option").tag(Int(optionKey))
                Text("Control + Option").tag(Int(controlKey | optionKey))
                Text("Command + Option").tag(Int(cmdKey | optionKey))
            }
            if let error = VoiceChatService.shared.shortcutError { Text(UserFacingText.line(error)).font(.caption) }
            if let notice = talk.notice { Text(notice).font(.caption).textSelection(.enabled) }
            Toggle("Auto-mute during meetings", isOn: $meeting.enabled)
            Toggle("Microphone used by another app", isOn: $meeting.microphoneEnabled)
            Toggle("Default camera in use", isOn: $meeting.cameraEnabled)
            Toggle("Calendar events with attendees", isOn: Binding(get: { meeting.calendarEnabled }, set: { value in
                Task { await meeting.setCalendarEnabled(value) }
            }))
            Text("Device detection reads only in-use flags. Calendar is optional and asks for access when enabled. Voice resumes 30 seconds after meeting signals clear.").font(.caption)
            if let notice = meeting.calendarNotice { Text(notice).font(.caption) }
        }
        .onChange(of: key) { _, _ in VoiceChatService.shared.registerShortcut() }
        .onChange(of: modifiers) { _, _ in VoiceChatService.shared.registerShortcut() }
    }
}
