import Combine
import Sparkle
import SwiftUI

/// Tracks whether Sparkle is currently able to start a check — it can't
/// while a check or install is already in flight, so the button disables
/// itself. This mirrors Sparkle's documented SwiftUI integration pattern
/// (publisher on `canCheckForUpdates` → `@Published`).
@MainActor
final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false

    init(updater: SPUUpdater) {
        updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }
}

/// The "Updates" block in Settings — shows the running version and a manual
/// "Check for Updates…" button. Sparkle handles the rest (download, EdDSA
/// signature validation against SUPublicEDKey, in-place install + relaunch).
struct CheckForUpdatesView: View {
    private let releasesURL = URL(string: "https://github.com/justinwilliames/pulsar-by-orbit/releases/latest")!
    private let updater: SPUUpdater
    @StateObject private var viewModel: CheckForUpdatesViewModel

    init(updater: SPUUpdater) {
        self.updater = updater
        _viewModel = StateObject(wrappedValue: CheckForUpdatesViewModel(updater: updater))
    }

    private var appVersion: String {
        PulsarAppInfo.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("UPDATES")
                .font(.caption.weight(.semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            HStack(alignment: .center, spacing: 10) {
                Text("Version \(appVersion)")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.textSecondary)
                Spacer()
                if AppDelegate.isPrivateDistribution {
                    Link(destination: releasesURL) {
                        Label("Open Releases", systemImage: "arrow.up.right.square")
                    }
                    .controlSize(.small)
                } else {
                    Button("Check for Updates…") {
                        updater.checkForUpdates()
                    }
                    .controlSize(.small)
                    .disabled(!viewModel.canCheckForUpdates)
                }
            }

            if AppDelegate.isPrivateDistribution {
                Text("This private build updates through authenticated GitHub Releases.")
                    .font(.caption2)
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
