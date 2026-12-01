import Foundation
import Observation

/// Shared by every identity surface. The daemon owns persistence and broadcasts changes.
@Observable final class AgentPresentation: @unchecked Sendable {
    static let shared = AgentPresentation()
    var personasEnabled = PulsarConfig.shared.personasEnabled
    var generateLines = PulsarConfig.shared.generateLines
    static let tagline = "Pulsar tells you when your AI is done, so you can stop watching the screen."

    static func name(_ drone: DroneRegistry.Drone, personas: Bool) -> String { personas ? drone.personaName : drone.role }
    static func symbol(for category: String?) -> String { DroneRegistry.speaker(for: category).symbol }
    static func plainLine(_ text: String) -> String {
        var result = text
        for drone in DroneRegistry.drones {
            result = result.replacingOccurrences(of: "\\b" + NSRegularExpression.escapedPattern(for: drone.personaName) + "\\b",
                with: drone.role, options: [.regularExpression, .caseInsensitive])
        }
        return result
    }
    static func neutralSpeech(category: String?, context: CastWorkContext) -> String {
        let title = DroneRegistry.role(for: category)
        let status = context.facts.first.map(plainLine) ?? "No recent status to report."
        return String((title + ": " + status).prefix(180))
    }
    static func voiceLabel(_ id: String) -> String {
        let parts = id.split(separator: "_", maxSplits: 1)
        guard parts.count == 2 else { return "Default voice" }
        return parts[1].capitalized + (parts[0].hasPrefix("b") ? " (UK)" : " (US)")
    }
}
