import SwiftUI

/// The status ring around a map portrait. It sits outside the cast keyline, so the drone keeps its
/// own colour and the state reads as a second ring. Reduce Motion draws every ring still.
struct AgentStatusRing: View {
    let status: AgentMapStatus
    let cast: Color
    /// The portrait's diameter, already at the interface size.
    let diameter: CGFloat
    let scale: (CGFloat) -> CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    private typealias T = DesignTokens.MapStatus
    private var width: CGFloat { scale(T.ringWidth) }
    private var ring: CGFloat { diameter + 2 * (scale(T.ringGap) + width) }

    var body: some View {
        ZStack {
            switch status {
            case .thinking:
                Circle().stroke(cast.opacity(reduceMotion ? T.breathHigh : (phase ? T.breathHigh : T.breathLow)), lineWidth: width)
            case .runningCommand:
                Circle().stroke(cast.opacity(T.breathLow), lineWidth: width)
                Circle().trim(from: 0, to: T.arcLength)
                    .stroke(cast, style: StrokeStyle(lineWidth: width, lineCap: .round))
                    .rotationEffect(.degrees(!reduceMotion && phase ? 270 : -90))
            case .waitingOnHelpers(let count):
                let dots = min(count, T.helperDotCap)
                ForEach(0..<dots, id: \.self) { index in
                    Circle().fill(cast).frame(width: scale(T.helperDot), height: scale(T.helperDot))
                        .offset(y: -ring / 2 + width / 2)
                        .rotationEffect(.degrees(Double(index) / Double(dots) * 360 + (!reduceMotion && phase ? 360 : 0)))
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
        .frame(width: ring, height: ring)
        .allowsHitTesting(false).accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion, let period else { return }
            withAnimation(animation(period)) { phase = true }
        }
    }

    /// How long one loop of this state's motion lasts; nil when it holds still.
    private var period: TimeInterval? {
        switch status {
        case .thinking: return T.breathPeriod
        case .runningCommand: return T.arcPeriod
        case .waitingOnHelpers: return T.orbitPeriod
        default: return nil
        }
    }
    private func animation(_ period: TimeInterval) -> Animation {
        if case .thinking = status { return .easeInOut(duration: period / 2).repeatForever(autoreverses: true) }
        return .linear(duration: period).repeatForever(autoreverses: false)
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
            glyph(symbol)
                .frame(width: scale(T.badge), height: scale(T.badge))
                .background(colours.fill, in: Circle())
                .overlay(Circle().strokeBorder(DesignTokens.border, lineWidth: DesignTokens.Layout.border / 2))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func glyph(_ symbol: String) -> some View {
        let image = Image(systemName: symbol).font(.system(size: scale(T.badgeGlyph), weight: .bold)).foregroundStyle(colours.glyph)
        switch status {
        case .waitingOutside where !reduceMotion:
            // A slow tick: the hourglass turns over once a period.
            TimelineView(.periodic(from: .now, by: T.tickPeriod)) { context in
                let turns = Int(context.date.timeIntervalSinceReferenceDate / T.tickPeriod)
                image.rotationEffect(.degrees(turns.isMultiple(of: 2) ? 0 : 180))
                    .animation(DesignTokens.Motion.easeOutExpo, value: turns)
            }
        default:
            image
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

/// The line from a lead to a helper it waits on, pulsing while it waits.
struct AgentEdgePulse<S: Shape>: View {
    let shape: S
    let colour: Color
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false

    var body: some View {
        shape.stroke(colour.opacity(reduceMotion ? DesignTokens.MapStatus.breathHigh
                                    : (on ? DesignTokens.MapStatus.breathHigh : DesignTokens.MapStatus.breathLow)),
                     style: StrokeStyle(lineWidth: width, lineCap: .round))
            .allowsHitTesting(false).accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: DesignTokens.MapStatus.edgePulsePeriod / 2).repeatForever(autoreverses: true)) { on = true }
            }
    }
}
