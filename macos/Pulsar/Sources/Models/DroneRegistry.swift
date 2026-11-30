import SwiftUI

/// The sub-agent "drone" taxonomy.
///
/// When the main Claude Code session spawns sub-agents, each in-flight one is
/// rendered as a colour-coded sibling robot orbiting Pulsar. A narration line
/// tagged with a drone *category* makes that drone the active speaker — its
/// colour themes the subtitle rim-glow + portrait glow, and its frame set
/// (`<category>-mouth-0…4` + `<category>-blink`) drives the lip-sync.
///
/// The frame prefix is ALWAYS the category name. The default speaker is Pulsar
/// (indigo `.pulsarGlowLight`), used for "pulsar", nil, or any unknown category.
enum DroneRegistry {

    /// A per-drone signature motion so each character moves distinctly rather
    /// than every drone sharing one bob (which read as mere recolours):
    ///   • bobAmplitude — px of orbital bob (wider = more restless)
    ///   • bobFrequency — bob speed multiplier (higher = busier)
    ///   • activeScale  — pop size when this drone takes the centre
    struct MotionTrait: Sendable {
        let bobAmplitude: CGFloat
        let bobFrequency: Double
        let activeScale: CGFloat
    }

    /// One drone's fixed identity: its category id, a human-readable role, its
    /// locked brand colour, the macOS `say -v` voice it speaks in, a short
    /// non-colour role badge (so the drones are distinguishable without relying
    /// on hue alone), and its signature motion trait. Voice is chosen by the
    /// character's persona + assumed gender, from the humanoid voices actually
    /// installed on this machine — never a robotic/novelty voice.
    struct Drone: Sendable {
        let category: String
        let role: String
        let color: Color
        let voice: String
        /// Single-character role badge shown in the portrait corner (E=explorer,
        /// R=reviewer/analyst, B=builder, A=artist, W=writer, G=generalist, M=marketer,
        /// L=counsel).
        let badge: String
        let motion: MotionTrait
    }

    /// The default macOS voice for Pulsar (and any untagged / unknown line):
    /// Daniel, the male UK orchestrator voice.
    static let pulsarVoice = "Daniel"

    /// The LOCKED taxonomy + colours, plus a unique voice per character —
    /// EVERY voice ships on a STOCK Mac (2026-07-20, Justin: any user who
    /// downloads Pulsar gets the full unique-voice cast, zero voice downloads).
    /// Order is the canonical category list.
    ///
    /// Voice mechanics — a voice is resolvable by the daemon only if macOS
    /// enumerates it via AVSpeechSynthesisVoice AND it either reports a real
    /// gender (the modern compacts + Fred) or is whitelisted in
    /// NativeVoiceClient.roboticVoiceNames (the legacy MacinTalk set reports
    /// unspecified gender and is otherwise FILTERED — Kathy fell to this and
    /// silently spoke as Daniel; Tara/Aman fail enumeration entirely). Stock
    /// gendered English voices number SEVEN (Daniel, Fred, Rishi + Karen,
    /// Samantha, Moira, Tessa) for eight speakers, so exactly one character
    /// carries a whitelisted legacy voice — Echo, the retired auto-category who
    /// speaks only in team reviews (least ear-time), whose young round-faced
    /// comms-kid design carries Junior's boyish timbre naturally.
    ///   • pulsar   (M, orchestrator)         → Daniel   (en-GB) — authoritative conductor
    ///   • voyager  (M, rugged explorer)      → Fred     (en-US) — gruff retro rasp, suits the
    ///     prospector aesthetic (legacy but reports MALE, so it resolves cleanly)
    ///   • sentinel (F, precise reviewer)     → Karen    (en-AU) — crisp, clipped auditor
    ///   • nova     (F, eager builder)        → Samantha (en-US) — bright, upbeat
    ///   • nebula   (F, artist)               → Moira    (en-IE) — warm, lyrical
    ///   • echo     (young comms-kid, writer) → Junior   (en-US) — light, boyish; whitelisted
    ///   • atlas    (M, sturdy generalist)    → Rishi    (en-IN) — deep, steady
    ///   • iris     (F, marketing: brand/paid/search/SEO/content/lifecycle) → Tessa (en-ZA) —
    ///     clear + warm, the welcoming communicator (took Tessa from Echo in the
    ///     2026-07-20 stock-voice shuffle)
    ///   • vector   (F, product manager)      → Kore     (af_kore) — clear, decisive; the
    ///     tenth seat, added 2026-08-13. Earned the slot because no sibling reaches its
    ///     evidence: Voyager reads the numbers and Pulsar sequences the work, but nobody
    ///     owned "should we build this, and what does done mean".
///   • meridian (M, legal counsel)        → Ralph    (en-US) — deep, slow, measured;
    ///     legacy but whitelisted (like Junior), the last humanoid timbre in the stock
    ///     set. Fits the senior-counsel persona; speaks only when --with-legal summons
    ///     him in team reviews, so the legacy rasp gets minimal ear-time.
    /// Colours: voyager/nova/nebula unchanged. echo/sentinel/atlas were
    /// re-separated (the old cyan/teal/slate blurred together) per the colour-
    /// distinctness review — echo → deeper teal, sentinel → bluer azure, atlas →
    /// STALE as of 11 Sep 2026 — atlas is #E6194B (Trubetskoy red), not the grape below.
    /// deep grape #8040C0 (0.50 R, 0.25 G, 0.75 B), ΔE76 ≥ 34 from both
    /// pulsar-indigo (#818CF8) and nebula-magenta (#E95CD1) at thumbnail size.
    /// iris → warm coral-rose #F26178 (0.949 R, 0.380 G, 0.471 B), min ΔE76 ≥ 51
    /// from every sibling (nearest is nebula-magenta) — the open warm-red lane.
    /// Motion: each character moves to its persona — explorer restless+fast,
    /// reviewer near-still, builder bouncy, artist smooth/flowing, writer steady,
    /// generalist neutral.

    /// PRONOUNS, so no agent has to guess — and so none of them guesses wrong.
    ///
    /// Sentinel kept being written and spoken about as "he" by her own colleagues.
    /// The cast's gender is carried implicitly by the voice id and the portrait,
    /// which is exactly the kind of thing a text-only agent cannot see, so it was
    /// inferred from the name and inferred wrongly. State it.
    static let pronouns: [String: String] = [
        "pulsar": "he/him",
        "voyager": "he/him",
        "sentinel": "she/her",
        "nova": "she/her",
        "nebula": "she/her",
        "echo": "he/him",
        "atlas": "he/him",
        "iris": "she/her",
        "meridian": "he/him",
        "vector": "she/her",
    ]

    /// The pronouns for a drone, defaulting to they/them when the category is
    /// unknown — never a guess from the name.
    static func pronouns(for category: String?) -> String {
        guard let c = category?.lowercased() else { return "they/them" }
        return pronouns[c] ?? "they/them"
    }

    static let drones: [Drone] = [
        // Pulsar is a DRONE like every other, not a privileged seat (Justin,
        // 2026-08-13). He previously had NO registry record at all — his title
        // lived only in RosterView — so every lookup for "pulsar" fell through
        // to the defaults, which is exactly why a spawned pulsar rendered as a
        // second, duplicate Pulsar head. A real record is the fix, and it makes
        // him spawnable and interchangeable from any session like the rest.
        Drone(category: "pulsar",   role: "Chief of Staff",       color: Color(red: 0.263, green: 0.388, blue: 0.847), voice: "Daniel",   badge: "C",
              motion: MotionTrait(bobAmplitude: 1.6, bobFrequency: 0.9,  activeScale: 2.4)),  // blue #4363D8 — composed, unhurried
        Drone(category: "voyager",  role: "Data & Analytics",   color: Color(red: 0.961, green: 0.510, blue: 0.192), voice: "Fred",     badge: "E",
              motion: MotionTrait(bobAmplitude: 3.4, bobFrequency: 1.35, activeScale: 2.5)),  // orange #F58231 — restless, wide, fast
        Drone(category: "sentinel", role: "QA & Security",    color: Color(red: 0.275, green: 0.941, blue: 0.941), voice: "Karen",    badge: "R",
              motion: MotionTrait(bobAmplitude: 0.8, bobFrequency: 0.6,  activeScale: 2.3)),  // cyan #46F0F0 — still, minimal
        Drone(category: "nova",     role: "Software Engineer",    color: Color(red: 0.235, green: 0.706, blue: 0.294), voice: "Samantha", badge: "B",
              motion: MotionTrait(bobAmplitude: 2.6, bobFrequency: 1.6,  activeScale: 2.45)), // green #3CB44B — busy, bouncy
        Drone(category: "nebula",   role: "Product Designer",     color: Color(red: 0.941, green: 0.196, blue: 0.902), voice: "Moira",    badge: "A",
              motion: MotionTrait(bobAmplitude: 2.4, bobFrequency: 0.85, activeScale: 2.4)),  // magenta #F032E6 — smooth, flowing
        Drone(category: "echo",     role: "Product Marketing & Docs",     color: Color(red: 0.737, green: 0.965, blue: 0.047), voice: "Junior",   badge: "W",
              motion: MotionTrait(bobAmplitude: 1.6, bobFrequency: 1.0,  activeScale: 2.4)),  // lime #BCF60C — steady
        Drone(category: "atlas",    role: "Platform & SRE", color: Color(red: 0.902, green: 0.098, blue: 0.294), voice: "Rishi",    badge: "G",
              motion: MotionTrait(bobAmplitude: 2.0, bobFrequency: 0.9,  activeScale: 2.4)),  // red #E6194B — the Trubetskoy red slot (NOT the deep grape this line claimed until 11 Sep 2026; the literal moved to the published palette and the comment did not)
        Drone(category: "iris",     role: "Growth & Lifecycle",   color: Color(red: 0.980, green: 0.745, blue: 0.745), voice: "Tessa",   badge: "M",
              motion: MotionTrait(bobAmplitude: 2.2, bobFrequency: 1.15, activeScale: 2.45)), // pink #FABEBE — warm, rhythmic; separated from atlas-red by 36 points of lightness, not hue
        Drone(category: "meridian", role: "General Counsel",    color: Color(red: 0.000, green: 0.000, blue: 0.459), voice: "Ralph",   badge: "L",
              motion: MotionTrait(bobAmplitude: 1.0, bobFrequency: 0.5,  activeScale: 2.3)),  // navy #000075 — near-still, slowest of the cast (counsel doesn't fidget); min ΔE76 41.8 vs pulsar-indigo
        Drone(category: "vector",   role: "Product Manager",  color: Color(red: 1.000, green: 0.882, blue: 0.098), voice: "Kore",     badge: "P",
              motion: MotionTrait(bobAmplitude: 1.8, bobFrequency: 0.8,  activeScale: 2.4)),  // yellow #FFE119 — the only yellow lane (NOT the signal red this line claimed until 11 Sep 2026)
        // "unknown" — LEGACY. No longer reachable as a live category: every
        // entry point folds it into "atlas" (see AudioQueueActor.normalisedCategory
        // and the /speak + /subagent/start handlers), because it owns no portrait
        // and a category that borrows another's face renders as that drone's twin
        // in the swarm. Kept only so colour/voice lookups on a stale persisted
        // store or an older hook still resolve to something sane rather than the
        // Pulsar defaults. Give it real art if it should ever be a character again.
        Drone(category: "unknown",  role: "agent",      color: Color(red: 0.58, green: 0.58, blue: 0.60), voice: "Daniel",   badge: "?",
              motion: MotionTrait(bobAmplitude: 1.2, bobFrequency: 0.75, activeScale: 2.3)),  // grey — neutral, visually recessive
    ]

    /// Pulsar's own neutral motion trait, for when Pulsar drops to an orbit slot.
    static let pulsarMotion = MotionTrait(bobAmplitude: 2.0, bobFrequency: 0.9, activeScale: 2.4)

    /// The canonical category list (drone names only — Pulsar is not a drone).
    static let categories: [String] = drones.map(\.category)

    private static let byCategory: [String: Drone] =
        Dictionary(uniqueKeysWithValues: drones.map { ($0.category, $0) })

    /// Reverse of `voice(for:)` — each drone has a unique macOS voice, so a line's
    /// voice alone identifies its drone. Lets a pending queue thumbnail (which
    /// only carries the voice, not the category) render the right face instead of
    /// defaulting to Pulsar.
    private static let byVoice: [String: Drone] =
        Dictionary(drones.map { ($0.voice.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

    /// The drone category whose voice is `voice`, or nil for Pulsar's voice /
    /// anything unknown.
    static func category(forVoice voice: String) -> String? {
        byVoice[voice.lowercased()]?.category
    }

    /// The macOS `say -v` voice for a line tagged with `category`. Returns the
    /// drone's voice for a known drone; otherwise Pulsar's Daniel for
    /// "pulsar", nil, or any unknown/unrecognised category.
    static func voice(for category: String?) -> String {
        guard let category, let drone = byCategory[category.lowercased()] else {
            return pulsarVoice
        }
        return drone.voice
    }

    /// The colour for a given category. Returns the drone's locked colour for a
    /// known drone; otherwise the default Pulsar indigo (`.pulsarGlowLight`) for
    /// "pulsar", nil, or any unknown/unrecognised category.
    static func droneColor(for category: String?) -> Color {
        guard let category, let drone = byCategory[category.lowercased()] else {
            return .pulsarGlowLight
        }
        return drone.color
    }

    /// Whether `category` names an actual drone (not Pulsar / nil / unknown).
    static func isDrone(_ category: String?) -> Bool {
        guard let category else { return false }
        return byCategory[category.lowercased()] != nil
    }

    /// The full drone record for a category, or nil for Pulsar / unknown.
    static func drone(for category: String?) -> Drone? {
        guard let category else { return nil }
        return byCategory[category.lowercased()]
    }

    /// The human-readable role for a category ("explorer", …); "" for Pulsar.
    static func role(for category: String?) -> String {
        drone(for: category)?.role ?? ""
    }

    /// The single-character role badge, or nil for Pulsar / unknown.
    static func badge(for category: String?) -> String? {
        drone(for: category)?.badge
    }

    /// The signature motion trait — the drone's own, else Pulsar's neutral one.
    static func motion(for category: String?) -> MotionTrait {
        drone(for: category)?.motion ?? pulsarMotion
    }
}

/// Free-function conveniences matching the spec's call sites.
func droneColor(for category: String?) -> Color {
    DroneRegistry.droneColor(for: category)
}

func isDrone(_ category: String?) -> Bool {
    DroneRegistry.isDrone(category)
}

/// The macOS `say -v` voice for a category (drone voice, else Pulsar's Daniel).
func droneVoice(for category: String?) -> String {
    DroneRegistry.voice(for: category)
}

/// The role label for a category ("explorer" …); "" for Pulsar / unknown.
func droneRole(for category: String?) -> String {
    DroneRegistry.role(for: category)
}

/// The role badge letter for a category, or nil for Pulsar / unknown.
func droneBadge(for category: String?) -> String? {
    DroneRegistry.badge(for: category)
}

/// The signature motion trait for a category (its own, else Pulsar's neutral).
func droneMotion(for category: String?) -> DroneRegistry.MotionTrait {
    DroneRegistry.motion(for: category)
}

// MARK: - Legible-on-surface accents

/// A drone's accent adjusted until it is READABLE AS TEXT on the current surface.
///
/// The cast palette is chosen for mutual distinctness against a BLACK portrait
/// background. That is a different job from being legible as small text on a light
/// panel, and measured against white the raw accents are indefensible: six of ten
/// fail even the 3:1 large-text bar, and Echo's lime sits at 1.29:1 — effectively
/// invisible. Colour is also the ONLY channel carrying the role label, so a reader
/// who cannot resolve it loses the information entirely.
///
/// So the identity (hue) is preserved and only the lightness moves, stepping the
/// colour darker on a light surface (or lighter on a dark one) until it clears the
/// WCAG AA contrast bar. The portrait ring and glow keep the raw accent, because
/// there it sits on black and is decoration rather than text.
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

    /// This colour, darkened or lightened just enough to reach `target` contrast
    /// against `background`. Hue and saturation are untouched, so the drone stays
    /// recognisably itself.
    func legible(on background: NSColor, target: Double = 4.5) -> Color {
        guard let base = NSColor(self).usingColorSpace(.sRGB) else { return self }
        if Color.contrast(base, background) >= target { return self }

        // Darken on a light surface, lighten on a dark one.
        let goDarker = Color.luminance(background) > 0.5
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        var best = base
        for step in 1...20 {
            let f = CGFloat(step) / 20
            let nb = goDarker ? b * (1 - f) : b + (1 - b) * f
            // Deepening a colour without lifting saturation reads as muddy grey.
            let ns = goDarker ? min(1, s + f * 0.25) : max(0, s - f * 0.35)
            let candidate = NSColor(hue: h, saturation: ns, brightness: nb, alpha: a)
            guard let srgb = candidate.usingColorSpace(.sRGB) else { continue }
            best = srgb
            if Color.contrast(srgb, background) >= target { break }
        }
        return Color(nsColor: best)
    }
}
