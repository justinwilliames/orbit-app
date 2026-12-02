import SwiftUI

struct SidebarMaterial: View {
    var body: some View { DesignTokens.surfaceAlt }
}

/// One stable view per cast identity; only transforms change during a place swap.
struct CastStageView: View {
    let viewModel: DashboardViewModel
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var presenceTime = Date()
    @FocusState private var focusedRole: String?
    @Namespace private var heads
    private var stage: String { viewModel.playback.stage.category }
    private var presence: CastPresence { viewModel.castPresence(at: presenceTime) }
    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let small: CGFloat = CastStageGeometry.homeSize
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !active || reduceMotion || !viewModel.playback.speechAnimationActive || viewModel.playback.audibleCategory == nil)) { clock in
                let time = clock.date.timeIntervalSinceReferenceDate
                ZStack(alignment: .topLeading) {
                    ForEach(DroneRegistry.drones, id: \.category) { drone in
                        let index = CastStageState.homes[drone.category] ?? 0
                        let centre = stage == drone.category
                        let speaking = active && centre && viewModel.playback.speechAnimationActive && viewModel.playback.audibleCategory == drone.category
                        let reacting = viewModel.tapToTalk.reactions[drone.category] ?? 0
                        let tint = drone.color
                        EventButton(id: "CastStageView.viewmodel_talk", surface: "cast") { viewModel.talk(to: drone.category) } label: {
                            FaceView(category: drone.category, size: 120,
                                amplitude: speaking && active && !reduceMotion ? viewModel.lipSync.amplitude : 0,
                                portraitManager: centre ? viewModel.portraitManager : nil,
                                animated: active && speaking)
                                .overlay { AvatarShape().strokeBorder(tint.opacity(speaking ? 1 : 0), lineWidth: contrast == .increased ? 4 : 2) }
                                .shadow(color: tint.opacity(speaking ? 0.65 : 0), radius: 10)
                                .frame(width: 120, height: 120)
                        }
                        .buttonStyle(CastHeadButtonStyle(reduceMotion: reduceMotion))
                        .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion || !active ? 0 : reacting)
                        .phaseAnimator([false, true], trigger: active && !reduceMotion ? reacting : 0) { content, phase in
                            content.scaleEffect(reduceMotion || !active ? 1 : phase ? 0.94 : 1)
                                .shadow(color: tint.opacity(active && !reduceMotion && phase ? 0.7 : 0), radius: 8)
                        } animation: { _ in active && !reduceMotion ? .snappy(duration: 0.25) : nil }
                        .scaleEffect(centre ? 1 : small / 120)
                        .scaleEffect(speaking && !reduceMotion ? 1 + Double(viewModel.lipSync.amplitude) * 0.05 + PulsarPulse.pulse(at: time) * 0.015 : 1)
                        .offset(y: speaking && !reduceMotion ? sin(time * 1.1) * 2.5 : 0)
                        .matchedGeometryEffect(id: drone.category, in: heads, properties: .position, isSource: !reduceMotion)
                        .position(CastStageGeometry.point(category: drone.category, stage: stage, width: width))
                        .opacity(centre || presence.present.contains(drone.category) ? 1 : presence.queued.contains(drone.category) ? 0.9 : 0.65)
                        .zIndex(centre ? 2 : 1)
                        .help("\(drone.role) · Hear about recent work")
                        .focused($focusedRole, equals: drone.category)
                        .accessibilityLabel(AgentPresentation.shared.personasEnabled ? drone.name : drone.role)
                        .accessibilityValue(speaking ? "Speaking" : presence.queued.first == drone.category ? "Next to speak" : centre ? "Last speaker" : "Home slot \(index + 1)")
                        .accessibilityIdentifier("cast-head-" + drone.category)
                    }
                    ForEach(DroneRegistry.drones, id: \.category) { drone in
                        let home = CastStageGeometry.home(category: drone.category, width: width)
                        let selected = stage == drone.category
                        EventButton(id: "CastStageView.viewmodel_talk_2", surface: "cast") { viewModel.talk(to: drone.category) } label: {
                            HStack(spacing: 3) {
                                if selected { Image(systemName: "checkmark.circle.fill") }
                                Text(drone.role).fixedSize(horizontal: false, vertical: true)
                            }
                            .font(.system(size: 11, weight: selected ? .semibold : .regular))
                            .multilineTextAlignment(.leading)
                            .frame(width: max(60, width / 2 - 52), height: 44, alignment: .leading)
                        }
                        .buttonStyle(SecondaryButtonStyle(selected: selected))
                        .position(x: home.x + width / 4 + 6, y: home.y)
                        .accessibilityLabel(drone.role)
                        .accessibilityValue(selected ? "Selected" : "Hear about recent work")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                    VStack(spacing: 2) {
                        Text("✓ Selected · " + (AgentPresentation.shared.personasEnabled ? DroneRegistry.speaker(for: stage).name : DroneRegistry.role(for: stage))).font(.system(size: 13, weight: .semibold))
                        if AgentPresentation.shared.personasEnabled {
                            Text(DroneRegistry.role(for: stage)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                        }
                    }.frame(width: width).position(x: width / 2, y: 150)
                }
                .id(reduceMotion ? stage : "cast")
                .transition(.opacity)
                .animation(active && viewModel.playback.speechAnimationActive && !reduceMotion ? .smooth(duration: 0.25, extraBounce: 0) : nil, value: stage)
                }.animation(active && viewModel.playback.speechAnimationActive && reduceMotion ? .easeOut(duration: 0.2) : nil, value: stage)
            }.frame(height: CastStageGeometry.height)
            if let next = presence.queued.first {
                Text("Next: " + DroneRegistry.speaker(for: next).name).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
            }
            if let error = viewModel.tapToTalk.error { Text(UserFacingText.line(error)).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
        .background(SidebarMaterial())
        .task(id: active ? viewModel.playback.stage.idleSince : nil) {
            guard active else { return }
            presenceTime = Date()
            guard let idle = viewModel.playback.stage.idleSince else { return }
            // Two finite wakeups: expire the lingering speaker, then reset the stage.
            for delay in [6.0, CastStageState.idleReset] {
                do { try await SafeSleep.sleep(.seconds(max(0, idle.addingTimeInterval(delay).timeIntervalSinceNow))) }
                catch { return }
                presenceTime = Date()
                viewModel.playback.stage.tick(at: presenceTime)
            }
        }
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
