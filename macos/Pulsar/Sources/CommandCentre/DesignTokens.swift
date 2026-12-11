import AppKit
import SwiftUI

enum DesignTokens {
    static var surface: Color { colour(.surface) }
    static var surfaceAlt: Color { colour(.surfaceAlt) }
    static var raised: Color { colour(.raised) }
    static var fill: Color { colour(.fill) }
    static var border: Color { colour(.border) }
    static var borderStrong: Color { colour(.borderStrong) }
    static var text: Color { colour(.text) }
    static var textSecondary: Color { colour(.textSecondary) }
    static var textTertiary: Color { colour(.textTertiary) }
    static var accent: Color { colour(.accent) }
    static var accentStrong: Color { colour(.accentStrong) }
    static var accentTint: Color { colour(.accentTint) }
    static var done: Color { colour(.done) }
    static var danger: Color { colour(.danger) }
    static var primaryButtonFill: Color { colour(.primaryButtonFill) }
    static var accentText: Color { colour(.accentText) }
    static var cardSurface: Color { colour(.cardSurface) }
    static var working: Color { colour(.working) }
    static var waiting: Color { colour(.waiting) }
    static var idle: Color { colour(.idle) }
    static var stale: Color { colour(.stale) }
    static var onPrimary: Color { colour(.onPrimary) }
    static var shadow: Color { colour(.shadow) }
    static var warningTint: Color { colour(.warningTint) }
    static var successTint: Color { colour(.successTint) }
    static var attention: Color { waiting }
    static var controlFill: Color { fill }
    static var textPrimary: Color { text }
    static var warning: Color { waiting }
    static var success: Color { done }

    // Match HEAD's reusable colour values: a token read must not allocate native
    // providers during each map frame or ordinary live-source update.
    private struct Colours {
        let native: [ThemePalette.Token: NSColor]
        let swiftUI: [ThemePalette.Token: Color]
        let rings: [Color]
    }
    private static let palettes = Dictionary(uniqueKeysWithValues: ColourTheme.allCases.map { theme in
        let light = theme.palette(dark: false), dark = theme.palette(dark: true)
        func adaptive(_ light: ThemeRGB, _ dark: ThemeRGB) -> NSColor {
            let day = light.nsColor, night = dark.nsColor
            return NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            }
        }
        let native = Dictionary(uniqueKeysWithValues: ThemePalette.Token.allCases.map { ($0, adaptive(light[$0], dark[$0])) })
        let rings = light.castRings.indices.map { Color(nsColor: adaptive(light.castRings[$0], dark.castRings[$0])) }
        return (theme, Colours(native: native, swiftUI: native.mapValues { Color(nsColor: $0) }, rings: rings))
    })
    static func colour(_ token: ThemePalette.Token) -> Color { palettes[ThemeStore.shared.selected]!.swiftUI[token]! }
    static func nativeColour(_ token: ThemePalette.Token) -> NSColor { palettes[ThemeStore.shared.selected]!.native[token]! }

    static let castCategories = ["pulsar", "voyager", "sentinel", "nova", "nebula", "echo", "atlas", "iris", "meridian", "vector"]
    static func castRing(for category: String) -> Color {
        let index = castCategories.firstIndex(of: category) ?? 0
        return palettes[ThemeStore.shared.selected]!.rings[index]
    }

    /// The interface size (Settings > Appearance > Interface size), 0.70 to 1.10.
    /// Reading it, or any scaled token below, inside a view body redraws that view when it changes.
    static var scale: Double { InterfaceScale.current }
    /// A design size in points at the current interface size, on the half point.
    static func scaled(_ points: CGFloat) -> CGFloat { InterfaceScale.scaled(points, by: scale) }

    // page.tsx:332,573; legacy names remain on the 4pt grid. Scaled by the interface size.
    enum Space {
        static var xxs: CGFloat { scaled(4) }
        static var xs: CGFloat { scaled(4) }
        static var sm: CGFloat { scaled(8) }
        static var md: CGFloat { scaled(12) }
        static var lg: CGFloat { scaled(16) }
        static var twenty: CGFloat { scaled(20) }
        static var xl: CGFloat { scaled(24) }
        static var xxl: CGFloat { scaled(32) }
        static var card: CGFloat { lg }
        static var section: CGFloat { xl }
    }
    // orbit-demo.tsx:793,676; page.tsx:439; activation-key-reveal.tsx:113. Scaled by the interface size.
    enum Radius {
        static var small: CGFloat { scaled(6) }
        static var medium: CGFloat { scaled(8) }
        static var large: CGFloat { scaled(12) }
        static var xl: CGFloat { scaled(16) }
        static let pill: CGFloat = .infinity
    }
    // globals.css:154-238.
    enum Motion {
        static let fast = 0.2
        static let base = 0.25
        static let reveal = 0.5
        static let easeOutExpo = Animation.timingCurve(0.16, 1, 0.3, 1, duration: fast)
        static func animation(_ duration: Double = fast, reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .timingCurve(0.16, 1, 0.3, 1, duration: duration)
        }
    }
    // layout.tsx:41-53,73-78; globals.css:54-57; SPEC defines the native scale.
    // Sizes follow the interface size; the font is laid out at that size, never scaled as an image.
    enum Typography {
        static var display: Font { BundledFonts.font("bricolage-500", size: scaled(22), weight: .medium) }
        static var title: Font { BundledFonts.font("inter-variable", size: scaled(15), weight: .semibold) }
        static var body: Font { BundledFonts.font("inter-variable", size: scaled(13), weight: .regular) }
        static var label: Font { BundledFonts.font("inter-variable", size: scaled(12), weight: .medium) }
        static var eyebrow: Font { BundledFonts.font("inter-variable", size: scaled(11), weight: .semibold) }
        static var mono: Font { BundledFonts.font("jetbrains-mono-variable", size: scaled(11), weight: .medium, monospaced: true) }
        /// The system font at a design size, scaled by the interface size.
        static func system(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
            .system(size: scaled(size), weight: weight, design: design)
        }
    }
    /// The keyline around a portrait. The live map sets the weight; the Agents panel and the
    /// speaking card match it (11 Dec 2026: rings read too thick next to the map).
    static let portraitRing: CGFloat = 1.5
    /// Increased contrast doubles the keyline rather than picking a new number.
    static func portraitRing(for contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? portraitRing * 2 : portraitRing
    }
    /// Portraits beside the Agents panel's spoken lines: 24 pt grown by about 15%.
    static let transcriptPortrait: CGFloat = 28
    enum FaceSize {
        static let all: [CGFloat] = [16, 24, 32, 56, 120]
        static func nearest(_ size: CGFloat) -> CGFloat { all.min(by: { abs($0 - size) < abs($1 - size) }) ?? 32 }
    }
    /// Point sizes at the current interface size.
    enum TypeSize {
        static var caption: CGFloat { scaled(12) }
        static var body: CGFloat { scaled(13) }
        static var title: CGFloat { scaled(15) }
        static var heading: CGFloat { scaled(22) }
        static var display: CGFloat { scaled(22) }
        static var hero: CGFloat { scaled(32) }
    }
    /// Control and icon metrics follow the interface size; window, pane and column sizes do not.
    enum Layout {
        static var controlHeight: CGFloat { scaled(28) }
        static var mark: CGFloat { scaled(22) }
        static var inlineIcon: CGFloat { scaled(16) }
        static var statusDot: CGFloat { scaled(6) }
        static let column: CGFloat = 300
        static let foldedColumn: CGFloat = 160
        static let inspector: CGFloat = 420
        static let inspectorBreakpoint: CGFloat = 1068
        static let minimumPane: CGFloat = 320
        static let minimumWindow: CGFloat = 640
        static let minimumHeight: CGFloat = 520
        static let windowWidth: CGFloat = 1280
        static let windowHeight: CGFloat = 820
        static let settingsWidth: CGFloat = 560
        static let settingsHeight: CGFloat = 680
        static let setupWidth: CGFloat = 800
        static let onboardingWidth: CGFloat = 760
        static var zoomPicker: CGFloat { scaled(230) }
        static var progress: CGFloat { scaled(140) }
        static var stepNumber: CGFloat { scaled(28) }
        static var stepInset: CGFloat { scaled(40) }
        static let dividerHitArea: CGFloat = 12
        static let dividerActive: CGFloat = 3
        static let border: CGFloat = 1
        static let selection: CGFloat = 2
        static let faceRadiusRatio: CGFloat = 0.28
        static let faceBorderRatio: CGFloat = 18
        static let iconStroke: CGFloat = 1.5
    }
    enum Opacity {
        static let pressed = 0.7
        static let subdued = 0.82
        static let droneFill = 0.08
        static let droneSpeaking = 0.12
    }
    /// The live map's agent states (11 Dec 2026: grey is for an idle or dead agent only).
    /// Times are seconds; sizes are points before the interface size is applied.
    enum MapStatus {
        /// Written this recently: thinking or writing.
        static let thinkingWindow: TimeInterval = 90
        /// A turn left open with nothing written, no command and no helpers, this long: stalled.
        static let stalledAfter: TimeInterval = 600
        /// A finished agent keeps its colour this long, then greys.
        static let doneDim: TimeInterval = 60
        /// Failed tool calls in a row before the node turns red.
        static let errorFailures = 2
        /// Most helper dots drawn around one ring.
        static let helperDotCap = 5
        /// Opacity of the only grey states: idle, stopped and done after `doneDim`.
        static let greyOpacity = 0.55
        /// The status ring sits this far outside the portrait keyline, at this weight.
        static let ringGap: CGFloat = 3
        static let ringWidth: CGFloat = 2
        /// Dashes of the stalled ring.
        static let stalledDash: [CGFloat] = [3, 3]
        /// Share of the ring the running-command arc covers.
        static let arcLength: CGFloat = 0.28
        /// Corner badge, its glyph, and a helper dot.
        static let badge: CGFloat = 14
        static let badgeGlyph: CGFloat = 8
        static let helperDot: CGFloat = 4
        /// Breathing glow while thinking: lowest and highest strength.
        static let breathLow = 0.15
        static let breathHigh = 0.55
        /// Loop lengths for the animated states.
        static let breathPeriod: TimeInterval = 2.4
        static let arcPeriod: TimeInterval = 1.6
        static let orbitPeriod: TimeInterval = 6
        static let tickPeriod: TimeInterval = 2
        static let edgePulsePeriod: TimeInterval = 1.8
    }

}
