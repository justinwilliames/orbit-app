import AppKit
import Observation
import SwiftUI

/// Stable, public preference identifiers. Dusk preserves the original neutral/indigo chrome.
enum ColourTheme: String, CaseIterable, Identifiable {
    case dusk, tide, grove, ember, violet, dune, slate, rose, glacier, moss
    var id: String { rawValue }
    var name: String { rawValue.capitalized }

    private static let palettes = Dictionary(uniqueKeysWithValues: allCases.map {
        ($0, [$0.makePalette(dark: false), $0.makePalette(dark: true)])
    })
    func palette(dark: Bool) -> ThemePalette { Self.palettes[self]![dark ? 1 : 0] }

    private func makePalette(dark: Bool) -> ThemePalette {
        switch self {
        case .dusk: return ThemePalette(dark: dark, accent: dark ? 0x818CF8 : 0x6366F1,
            paper: dark ? 0x0A0A0B : 0xFFFFFF, alternate: dark ? 0x111113 : 0xFAFAFA,
            raised: dark ? 0x14141A : 0xFFFFFF, hue: 0)
        case .tide: return ThemePalette(dark: dark, accent: dark ? 0x65D5DE : 0x087782,
            paper: dark ? 0x091719 : 0xF1FBF8, alternate: dark ? 0x102124 : 0xDCEFEA,
            raised: dark ? 0x17292D : 0xFFFFFF, hue: 1)
        case .grove: return ThemePalette(dark: dark, accent: dark ? 0x86D9A5 : 0x236B46,
            paper: dark ? 0x0D1711 : 0xFAFDF9, alternate: dark ? 0x16221A : 0xF0F6EF,
            raised: dark ? 0x1C2A20 : 0xFFFFFF, hue: 2)
        case .ember: return ThemePalette(dark: dark, accent: dark ? 0xFFB08A : 0xA44420,
            paper: dark ? 0x111112 : 0xFFFCFA, alternate: dark ? 0x1B1919 : 0xF6F1EE,
            raised: dark ? 0x252122 : 0xFFFFFF, hue: 3)
        case .violet: return ThemePalette(dark: dark, accent: dark ? 0xC5ADFF : 0x7042B5,
            paper: dark ? 0x15101E : 0xFCFAFF, alternate: dark ? 0x201A2C : 0xF3EFFA,
            raised: dark ? 0x282136 : 0xFFFFFF, hue: 4)
        case .dune: return ThemePalette(dark: dark, accent: dark ? 0xE4C17B : 0x806019,
            paper: dark ? 0x19160F : 0xFFFCF5, alternate: dark ? 0x252117 : 0xF6F0E3,
            raised: dark ? 0x2D281C : 0xFFFFFF, hue: 5)
        case .slate: return ThemePalette(dark: dark, accent: dark ? 0xA7BEDB : 0x435E80,
            paper: dark ? 0x10151B : 0xFAFCFF, alternate: dark ? 0x1A212B : 0xEFF3F8,
            raised: dark ? 0x222B37 : 0xFFFFFF, hue: 6)
        case .rose: return ThemePalette(dark: dark, accent: dark ? 0xF5ACBF : 0xA33255,
            paper: dark ? 0x1C1016 : 0xFFFAFC, alternate: dark ? 0x2A1921 : 0xFAEEF3,
            raised: dark ? 0x32202A : 0xFFFFFF, hue: 7)
        case .glacier: return ThemePalette(dark: dark, accent: dark ? 0x91D1FF : 0x246899,
            paper: dark ? 0x0B1620 : 0xF5F8FF, alternate: dark ? 0x142330 : 0xE2EBFF,
            raised: dark ? 0x1B2B3A : 0xFFFFFF, hue: 8)
        case .moss: return ThemePalette(dark: dark, accent: dark ? 0xBDD48C : 0x566B26,
            paper: dark ? 0x14180E : 0xFCFDF7, alternate: dark ? 0x202619 : 0xF2F5E7,
            raised: dark ? 0x282F20 : 0xFFFFFF, hue: 9)
        }
    }
}

/// Observation tracks token reads inside every SwiftUI body, including retained module hosts.
/// Snapshot preferences are isolated from the user's defaults by UISnapshotMode.
@Observable
final class ThemeStore {
    static let shared = ThemeStore(defaults: UISnapshotMode.defaults)
    static let preferenceKey = "appearance.colourTheme"
    private let defaults: UserDefaults
    var selected: ColourTheme {
        didSet { defaults.set(selected.rawValue, forKey: Self.preferenceKey) }
    }
    init(defaults: UserDefaults) {
        self.defaults = defaults
        selected = defaults.string(forKey: Self.preferenceKey).flatMap(ColourTheme.init(rawValue:)) ?? .dusk
    }
}

/// All UI colours live here; views select semantic roles, never theme-specific values.
struct ThemePalette {
    enum Token: String, CaseIterable {
        case surface, surfaceAlt, raised, cardSurface, fill, border, borderStrong
        case text, textSecondary, textTertiary, accent, accentStrong, accentTint, accentText
        case working, waiting, idle, done, stale, danger, warningTint, successTint, primaryButtonFill, onPrimary, shadow
    }
    static let surfaceTokens: [Token] = [.surface, .surfaceAlt, .raised, .cardSurface, .fill, .accentTint, .warningTint, .successTint]
    static let textTokens: [Token] = [.text, .textSecondary, .textTertiary, .accentText]
    static let stateTokens: [Token] = [.working, .waiting, .idle, .done, .stale, .danger]
    let colours: [Token: ThemeRGB]
    let castRings: [ThemeRGB]

    init(dark: Bool, accent: UInt32, paper: UInt32, alternate: UInt32, raised: UInt32, hue: Int) {
        let base = ThemeRGB(paper), top = ThemeRGB(raised), ink = ThemeRGB(dark ? 0xEEEEF2 : 0x19191E)
        let fill = top.mixed(with: ink, fraction: dark ? 0.055 : 0.045)
        let tint = top.mixed(with: ThemeRGB(accent), fraction: dark ? 0.10 : 0.08)
        let warningTint = top.mixed(with: ThemeRGB(dark ? 0xF5B85B : 0x995009), fraction: 0.08)
        let successTint = top.mixed(with: ThemeRGB(dark ? 0x71D4AB : 0x047857), fraction: 0.10)
        let backgrounds = [base, ThemeRGB(alternate), top, fill, tint, warningTint, successTint]
        func legible(_ hex: UInt32) -> ThemeRGB { ThemeRGB(hex).legible(on: backgrounds, target: 4.5) }
        // Leave headroom for HEAD's translucent hover/pressed overlays.
        let accentText = ThemeRGB(hue == 0 ? (dark ? 0xA5B4FC : 0x4F46E5) : accent).legible(on: backgrounds, target: 7.5)
        // Strong fills retain white labels through hover and press in both appearances.
        let button = ThemeRGB(hue == 0 ? 0x4F46E5 : accent).legible(on: [ThemeRGB(0xFFFFFF)], target: 7)
        colours = [
            .surface: base, .surfaceAlt: ThemeRGB(alternate), .raised: top, .cardSurface: top,
            .fill: fill, .accentTint: tint, .warningTint: warningTint, .successTint: successTint,
            .border: top.mixed(with: ink, fraction: dark ? 0.18 : 0.12),
            .borderStrong: top.mixed(with: ink, fraction: dark ? 0.40 : 0.65),
            .text: ink, .textSecondary: legible(dark ? 0xC4C4CE : 0x4D4D57),
            .textTertiary: legible(dark ? 0xA1A1AA : 0x686872),
            .accent: ThemeRGB(accent).legible(on: backgrounds, target: 3),
            .accentText: accentText, .accentStrong: button,
            .working: legible(hue == 0 ? (dark ? 0x10B981 : 0x047857) : (dark ? 0x86B5FF : 0x315BA6)),
            .waiting: legible(dark ? 0xF5B85B : 0x995009),
            .idle: legible(dark ? 0xA1A1AA : 0x686872),
            .done: legible(dark ? 0x71D4AB : 0x047857),
            .stale: legible(dark ? 0xD9ADEE : 0x82559A),
            .danger: legible(dark ? 0xF89999 : 0xB91C1C),
            .primaryButtonFill: button, .onPrimary: ThemeRGB(0xFFFFFF), .shadow: ThemeRGB(0x000000)
        ]
        // Cast identity comes from cast.json; themes may adjust contrast, never rotate hues.
        castRings = DesignTokens.castCategories.map { category in
            let drone = DroneRegistry.speaker(for: category)
            let hex = dark ? drone.darkColour : drone.lightColour
            let source = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x808080
            return ThemeRGB(source).legible(on: backgrounds, target: 4.5)
        }
    }
    subscript(_ token: Token) -> ThemeRGB { colours[token]! }
}

/// Opaque sRGB values make the contrast contract explicit, including tinted control surfaces.
struct ThemeRGB: Hashable {
    let red: Double, green: Double, blue: Double
    init(_ hex: UInt32) {
        red = Double((hex >> 16) & 255) / 255
        green = Double((hex >> 8) & 255) / 255
        blue = Double(hex & 255) / 255
    }
    private init(red: Double, green: Double, blue: Double) { self.red = red; self.green = green; self.blue = blue }
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    var luminance: Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return linear(red) * 0.2126 + linear(green) * 0.7152 + linear(blue) * 0.0722
    }
    func contrast(with other: ThemeRGB) -> Double {
        (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
    }
    func mixed(with other: ThemeRGB, fraction: Double) -> ThemeRGB {
        ThemeRGB(red: red + (other.red - red) * fraction, green: green + (other.green - green) * fraction,
                 blue: blue + (other.blue - blue) * fraction)
    }
    func legible(on surfaces: [ThemeRGB], target: Double) -> ThemeRGB {
        let endpoint = ThemeRGB(surfaces[0].luminance > 0.5 ? 0x000000 : 0xFFFFFF)
        for step in 0...100 {
            let candidate = mixed(with: endpoint, fraction: Double(step) / 100)
            if surfaces.allSatisfy({ candidate.contrast(with: $0) >= target }) { return candidate }
        }
        return endpoint
    }
}

struct ThemePicker: View {
    @Bindable private var themes = ThemeStore.shared
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Section("Colour theme") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 14)], spacing: 14) {
                ForEach(ColourTheme.allCases) { theme in
                    let name = theme == .dusk ? "Dusk (Default)" : theme.name
                    SwatchTile(rows: [ThemeSwatch.colours(theme, dark: scheme == .dark)], name: name,
                               selected: themes.selected == theme,
                               accessibilityLabel: ThemeSwatch.accessibilityLabel("Colour theme", name, selected: themes.selected == theme),
                               eventID: "SettingsView.colour_theme.\(theme.rawValue)") {
                        themes.selected = theme
                    }
                }
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("settings.colourTheme")
            Text("Each palette has a light and a dark version. The icons show background, surface and accent.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
        }
    }
}
