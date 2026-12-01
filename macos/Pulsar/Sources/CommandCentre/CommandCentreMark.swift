import SwiftUI

/// Seat identity is independent of the dispatched drone roster. Atlas is always a drone.
enum SeatMarkIdentity: Equatable {
    case commandCentre
    case portrait(String)

    init(category: String) {
        let key = category.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch key {
        case "commandcentre": self = .commandCentre
        case "orchestrator": self = .portrait("pulsar")
        default: self = .portrait(DroneRegistry.resolvedCategory(category))
        }
    }

    var portraitCategory: String? {
        if case let .portrait(category) = self { return category }
        return nil
    }
}

/// Original Orbit core, shared by Command Centre, workload chips, toolbar and speech strip.
struct CommandCentreMark: View {
    var size: CGFloat = 34
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12, paused: !animated || reduceMotion)) { timeline in
            let time = animated && !reduceMotion ? timeline.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [DesignTokens.accent.opacity(0.3), .clear],
                                         center: .center, startRadius: 0, endRadius: size * 0.5))
                Circle()
                    .stroke(DesignTokens.accent.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 7]))
                    .frame(width: size * 0.94, height: size * 0.94)
                    .rotationEffect(.degrees(time.truncatingRemainder(dividingBy: 60) * 6))
                BrandMark(size: size * 0.8)
                    .shadow(color: DesignTokens.accent.opacity(0.45), radius: size * 0.12)
            }
            .scaleEffect(1 + sin(time * .pi / 2) * 0.025)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Command Centre")
    }
}
