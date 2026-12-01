import SwiftUI

/// A panel that slides in from the window's leading edge while someone speaks and slides
/// back 2.5 seconds after the line ends. It overlays the content, so the header never
/// changes height (the owner: "a dedicated window that expands from left to right when he
/// or one of the other agents have something to say").
struct SpeakingPanel: View {
    let viewModel: DashboardViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lingering = false
    @State private var lastText = ""
    @State private var lastCategory = "pulsar"
    /// Bumped on every speaking change; a pending hide only runs if it is still current.
    @State private var hideGeneration = 0

    static let width: CGFloat = 380
    /// How long the panel stays after a line ends before it slides back.
    static let linger: TimeInterval = 2.5

    private var isSpeaking: Bool { viewModel.playback.isPlaying }
    private var visible: Bool { isSpeaking || lingering }

    static func resolvedCategory(_ category: String?) -> String { DroneRegistry.resolvedCategory(category) }

    /// The speaker of the line on screen. While a line plays it comes only from that line's
    /// own agent field, defaulting to Pulsar, so an untagged line never inherits the previous
    /// drone's face or name. After the line ends, the panel keeps the speaker it just showed.
    static func speakerCategory(isSpeaking: Bool, agent: String?, last: String) -> String {
        let raw = isSpeaking ? (agent?.isEmpty == false ? agent! : "pulsar") : last
        if SeatMarkIdentity(category: raw) == .commandCentre { return "command-centre" }
        return Self.resolvedCategory(raw)
    }

    private var category: String {
        Self.speakerCategory(isSpeaking: isSpeaking, agent: viewModel.playback.currentAgentCategory, last: lastCategory)
    }

    private var text: String {
        // Word by word in time with the voice; the whole line under Reduce Motion or after it ends.
        guard isSpeaking else { return lastText }
        return reduceMotion ? (viewModel.playback.currentText ?? lastText) : viewModel.playback.revealedText
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if visible {
                panel
                    .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .timingCurve(0.16, 1, 0.3, 1, duration: 0.35), value: visible)
        .onChange(of: viewModel.playback.currentText) { _, new in
            if let new, !new.isEmpty { lastText = new }
            if new != nil { lastCategory = viewModel.playback.currentAgentCategory ?? "pulsar" }
        }
        .onChange(of: isSpeaking) { _, speaking in
            // A main-queue timer, not a Task: a Task.sleep here aborted the app with
            // swift_task_dealloc ("freed pointer was not the last allocation") once the
            // panel was preloaded at launch.
            hideGeneration += 1
            if speaking { lingering = false; return }
            lingering = true
            let generation = hideGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.linger) {
                if hideGeneration == generation { lingering = false }
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
            HStack(alignment: .center, spacing: DesignTokens.Space.md) {
                if SeatMarkIdentity(category: category) == .commandCentre {
                    CommandCentreMark(size: 140)
                } else {
                    PortraitView(voiceName: DroneRegistry.speaker(for: category).name,
                                 amplitude: reduceMotion || !isSpeaking ? 0 : viewModel.lipSync.amplitude,
                                 size: 140,
                                 voiceColor: droneColor(for: category),
                                 portraitManager: viewModel.portraitManager,
                                 droneName: category)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    Text(category == "command-centre" ? "Command Centre" : DroneRegistry.speaker(for: category).name).pulsarText(.title).foregroundStyle(droneColor(for: category))
                    if category != "command-centre" {
                        Text(DroneRegistry.role(for: category)).pulsarText(.label).foregroundStyle(droneColor(for: category))
                    }
                }
                Spacer(minLength: 0)

            }
            ScrollView {
                Text(text.isEmpty ? "Quiet" : text)
                    .font(.system(size: 17, weight: .regular))
                    .lineSpacing(4)
                    .foregroundStyle(text.isEmpty ? DesignTokens.textSecondary : DesignTokens.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(DesignTokens.Space.twenty)
        .frame(width: Self.width)
        .frame(maxHeight: 400, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous).strokeBorder(DesignTokens.border))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
        .padding(.leading, DesignTokens.Space.lg)
        .padding(.top, DesignTokens.Space.md)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Speaking: " + (category == "command-centre" ? "Command Centre" : DroneRegistry.speaker(for: category).name))
    }
}
