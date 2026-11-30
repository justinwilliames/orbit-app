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
                             size: DesignTokens.Space.xxl + DesignTokens.Space.lg,
                             voiceColor: DesignTokens.accent,
                             portraitManager: viewModel.portraitManager,
                             droneName: category)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(category.capitalized).fontWeight(.semibold)
                        Text(DroneRegistry.role(for: category)).foregroundStyle(DesignTokens.textSecondary)
                    }
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    Text(viewModel.playback.currentText ?? "")
                        .font(.system(size: DesignTokens.TypeSize.body))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Quiet")
                    .font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(DesignTokens.textTertiary)
            }
            Spacer(minLength: DesignTokens.Space.sm)
            Button { showsHistory.toggle() } label: {
                Icon(.messagesSquare)
            }
            .buttonStyle(.plain)
            .foregroundStyle(DesignTokens.textSecondary)
            .accessibilityLabel("Recent spoken lines")
            .help("Recent spoken lines")
            .popover(isPresented: $showsHistory) {
                ScrollView {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                        Text("Recent lines").font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
                        if viewModel.playback.recentLines.isEmpty {
                            Text("No spoken lines yet").foregroundStyle(DesignTokens.textSecondary)
                        }
                        ForEach(viewModel.playback.recentLines) { line in
                            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                                Text("\(line.category.capitalized) · \(DroneRegistry.role(for: line.category))")
                                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                                    .foregroundStyle(DesignTokens.textSecondary)
                                Text(line.text).textSelection(.enabled)
                            }
                        }
                    }
                    .font(.system(size: DesignTokens.TypeSize.body))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DesignTokens.Space.lg)
                }
                .frame(width: 360, height: 240)
                .foregroundStyle(DesignTokens.textPrimary)
                .background(DesignTokens.surface)
            }
        }
        .padding(isSpeaking ? DesignTokens.Space.md : 0)
        .frame(minHeight: DesignTokens.Space.xl)
        .background(isSpeaking ? DesignTokens.raisedSurface : .clear, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).strokeBorder(isSpeaking ? DesignTokens.border : .clear))
        .foregroundStyle(DesignTokens.textPrimary)
    }
}
