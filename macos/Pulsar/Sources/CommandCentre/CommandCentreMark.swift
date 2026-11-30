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
        default: self = .portrait(category)
        }
    }

    var portraitCategory: String? {
        if case let .portrait(category) = self { return category }
        return nil
    }
}

/// Neutral planet core, shared by the map, workload chips, toolbar and speech strip.
struct CommandCentreMark: View {
    var size: CGFloat = 34
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated || reduceMotion)) { timeline in
            let time = animated && !reduceMotion ? timeline.date.timeIntervalSinceReferenceDate : 0
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [DesignTokens.accent.opacity(0.3), .clear],
                                         center: .center, startRadius: 0, endRadius: size * 0.5))
                Circle()
                    .fill(RadialGradient(colors: [DesignTokens.accentText, DesignTokens.accent, DesignTokens.accentStrong],
                                         center: .init(x: 0.3, y: 0.25), startRadius: 0, endRadius: size * 0.62))
                    .frame(width: size * 0.64, height: size * 0.64)
                    .shadow(color: DesignTokens.accent.opacity(0.45), radius: size * 0.12)
                Ellipse()
                    .stroke(DesignTokens.accentText, lineWidth: max(1, size * 0.015))
                    .frame(width: size * 0.94, height: size * 0.3)
                    .rotationEffect(.degrees(20))
            }
            .scaleEffect(1 + sin(time * .pi / 2) * 0.025)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Command Centre")
    }
}
