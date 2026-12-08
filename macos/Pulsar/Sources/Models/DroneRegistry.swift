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
    /// The drone a brief names for itself: "Pulsar: orchestrator pass", "Nova · fix the map" or
    /// "You are Nova". The persona a brief asks for beats routing by its words (8 Dec 2026).
    static func namedDrone(in text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !text.isEmpty else { return nil }
        // Workers are never Pulsar: a brief that names Pulsar picks no face here.
        for drone in drones where drone.category != "pulsar" {
            for name in Set([drone.personaName.lowercased(), drone.category]) where !name.isEmpty {
                for prefix in [name + ":", name + " ·", name + " -", name + " —", "you are " + name] {
                    guard text.hasPrefix(prefix) else { continue }
                    // A whole word: "Novac: …" names no drone.
                    let rest = text.dropFirst(prefix.count)
                    if prefix.hasPrefix("you are "), let next = rest.first, next.isLetter { continue }
                    return drone.category
                }
            }
        }
        return nil
    }
    /// A task without the "Name:" its brief opened with; the map already shows the name.
    static func strippingName(_ task: String) -> String {
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only the brief's "Name:" opener; "Nova · … helper" is a title the app built itself.
        guard let cut = trimmed.firstIndex(of: ":"),
              drones.contains(where: { $0.category != "pulsar" && [$0.personaName.lowercased(), $0.category].contains(trimmed[..<cut].trimmingCharacters(in: .whitespaces).lowercased()) })
        else { return task }
        let rest = trimmed[trimmed.index(after: cut)...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? task : rest
    }
    /// One assignment for every session surface. Swift's randomized Hasher is unsuitable here.
    static func assignedCategory(id: String, title: String = "", type: String? = nil,
                                 description: String? = nil, toolMix: [String] = [], explicit: String? = nil) -> String {
        if id.contains("/agent-") || id.hasPrefix("worker-") || id.hasPrefix("codex-") {
            if let explicit = explicit?.lowercased(), WorkerCasting.generalists.contains(explicit) { return explicit }
            if let named = namedDrone(in: description) ?? namedDrone(in: title) { return named }
            return WorkerCasting.choose(.init(description: [title, description ?? ""].joined(separator: " "), type: type, tools: Set(toolMix))).category
        }
        if let explicit, drone(for: explicit) != nil { return explicit.lowercased() }
        let words = routingWords(([title, type ?? "", description ?? ""] + toolMix).joined(separator: " "))
        if let best = ranked(words).first, best.score > 0 { return best.drone.category }
        // Nothing matched: the drone the text names, then a stable spread over the nine.
        if let named = WorkerCasting.namedDrone(in: [title, description ?? ""].joined(separator: " ")) { return named }
        return fallbackCategory(id: id)
    }

    /// Every candidate with its score, best first.
    /// Ties go to the more specific match (the longest term that matched), then to the lower
    /// `routingPriority` number (the order the SubagentStart hook uses), then to the category name.
    static func ranked(_ words: [Substring]) -> [(drone: Drone, score: Int, specificity: Int)] {
        let channel = channelTerms.contains { matches(term: $0, in: words) }
        var scored: [(drone: Drone, score: Int, specificity: Int)] = []
        for drone in drones where drone.category != "pulsar" {
            var score = 0, specificity = 0
            for term in drone.areas + drone.agentTypes + drone.keywords where matches(term: term, in: words) {
                score += 1
                specificity = max(specificity, term.filter { $0 != "*" }.count)
            }
            if channel, drone.category == "echo", writingVerbs.contains(where: { matches(term: $0, in: words) }) { score += channelBonus }
            if channel, drone.category == "iris", !writingVerbs.contains(where: { matches(term: $0, in: words) }),
               lifecycleVerbs.contains(where: { matches(term: $0, in: words) }) { score += channelBonus }
            scored.append((drone: drone, score: score, specificity: specificity))
        }
        return scored.sorted { (a: (drone: Drone, score: Int, specificity: Int), b: (drone: Drone, score: Int, specificity: Int)) -> Bool in
            if a.score != b.score { return a.score > b.score }
            if a.specificity != b.specificity { return a.specificity > b.specificity }
            if a.drone.routingPriority != b.drone.routingPriority { return a.drone.routingPriority < b.drone.routingPriority }
            return a.drone.category < b.drone.category
        }
    }

    /// When no term matches and no drone is named: a hash of the id, so a session keeps one face.
    static func fallbackCategory(id: String) -> String {
        let candidates = drones.filter { $0.category != "pulsar" }
        let hash = id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return candidates[Int(hash % UInt64(candidates.count))].category
    }

    /// "Email copy" is writing and lifecycle work at once: the verb decides.
    /// A writing verb sends it to Echo; build or audit sends it to Iris.
    static let channelTerms = ["email*", "sms", "canvas*", "braze", "hubspot", "segment*", "journey*", "nurtur*"]
    static let writingVerbs = ["writ*", "rewrit*", "draft*", "copywrit*", "proofread*"]
    static let lifecycleVerbs = ["build*", "audit*"]
    static let channelBonus = 3

    /// Lowercased words: runs of letters and digits.
    static func routingWords(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
    /// Cast terms match whole words, never inside one: "art" misses "start", "pm" misses "npm".
    /// A trailing `*` makes the last word a stem ("analys*" matches "analyse").
    /// A term of several words matches them in a row.
    private static func parse(_ term: String) -> (parts: [Substring], stem: Bool) {
        let stem = term.hasSuffix("*")
        return (routingWords(stem ? String(term.dropLast()) : term), stem)
    }
    /// Parsed once: drawing asks for categories often.
    private static let parsedTerms: [String: (parts: [Substring], stem: Bool)] = {
        let all = drones.flatMap { $0.areas + $0.agentTypes + $0.keywords } + channelTerms + writingVerbs + lifecycleVerbs
        return Dictionary(all.map { ($0, parse($0)) }, uniquingKeysWith: { first, _ in first })
    }()
    static func matches(term: String, in words: [Substring]) -> Bool {
        let (parts, stem) = parsedTerms[term] ?? parse(term)
        guard !parts.isEmpty, words.count >= parts.count else { return false }
        for start in 0...(words.count - parts.count) {
            var hit = true
            for (offset, part) in parts.enumerated() {
                let word = words[start + offset]
                if word == part || (stem && offset == parts.count - 1 && word.hasPrefix(part)) { continue }
                hit = false
                break
            }
            if hit { return true }
        }
        return false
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
