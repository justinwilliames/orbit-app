import SwiftUI

@main
struct PulsarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(
                viewModel: appDelegate.viewModel,
                updater: appDelegate.updaterController.updater
            )
        } label: {
            MenuBarLabel(viewModel: appDelegate.viewModel, store: appDelegate.agentStore)
                .background(SettingsActionBridge())
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandMenu("Voice") {
                VoiceChatMenuItem()
            }
        }

        Settings {
            SettingsView(viewModel: appDelegate.viewModel, updater: appDelegate.updaterController.updater, store: appDelegate.agentStore)
                .frame(width: 760, height: 680)
        }
    }
}

/// The Orbit glyph as a template image, so macOS tints it like every other
/// status item, plus how many things are waiting on the user. Muted dims the
/// glyph rather than swapping in a "slash" variant, which reads as gone.
struct MenuBarLabel: View {
    let viewModel: DashboardViewModel
    @ObservedObject var store: AgentMapStore
    @ObservedObject private var inbox = AnswerInbox.shared
    @ObservedObject private var connection = ClaudeConnection.shared
    @ObservedObject private var sessions = LiveSessionStore.shared
    @ObservedObject private var permissions = PermissionCenter.shared
    @ObservedObject private var recovery = StallRecoveryService.shared
    @ObservedObject private var watch = ModelWatchService.shared
    @ObservedObject private var systemHealth = SystemHealthModel.shared
    @ObservedObject private var talk = VoiceChatService.shared.talk
    @ObservedObject var meeting = MeetingAutoMute.shared

    var body: some View {
        let needs = inbox.snapshot.attentionCount(sessions.snapshot, permissions: permissions.pending, recoveryCount: recovery.cards.count, hasProposal: watch.proposal != nil, healthCount: systemHealth.snapshot.alerts.count, snoozed: inbox.snoozed)
        HStack(spacing: 3) {
            if talk.isListening {
                Image(systemName: "mic.fill").accessibilityLabel("Listening")
            }
            if meeting.isMuted {
                Text("Muted · in a meeting").font(.caption)
            } else if viewModel.playback.isPlaying {
                Image(systemName: "waveform")
                    .accessibilityLabel("Pulsar speaking")
            } else {
                BrandMark(size: 18).opacity(viewModel.isMuted ? 0.4 : 1)
            }
            if inbox.unavailable && needs == 0 { Label("Unavailable", systemImage: "exclamationmark.circle").font(.caption) }
            else if needs > 0 { Label("\(needs)", systemImage: "hand.raised.fill").monospacedDigit().foregroundStyle(DesignTokens.warning).accessibilityLabel("Waiting on you: \(needs)") }
        }
    }
}

struct VoiceChatMenuItem: View {
    @ObservedObject private var talk = VoiceChatService.shared.talk
    var body: some View {
        Button(talk.state == .listening || talk.state == .preparing ? "Finish talking and send" : "Talk to Orchestrator") {
            VoiceChatService.shared.toggleFromMenu()
        }
        .disabled(talk.state == .finishing)
        .help("Hold \(VoiceChatService.shared.shortcutDescription) to talk; release to send")
    }
}
