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
        }
        .menuBarExtraStyle(.window)
    }
}

/// The Orbit glyph as a template image, so macOS tints it like every other
/// status item, plus how many things are waiting on the user. Muted dims the
/// glyph rather than swapping in a "slash" variant, which reads as gone.
private struct MenuBarLabel: View {
    let viewModel: DashboardViewModel
    @ObservedObject var store: AgentMapStore

    var body: some View {
        let needs = store.snapshot.needsRequestCount
        HStack(spacing: 3) {
            if viewModel.playback.isPlaying {
                Image(systemName: "waveform")
                    .accessibilityLabel("Pulsar speaking")
            } else if let glyph = OrbitGlyph.menuBar {
                Image(nsImage: glyph).opacity(viewModel.isMuted ? 0.4 : 1)
            } else {
                Image(systemName: viewModel.isMuted ? "waveform.circle" : "waveform.circle.fill")
            }
            if needs > 0 { Text("\(needs)").monospacedDigit() }
        }
    }
}
