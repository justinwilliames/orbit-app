import SwiftUI

// The map's motion rule (MapMotionLayer): every animation is finite and starts from a real event,
// with no timer, repeat or idle movement. So each state's motion plays one cycle when the node
// enters that state, then holds its resting look. Nothing plays for a state already present when
// the map mounts, and a still picture of the map is the same however long it has been open.

/// The status ring around a map portrait. It sits outside the cast keyline, so the drone keeps its
/// own colour and the state reads as a second ring. Reduce Motion draws every ring still.
struct AgentStatusRing: View {
    let status: AgentMapStatus
    let cast: Color
    /// The portrait's diameter, already at the interface size.
    let diameter: CGFloat
    let scale: (CGFloat) -> CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias T = DesignTokens.MapStatus
    private var width: CGFloat { scale(T.ringWidth) }
    private var ring: CGFloat { diameter + 2 * (scale(T.ringGap) + width) }

    var body: some View {
        Color.clear.frame(width: ring, height: ring)
            // One cycle, 0 to 1, when the state changes; the resting look is cycle 0.
            .keyframeAnimator(initialValue: 0.0, trigger: status.kind) { content, cycle in
                content.overlay { marks(cycle: reduceMotion ? 0 : cycle) }
            } keyframes: { _ in
                LinearKeyframe(1.0, duration: period)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    /// How long this state's one cycle lasts.
    private var period: TimeInterval {
        switch status {
        case .thinking: return T.breathPeriod
        case .runningCommand: return T.arcPeriod
        case .waitingOnHelpers: return T.orbitPeriod
        default: return DesignTokens.Motion.reveal
        }
    }

    /// The ring at a point in its cycle. Cycle 0 and cycle 1 look the same, so it ends where it rests.
    @ViewBuilder private func marks(cycle: Double) -> some View {
        switch status {
        case .thinking:
            // One breath: down to the low strength and back.
            let dip = sin(cycle * .pi)
            Circle().stroke(cast.opacity(T.breathHigh - (T.breathHigh - T.breathLow) * dip), lineWidth: width)
        case .runningCommand:
            Circle().stroke(cast.opacity(T.breathLow), lineWidth: width)
            Circle().trim(from: 0, to: T.arcLength)
                .stroke(cast, style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90 + cycle * 360))
        case .waitingOnHelpers(let count):
            let dots = min(count, T.helperDotCap)
            ForEach(0..<dots, id: \.self) { index in
                Circle().fill(cast).frame(width: scale(T.helperDot), height: scale(T.helperDot))
                    .offset(y: -ring / 2 + width / 2)
                    .rotationEffect(.degrees((Double(index) / Double(dots) + cycle) * 360))
            }
        case .needsYou:
            Circle().stroke(DesignTokens.warning, lineWidth: width)
        case .error:
            Circle().stroke(DesignTokens.danger, lineWidth: width)
        case .stalled:
            Circle().stroke(DesignTokens.warning, style: StrokeStyle(lineWidth: width, dash: T.stalledDash.map(scale)))
        case .speaking, .done, .stopped, .idle, .waitingOutside:
            EmptyView()
        }
    }
}

/// The corner badge on a map portrait: what kind of state, in a glyph.
struct AgentStatusBadge: View {
    let status: AgentMapStatus
    let cast: Color
    let scale: (CGFloat) -> CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias T = DesignTokens.MapStatus

    static func symbol(_ status: AgentMapStatus) -> String? {
        switch status {
        // Needs you is the map's own warning dot, drawn by the map with `AgentNeedsYouGlyph`.
        case .error: return "exclamationmark.triangle.fill"
        case .runningCommand: return "terminal.fill"
        case .waitingOutside: return "hourglass"
        case .done: return "checkmark"
        case .stopped: return "stop.fill"
        case .needsYou, .speaking, .waitingOnHelpers, .thinking, .stalled, .idle: return nil
        }
    }

    private var colours: (glyph: Color, fill: Color) {
        switch status {
        case .error: return (DesignTokens.surface, DesignTokens.danger)
        case .runningCommand: return (cast, DesignTokens.surface)
        case .done: return (DesignTokens.surface, DesignTokens.success)
        case .stopped: return (DesignTokens.surface, DesignTokens.textSecondary)
        default: return (DesignTokens.textSecondary, DesignTokens.surface)
        }
    }

    var body: some View {
        if let symbol = Self.symbol(status) {
            Image(systemName: symbol).font(.system(size: scale(T.badgeGlyph), weight: .bold)).foregroundStyle(colours.glyph)
                // Waiting outside: the hourglass turns over once when the wait starts.
                .keyframeAnimator(initialValue: 0.0, trigger: status.kind) { glyph, turn in
                    glyph.rotationEffect(.degrees(reduceMotion || Self.symbol(status) != "hourglass" ? 0 : turn * 180))
                } keyframes: { _ in
                    CubicKeyframe(1.0, duration: T.tickPeriod)
                }
                .frame(width: scale(T.badge), height: scale(T.badge))
                .background(colours.fill, in: Circle())
                .overlay(Circle().strokeBorder(DesignTokens.border, lineWidth: DesignTokens.Layout.border / 2))
                .accessibilityHidden(true)
        }
    }
}

/// The "!" inside the needs-you badge: one bounce when the wait starts, then it stays.
struct AgentNeedsYouGlyph: View {
    let scale: (CGFloat) -> CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounce = false

    var body: some View {
        Image(systemName: "exclamationmark").font(.system(size: scale(DesignTokens.MapStatus.badgeGlyph), weight: .bold))
            .foregroundStyle(DesignTokens.surface)
            .symbolEffect(.bounce, options: .nonRepeating, value: bounce)
            .onAppear { if !reduceMotion { bounce = true } }
            .accessibilityHidden(true)
    }
}

/// The line from a lead to a helper it waits on: lit, and it pulses once each time the number of
/// helpers changes.
struct AgentEdgePulse<S: Shape>: View {
    let shape: S
    let colour: Color
    let width: CGFloat
    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        shape.stroke(colour.opacity(DesignTokens.MapStatus.breathLow), style: StrokeStyle(lineWidth: width, lineCap: .round))
            .keyframeAnimator(initialValue: 0.0, trigger: trigger) { line, cycle in
                line.opacity(reduceMotion ? 1 : 1 + (DesignTokens.MapStatus.breathHigh / DesignTokens.MapStatus.breathLow - 1) * sin(cycle * .pi))
            } keyframes: { _ in
                LinearKeyframe(1.0, duration: DesignTokens.MapStatus.edgePulsePeriod)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
