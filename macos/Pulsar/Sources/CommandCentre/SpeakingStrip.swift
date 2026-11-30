import SwiftUI

struct SpeakingStrip: View {
    let viewModel: DashboardViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsHistory = false

    private var isSpeaking: Bool {
        viewModel.speechSurface == .strip && viewModel.playback.isPlaying
    }

    private var category: String {
        DroneRegistry.drone(for: viewModel.playback.currentAgentCategory ?? "pulsar")?.category ?? "pulsar"
    }

    var body: some View {
        HStack(spacing: DesignTokens.Space.md) {
            if isSpeaking {
                PortraitView(voiceName: category.capitalized,
                             amplitude: reduceMotion ? 0 : viewModel.lipSync.amplitude,
                             size: 20,
                             voiceColor: DesignTokens.accent,
                             portraitManager: viewModel.portraitManager,
                             droneName: category)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(category.capitalized).fontWeight(.semibold)
                        Text(DroneRegistry.role(for: category)).foregroundStyle(DesignTokens.textSecondary)
                    }
                    .pulsarText(.label)
                    Text(viewModel.playback.currentText ?? "")
                        .pulsarText(.body)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
            } else {
                Text("Speech history")
                    .pulsarText(.label)
                    .foregroundStyle(DesignTokens.textTertiary)
            }
            Spacer(minLength: DesignTokens.Space.sm)
            Button { showsHistory.toggle() } label: {
                Icon(.messagesSquare)
            }
            .buttonStyle(GhostButtonStyle())
            .foregroundStyle(DesignTokens.textSecondary)
            .accessibilityLabel("Recent spoken lines")
            .help("Recent spoken lines")
            .popover(isPresented: $showsHistory) {
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                        Text("Recent lines").pulsarText(.title)
                        if viewModel.playback.recentLines.isEmpty {
                            Text("No spoken lines yet").foregroundStyle(DesignTokens.textSecondary)
                        }
                        ForEach(viewModel.playback.recentLines) { line in
                            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                                Text("\(line.category.capitalized) · \(DroneRegistry.role(for: line.category))")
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
