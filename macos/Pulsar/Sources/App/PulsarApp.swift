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

        Settings {
            SettingsView(viewModel: appDelegate.viewModel, updater: appDelegate.updaterController.updater, store: appDelegate.agentStore)
                .frame(width: 620, height: 680)
        }
    }
}

/// The Orbit glyph as a template image, so macOS tints it like every other
/// status item, plus how many things are waiting on the user. Muted dims the
/// glyph rather than swapping in a "slash" variant, which reads as gone.
private struct MenuBarLabel: View {
    let viewModel: DashboardViewModel
    @ObservedObject var store: AgentMapStore
    @ObservedObject private var inbox = AnswerInbox.shared

    var body: some View {
        let needs = inbox.snapshot.needsYou.count
        HStack(spacing: 3) {
            if viewModel.playback.isPlaying {
                Image(systemName: "waveform")
                    .accessibilityLabel("Pulsar speaking")
            } else {
                BrandMark(size: 18).opacity(viewModel.isMuted ? 0.4 : 1)
            }
            if needs > 0 { Label("\(needs)", systemImage: "hand.raised.fill").monospacedDigit().foregroundStyle(DesignTokens.warning).accessibilityLabel("Waiting on you: \(needs)") }
        }
    }
}
