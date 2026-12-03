import SwiftUI

/// Typed view of Resources/cast.json: the single source for speaker identity,
/// assets, voices, area ownership and personality. Loaded exactly once.
enum DroneRegistry {
    struct MotionTrait: Codable, Sendable {
        let bobAmplitude: CGFloat
        let bobFrequency: Double
        let activeScale: CGFloat
    }
    struct Personality: Codable, Sendable {
        let humour: String
        let bio: String
        let talk: String
        let examples: [String]
    }
    struct Drone: Codable, Sendable {
        var category: String = ""
        let personaName: String
        var name: String { AgentPresentation.name(self, personas: AgentPresentation.shared.personasEnabled) }
        let symbol: String
        let tapPrefix: String
        let idleLine: String
        let role: String
        let kokoroVoice: String
        let nativeVoice: String
        let portraitAsset: String
        let mouthFramePrefix: String
        let blinkAsset: String
        let colour: String
        let lightColour: String
        let darkColour: String
        let areas: [String]
        let agentTypes: [String]
        let keywords: [String]
        let routingPriority: Int
        let badge: String
        let pronouns: String
        let motion: MotionTrait
        let personality: Personality?
        var voice: String { nativeVoice }
        var color: Color { DesignTokens.castRing(for: category) }
        enum CodingKeys: String, CodingKey {
            case personaName = "name"
            case symbol, tapPrefix, idleLine, role, kokoroVoice, nativeVoice, portraitAsset, mouthFramePrefix,
                 blinkAsset, colour, lightColour, darkColour, areas, agentTypes, keywords, routingPriority, badge, pronouns, motion, personality
        }
    }
    private struct Cast: Decodable {
        let promptPreamble: String
        let promptGuardrails: String
        let drones: [String: Drone]
    }
    private static let cast: Cast = {
        guard let url = PulsarResources.url(forResource: "cast", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let cast = try? JSONDecoder().decode(Cast.self, from: data) else {
            preconditionFailure("Bundled cast.json is missing or invalid")
        }
        return cast
    }()
    static let drones: [Drone] = cast.drones.keys.sorted().map { key in
        var drone = cast.drones[key]!
        drone.category = key
        return drone
    }
    static let categories = drones.map(\.category)
    static let pulsarVoice = cast.drones["pulsar"]!.nativeVoice
    static let pulsarMotion = cast.drones["pulsar"]!.motion
    static var promptPreamble: String { cast.promptPreamble }
    /// Always placed right after the preamble: the persona changes voice, never what is allowed.
    static var promptGuardrails: String { cast.promptGuardrails }
    static func resolvedCategory(_ category: String?) -> String {
        let key = (category ?? "pulsar").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key == "orchestrator" { return "pulsar" }
        if key == "unknown" { return "atlas" }
        return cast.drones[key] == nil ? "pulsar" : key
    }
    static func speaker(for category: String?) -> Drone {
        drones.first { $0.category == resolvedCategory(category) }!
    }
    static func drone(for category: String?) -> Drone? {
        guard let category else { return nil }
        return drones.first { $0.category == category.lowercased() }
    }
    static func category(forVoice voice: String) -> String? {
        drones.first { $0.nativeVoice.caseInsensitiveCompare(voice) == .orderedSame || $0.kokoroVoice == voice }?.category
    }
    static func category(forArea area: String) -> String {
        drones.first { $0.areas.contains(area.lowercased().trimmingCharacters(in: .whitespaces)) }?.category ?? "atlas"
    }
    /// One assignment for every session surface. Swift's randomized Hasher is unsuitable here.
    static func assignedCategory(id: String, title: String = "", type: String? = nil,
                                 description: String? = nil, toolMix: [String] = [], explicit: String? = nil) -> String {
        if id.contains("/agent-") || id.hasPrefix("worker-") || id.hasPrefix("codex-") {
            if let explicit = explicit?.lowercased(), WorkerCasting.generalists.contains(explicit) { return explicit }
            return WorkerCasting.choose(.init(description: [title, description ?? ""].joined(separator: " "), type: type, tools: Set(toolMix))).category
        }
        if let explicit, drone(for: explicit) != nil { return explicit.lowercased() }
        let context = ([title, type ?? "", description ?? ""] + toolMix).joined(separator: " ").lowercased()
        let candidates = drones.filter { $0.category != "pulsar" }
        // Explicit types keep this cheap to type-check; CI's compiler timed out on the inferred form.
        var scored: [(drone: Drone, score: Int)] = []
        for drone in candidates {
            var terms: [String] = drone.areas
            terms.append(contentsOf: drone.agentTypes)
            terms.append(contentsOf: drone.keywords)
            var score = 0
            for term in terms where !term.isEmpty && context.contains(term.lowercased()) { score += 1 }
            scored.append((drone: drone, score: score))
        }
        let matches: [(drone: Drone, score: Int)] = scored.sorted { (a: (drone: Drone, score: Int), b: (drone: Drone, score: Int)) -> Bool in
            if a.score != b.score { return a.score > b.score }
            return a.drone.routingPriority > b.drone.routingPriority
        }
        if let best = matches.first, best.score > 0 { return best.drone.category }
        let hash = id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return candidates[Int(hash % UInt64(candidates.count))].category
    }

    static func personalityPrompt(for category: String) -> String {
        guard AgentPresentation.shared.personasEnabled else { return promptGuardrails + "\nUse plain role titles, a neutral voice and factual language. No personas, jokes or catchphrases." }
        guard let p = speaker(for: category).personality else { return "" }
        return [promptPreamble, promptGuardrails, p.bio, p.talk, p.humour, p.examples.joined(separator: "\n")].joined(separator: "\n")
    }
    static func voice(for category: String?) -> String {
        PulsarConfig.shared.personasEnabled ? speaker(for: category).nativeVoice : pulsarVoice
    }
    static func droneColor(for category: String?) -> Color { speaker(for: category).color }
    static func isDrone(_ category: String?) -> Bool { drone(for: category) != nil }
    static func role(for category: String?) -> String { speaker(for: category).role }
    static func badge(for category: String?) -> String? { drone(for: category)?.badge }
    static func motion(for category: String?) -> MotionTrait { speaker(for: category).motion }
    static var pronouns: [String: String] { Dictionary(uniqueKeysWithValues: drones.map { ($0.category, $0.pronouns) }) }
    static func pronouns(for category: String?) -> String { drone(for: category)?.pronouns ?? "they/them" }
}
func droneColor(for category: String?) -> Color { DroneRegistry.droneColor(for: category) }
func isDrone(_ category: String?) -> Bool { DroneRegistry.isDrone(category) }
func droneVoice(for category: String?) -> String { DroneRegistry.voice(for: category) }
func droneRole(for category: String?) -> String { DroneRegistry.role(for: category) }
func droneBadge(for category: String?) -> String? { DroneRegistry.badge(for: category) }
func droneMotion(for category: String?) -> DroneRegistry.MotionTrait { DroneRegistry.motion(for: category) }

// MARK: - Legible-on-surface accents

extension Color {
    /// Relative luminance per WCAG 2.1.
    private static func luminance(_ c: NSColor) -> Double {
        guard let s = c.usingColorSpace(.sRGB) else { return 0 }
        func lin(_ v: CGFloat) -> Double {
            let d = Double(v)
            return d <= 0.03928 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(s.redComponent)
             + 0.7152 * lin(s.greenComponent)
             + 0.0722 * lin(s.blueComponent)
    }

    private static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    func legible(on background: NSColor, target: Double = 4.5) -> Color {
        let source = NSColor(self)
        // Resolve both colours inside the provider so corrections survive live appearance changes.
        return Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            var result = source
            appearance.performAsCurrentDrawingAppearance {
                guard let base = source.usingColorSpace(.sRGB),
                      let surface = background.usingColorSpace(.sRGB) else { return }
                result = base
                guard Color.contrast(base, surface) < target else { return }
                let endpoint: CGFloat = Color.luminance(surface) > 0.5 ? 0 : 1
                // Mixing toward black or white preserves hue, including fully saturated navy.
                for step in 1...100 {
                    let fraction = CGFloat(step) / 100
                    let candidate = NSColor(srgbRed: base.redComponent + (endpoint - base.redComponent) * fraction,
                                            green: base.greenComponent + (endpoint - base.greenComponent) * fraction,
                                            blue: base.blueComponent + (endpoint - base.blueComponent) * fraction,
                                            alpha: 1)
                    result = candidate
                    if Color.contrast(candidate, surface) >= target { break }
                }
            }
            return result
        }))
    }
}
