import SwiftUI

/// Read daemon settings inside the hosted SwiftUI body. AppKit toolbar hosts outlive
/// representable updates, so capturing a Bool there leaves external /settings changes stale.
struct LiveVoiceToolbarView: View {
    let viewModel: DashboardViewModel
    @ObservedObject var meeting = MeetingAutoMute.shared
    var toggle: (() -> Void)? = nil
    var statusChanged: ((String) -> Void)? = nil
    var control: VoiceToolbarView {
        VoiceToolbarView(muted: viewModel.isMuted, meetingMuted: meeting.isMuted) {
            if let toggle { toggle() }
            else { Task { await viewModel.toggleMute() } }
        }
    }
    var body: some View {
        control.onChange(of: control.status, initial: true) { _, status in statusChanged?(status) }
    }
}

/// The single toolbar voice control only gates agent speech output.
struct VoiceToolbarView: View {
    let muted: Bool
    let meetingMuted: Bool
    let toggle: () -> Void
    var status: String { meetingMuted ? "Muted: meeting" : muted ? "Agents speak: off" : "Agents speak: on" }
    var symbol: String { muted || meetingMuted ? "speaker.slash" : "speaker.wave.2" }
    var body: some View {
        EventButton(id: "VoiceToolbarView.toggle_agent_speech", surface: "toolbar", action: toggle) {
            Label("Voice", systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(.system(size: 13, weight: .medium))
        }
        .buttonStyle(ToolbarCapsuleButtonStyle(selected: !muted && !meetingMuted))
        .disabled(meetingMuted)
        .help(status)
        .accessibilityLabel("Agents speak")
        .accessibilityValue(status)
        .accessibilityIdentifier("voice-output")
    }
}

/// The toolbar item hosting this style is unbordered, so this capsule is the only shape the
/// user sees. Hover, press, selection and focus all paint that same capsule, edge to edge,
/// at the height of the native glass toolbar items beside it.
struct ToolbarCapsuleButtonStyle: ButtonStyle {
    static let height: CGFloat = 36
    static let minWidth: CGFloat = 88
    var selected = false
    func makeBody(configuration: Configuration) -> some View { ToolbarCapsuleButton(configuration: configuration, selected: selected) }
}

private struct ToolbarCapsuleButton: View {
    let configuration: ButtonStyle.Configuration
    let selected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    var body: some View {
        ToolbarCapsuleChrome(selected: selected, hovered: hovered && enabled, pressed: configuration.isPressed, focused: focused) {
            configuration.label
        }
        .onHover { hovered = $0 }
        .focusEffectDisabled(true)
        .opacity(enabled ? 1 : 0.5)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// One capsule for every state: rest, selected, hover, pressed and focus share the same shape
/// and frame, so no state can paint a smaller shape inside the one the user sees.
struct ToolbarCapsuleChrome<Label: View>: View {
    var selected = false
    var hovered = false
    var pressed = false
    var focused = false
    @ViewBuilder var label: () -> Label
    private var shape: Capsule { Capsule(style: .continuous) }

    var body: some View {
        label()
            .padding(.horizontal, 14)
            .frame(minWidth: ToolbarCapsuleButtonStyle.minWidth, minHeight: ToolbarCapsuleButtonStyle.height, maxHeight: ToolbarCapsuleButtonStyle.height)
            .foregroundStyle(selected ? DesignTokens.accentText : DesignTokens.text)
            .background { base }
            .overlay {
                shape.fill((pressed ? DesignTokens.accent : DesignTokens.text).opacity(pressed ? 0.18 : hovered ? 0.08 : 0))
                    .allowsHitTesting(false)
            }
            .overlay { shape.strokeBorder(focused ? DesignTokens.accent : .clear, lineWidth: 2).allowsHitTesting(false) }
            .contentShape(shape)
    }

    @ViewBuilder private var base: some View {
        if #available(macOS 26, *) {
            shape.fill(selected ? DesignTokens.accentTint : .clear).glassEffect(.regular, in: shape)
        } else {
            shape.fill(selected ? DesignTokens.accentTint : DesignTokens.fill)
                .overlay { shape.strokeBorder(DesignTokens.border, lineWidth: 1) }
        }
    }
}

/// Dictation feedback belongs to the optional hotkey's floating HUD.
struct VoiceInputHUD: View {
    @ObservedObject var talk: PushToTalk
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: talk.hudSymbol)
                Text(talk.hudLabel).font(.headline)
                Spacer()
                EventButton(id: "VoiceToolbarView.dismiss_input", surface: "chat", talk.state == .idle ? "Dismiss" : "Cancel") {
                    talk.cancel(); talk.showsHelp = false
                }.buttonStyle(GhostButtonStyle())
            }
            if talk.isListening {
                ProgressView(value: Double(talk.inputLevel)).accessibilityLabel("Microphone input level")
                Text("Release the hotkey to insert a draft.").font(.caption)
            }
            if talk.showsHelp || talk.state == .preparing { VoiceInputHelp(talk: talk) }
        }
        .padding(14).frame(width: 340)
        .background(DesignTokens.raised)
        .accessibilityIdentifier("voice-input-hud")
    }
}

extension PushToTalk {
    var hudLabel: String {
        if meetingMuted { return "Muted: meeting" }
        switch state {
        case .idle: return "Push-to-talk"
        case .preparing: return "Starting…"
        case .listening: return "Listening…"
        case .finishing: return "Processing…"
        }
    }
    var hudSymbol: String {
        if meetingMuted { return "mic.slash.fill" }
        switch state {
        case .idle: return "mic"
        case .preparing: return "mic"
        case .listening: return "mic.fill"
        case .finishing: return "ellipsis.circle"
        }
    }
}

struct VoiceInputHelp: View {
    @ObservedObject var talk: PushToTalk
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(talk.permissionDenied ? "Enable voice access" : talk.permissionNeeded ? "Allow voice input" : "Voice input", systemImage: "mic")
                .font(.headline)
            Text(talk.notice ?? "Hold the push-to-talk hotkey, then release to insert a draft in Orchestrator chat. Review it and press Enter to send.")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            VoiceRetainedDraftHelp(talk: talk)
            if talk.permissionNeeded {
                if talk.permissionDenied {
                    EventButton(id: "VoiceToolbarView.open_system_settings", surface: "chat", "Open System Settings") { talk.openPermissionSettings() }.buttonStyle(SecondaryButtonStyle())
                } else {
                    EventButton(id: "VoiceToolbarView.talk_allowmicrophone", surface: "chat", talk.requestingPermission ? "Requesting access…" : "Allow microphone") { talk.allowMicrophone() }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(talk.requestingPermission)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Keep retained drafts recoverable from the HUD when chat is hidden.
private struct VoiceRetainedDraftHelp: View {
    @ObservedObject var talk: PushToTalk
    @ObservedObject private var recovery = VoiceDraftRecovery.shared
    var body: some View {
        if let draft = recovery.draft {
            VoiceDraftToast(draft: draft) {
                talk.showsHelp = false
                recovery.insert()
            }
        }
    }
}
