import SwiftUI

/// Settings > Voice: how loud every spoken line plays. Moving it changes the line playing now.
/// It never mutes or unmutes, and never touches the Mac's volume.
struct VoiceVolumeRow: View {
    static let step = 0.05
    private let config: PulsarConfig
    @State private var volume: Double
    @State private var error: String?

    init(config: PulsarConfig = .shared) {
        self.config = config
        _volume = State(initialValue: config.voiceVolume)
    }

    static func percentLabel(_ value: Double) -> String { "\(Int((value * 100).rounded()))%" }

    private var binding: Binding<Double> {
        Binding(get: { volume }, set: { value in
            guard value != volume else { return }
            do {
                try config.setVoiceVolume(value)
                error = nil
            } catch { self.error = "Couldn’t save the voice volume. " + error.localizedDescription }
            volume = config.voiceVolume
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
            HStack(spacing: DesignTokens.Space.md) {
                Text("Voice volume")
                Icon(volume == 0 ? .volumeX : .volume2).foregroundStyle(DesignTokens.textSecondary)
                Slider(value: binding, in: 0...1, step: Self.step) { Text("Voice volume") }
                    .labelsHidden()
                    .accessibilityValue(Self.percentLabel(volume))
                    .accessibilityIdentifier("settings.voiceVolume")
                Text(Self.percentLabel(volume))
                    .monospacedDigit()
                    .frame(minWidth: DesignTokens.scaled(40), alignment: .trailing)
                    .accessibilityHidden(true)
            }
            Text("Sets how loud Orbit’s voices are. Your Mac’s volume and the mute setting stay as they are.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.danger)
            }
        }
        .onAppear { volume = config.voiceVolume }
    }
}
