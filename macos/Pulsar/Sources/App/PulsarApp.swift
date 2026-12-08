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
                VoiceChatMenuItem(viewModel: appDelegate.viewModel)
                DictationMenuItems()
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
    /// Replaced in tests.
    @ObservedObject var sessions = LiveSessionStore.shared
    @ObservedObject var workLog = WorkLogStore.shared
    @ObservedObject var meeting = MeetingAutoMute.shared
    @ObservedObject var dictation = DictationService.shared

    var body: some View {
        let needs = UserWaits(log: workLog.log, sessions: sessions.snapshot.sessions).count
        HStack(spacing: 3) {
            if meeting.isMuted {
                Text("Muted · in a meeting").font(.caption)
            } else {
                BrandMark(size: 18).opacity(viewModel.isMuted ? 0.4 : 1)
            }
            if dictation.isListening {
                Image(systemName: "waveform").accessibilityLabel("\(AppName.name) is listening")
            }
            if workLog.problem != nil && needs == 0 { Label("Unavailable", systemImage: "exclamationmark.circle").font(.caption) }
            else if needs > 0 { Label("\(needs)", systemImage: "hand.raised.fill").monospacedDigit().foregroundStyle(DesignTokens.warning).accessibilityLabel("Waiting on you: \(needs)") }
        }
    }
}

struct VoiceChatMenuItem: View {
    let viewModel: DashboardViewModel
    @ObservedObject private var meeting = MeetingAutoMute.shared
    var body: some View {
        LiveVoiceToolbarView(viewModel: viewModel, meeting: meeting)
    }
}
