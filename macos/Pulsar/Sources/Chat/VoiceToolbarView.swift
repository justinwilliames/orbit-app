import SwiftUI

/// Input state is text + shape as well as colour. The same control lives in the
/// native toolbar and Voice menu; neither action changes speech-output mute.
struct VoiceToolbarView: View {
    @ObservedObject var talk: PushToTalk
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        EventButton(id: "VoiceToolbarView.talk_toggle", surface: "chat") { talk.toggle() } label: {
            HStack(spacing: 6) {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !talk.isListening || reduceMotion)) { clock in
                    let phase = clock.date.timeIntervalSinceReferenceDate * .pi * 3
                    Image(systemName: talk.toolbarSymbol)
                        .frame(width: 20, height: 20)
                        .overlay {
                            if talk.isListening {
                                Circle().stroke(lineWidth: 1.5)
                                    .scaleEffect(reduceMotion ? 1.1 : 1.05 + sin(phase) * 0.12)
                            }
                        }
                }.frame(width: 24, height: 24)
                Text(talk.toolbarLabel).font(.system(size: 13, weight: .medium))
                if talk.isListening {
                    HStack(alignment: .center, spacing: 2) {
                        ForEach(0..<5) { index in
                            Capsule().fill(index < Int(talk.inputLevel * 5) ? DesignTokens.accent : DesignTokens.textSecondary.opacity(0.3))
                                .frame(width: 3, height: CGFloat(5 + index * 3))
                        }
                    }.accessibilityLabel("Input level \(Int(talk.inputLevel * 100)) percent")
                }
            }
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(SecondaryButtonStyle(selected: talk.isListening))
        .disabled(talk.state == .finishing || talk.meetingMuted)
        .help(talk.meetingMuted ? "Muted: meeting" : "Click to talk; click again to finish and send")
        .accessibilityLabel("Voice")
        .accessibilityValue(talk.toolbarLabel)
        .accessibilityIdentifier("voice-input")
        .popover(isPresented: $talk.showsHelp) { VoiceInputHelp(talk: talk) }
    }
}

extension PushToTalk {
    var toolbarLabel: String {
        if meetingMuted { return "Muted: meeting" }
        switch state {
        case .idle: return "Voice off"
        case .preparing: return "Starting…"
        case .listening: return "Listening…"
        case .finishing: return "Processing…"
        }
    }
    var toolbarSymbol: String {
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
            Text(talk.notice ?? "Click Voice to start listening, then click again to send.")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            if talk.permissionNeeded {
                if talk.permissionDenied {
                    EventButton(id: "VoiceToolbarView.open_system_settings", surface: "chat", "Open System Settings") { talk.openPermissionSettings() }.buttonStyle(SecondaryButtonStyle())
                } else {
                    EventButton(id: "VoiceToolbarView.talk_allowmicrophone", surface: "chat", talk.requestingPermission ? "Requesting access…" : "Allow microphone") { talk.allowMicrophone() }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(talk.requestingPermission)
                }
            }
        }.padding(16).frame(width: 300)
    }
}
