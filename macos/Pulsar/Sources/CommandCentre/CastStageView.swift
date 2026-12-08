import SwiftUI

struct SidebarMaterial: View {
    var body: some View { DesignTokens.surfaceAlt }
}

/// The head of whoever is speaking, only while their voice plays. Otherwise nothing at all.
struct CastStageView: View {
    let viewModel: DashboardViewModel
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    /// The one head on screen, and whether it is up or on its way out.
    @State private var head: String?
    @State private var raised = false
    /// A line whose end was never reported: its head must not stay.
    @State private var overdue: String?
    /// Only the agent whose voice is playing. Who is working is on the live map.
    private var speaker: String? {
        active && viewModel.playback.speechAnimationActive && (overdue == nil || overdue != viewModel.playback.currentId) ? viewModel.playback.audibleCategory : nil
    }
    var body: some View {
        VStack(spacing: 4) {
            if let head { face(head) }
            if let error = viewModel.tapToTalk.error { Text(UserFacingText.line(error)).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: speaker, initial: true) { _, next in show(next) }
        .task(id: viewModel.playback.currentId) {
            guard let id = viewModel.playback.currentId, let length = viewModel.playback.totalDuration ?? viewModel.playback.duration else { return }
            do { try await SafeSleep.sleep(.seconds(max(1, length) + 3)) } catch { return }
            if viewModel.playback.currentId == id { overdue = id }
        }
        .task(id: active ? viewModel.playback.stage.idleSince : nil) {
            guard active, let idle = viewModel.playback.stage.idleSince else { return }
            do { try await SafeSleep.sleep(.seconds(max(0, idle.addingTimeInterval(CastStageState.idleReset).timeIntervalSinceNow))) } catch { return }
            viewModel.playback.stage.tick(at: Date())
        }
    }
    private func show(_ next: String?) {
        guard !reduceMotion else {
            var still = Transaction(animation: nil); still.disablesAnimations = true
            withTransaction(still) { head = next; raised = next != nil }
            return
        }
        if let next {
            // A second speaker takes the place at once: one head, never two.
            if head == nil { raised = false }
            withAnimation(.smooth(duration: 0.25, extraBounce: 0)) { head = next }
            withAnimation(.smooth(duration: 0.25, extraBounce: 0)) { raised = true }
        } else {
            withAnimation(.easeOut(duration: 0.2)) { raised = false } completion: {
                // Unless someone started speaking on the way out.
                if !raised { withAnimation(.easeOut(duration: 0.15)) { head = nil } }
            }
        }
    }
    private func face(_ category: String) -> some View {
        let drone = DroneRegistry.speaker(for: category), tint = droneColor(for: category)
        let speaking = speaker == category
        return VStack(spacing: 6) {
            EventButton(id: "CastStageView.viewmodel_talk", surface: "cast") { viewModel.talk(to: category) } label: {
                FaceView(category: category, size: 120,
                    amplitude: speaking && !reduceMotion ? viewModel.lipSync.amplitude : 0,
                    portraitManager: viewModel.portraitManager, animated: speaking)
                    .overlay { AvatarShape().strokeBorder(tint, lineWidth: contrast == .increased ? 4 : 2) }
                    .frame(width: 120, height: 120)
            }
            .buttonStyle(CastHeadButtonStyle(reduceMotion: reduceMotion))
            .help("\(drone.role) · Hear about recent work")
            .accessibilityLabel(AgentPresentation.shared.personasEnabled ? drone.name : drone.role)
            .accessibilityValue("Speaking")
            .accessibilityIdentifier("cast-head-" + category)
            VStack(spacing: 2) {
                Text(AgentPresentation.shared.personasEnabled ? drone.name : drone.role).font(.headline)
                if AgentPresentation.shared.personasEnabled { Text(DroneRegistry.role(for: category)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary) }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .scaleEffect(raised || reduceMotion ? 1 : 0.3).opacity(raised ? 1 : 0)
        .allowsHitTesting(raised)
        .transition(.identity)
    }
}

struct CastHeadButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(AvatarShape())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(.snappy(duration: 0.25), value: configuration.isPressed)
    }
}
