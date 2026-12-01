import SwiftUI

enum SpeakingStripStatus {
    static func label(activeCount: Int, speakingDrone: String?) -> String {
        if let speakingDrone { return speakingDrone }
        return activeCount == 0 ? "Quiet" : plural(activeCount, "active", "active")
    }
}

struct SpeakingStrip: View {
    var activeCount: Int = 0
    let viewModel: DashboardViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsHistory = false

    private var isSpeaking: Bool {
        viewModel.playback.isPlaying
    }

    private var category: String {
        let raw = viewModel.playback.currentAgentCategory ?? "pulsar"
        if SeatMarkIdentity(category: raw) == .commandCentre { return "command-centre" }
        return DroneRegistry.resolvedCategory(raw)
    }

    var body: some View {
        HStack(spacing: DesignTokens.Space.md) {
            if isSpeaking {
                if SeatMarkIdentity(category: category) == .commandCentre {
                    CommandCentreMark(size: 20)
                } else {
                    PortraitView(voiceName: DroneRegistry.speaker(for: category).name,
                             amplitude: reduceMotion ? 0 : viewModel.lipSync.amplitude,
                             size: 20,
                             voiceColor: droneColor(for: category),
                             portraitManager: viewModel.portraitManager,
                             droneName: category)
                        .clipShape(RoundedRectangle(cornerRadius: category == "pulsar" ? DesignTokens.Radius.large : 20 * 0.22,
                                                    style: .continuous))
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(SpeakingStripStatus.label(activeCount: activeCount, speakingDrone: category == "command-centre" ? "Command Centre" : DroneRegistry.speaker(for: category).name)).fontWeight(.semibold).foregroundStyle(droneColor(for: category))
                        Text(category == "command-centre" ? "" : DroneRegistry.role(for: category)).foregroundStyle(droneColor(for: category))
                    }
                    .pulsarText(.label)
                    Text(viewModel.playback.currentText ?? "")
                        .pulsarText(.body)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
            } else {
                Text(SpeakingStripStatus.label(activeCount: activeCount, speakingDrone: nil))
                    .pulsarText(.label)
                    .foregroundStyle(DesignTokens.textTertiary)
            }
            Spacer(minLength: DesignTokens.Space.sm)
            Button { showsHistory.toggle() } label: {
                Icon(.list)
            }
            .buttonStyle(GhostButtonStyle())
            .foregroundStyle(DesignTokens.textSecondary)
            .accessibilityLabel("Speech history")
            .help("Speech history")
            .popover(isPresented: $showsHistory) {
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                        Text("Recent lines").pulsarText(.title)
                        if viewModel.playback.recentLines.isEmpty {
                            Text("No spoken lines yet").foregroundStyle(DesignTokens.textSecondary)
                        }
                        ForEach(viewModel.playback.recentLines) { line in
                            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                                Text("\(DroneRegistry.speaker(for: line.category).name) · \(DroneRegistry.role(for: line.category))")
                                    .pulsarText(.label)
                                    .foregroundStyle(DesignTokens.textSecondary)
                                Text(line.text).textSelection(.enabled)
                            }
                        }
                    }
                    .pulsarText(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Space.lg)
                }
                .frame(width: 360, height: 240)
                .foregroundStyle(DesignTokens.textPrimary)
                .background(DesignTokens.raised)
            }
        }
        .frame(height: 28)
        .background(isSpeaking ? DesignTokens.raised : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).strokeBorder(isSpeaking ? DesignTokens.border : .clear))
        .foregroundStyle(DesignTokens.textPrimary)
        .overlay(alignment: .topLeading) {
            if isSpeaking {
                Text(viewModel.playback.currentText ?? "")
                    .pulsarText(.body).lineLimit(3).padding(12)
                    .frame(maxWidth: 480, alignment: .leading)
                    .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
                    .offset(y: 30).allowsHitTesting(false).accessibilityHidden(true)
            }
        }.zIndex(10)
    }
}
