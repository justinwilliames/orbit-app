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
            // The Orbit glyph as a template image, so macOS tints it for the
            // menu bar like every other status item. Muted dims it rather than
            // swapping in a "slash" glyph, which reads as gone and hides
            // among the system audio icons.
            if let glyph = OrbitGlyph.menuBar {
                Image(nsImage: glyph)
                    .opacity(appDelegate.viewModel.isMuted ? 0.4 : 1)
            } else {
                Image(systemName: appDelegate.viewModel.isMuted ? "waveform.circle" : "waveform.circle.fill")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
