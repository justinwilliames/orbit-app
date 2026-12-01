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

    // page.tsx:332,573; legacy names remain on the 4pt grid.
    enum Space {
        static let xxs: CGFloat = 4
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let twenty: CGFloat = 20
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        static let card = lg
        static let section = xl
    }
    // orbit-demo.tsx:793,676; page.tsx:439; activation-key-reveal.tsx:113.
    enum Radius {
        static let small: CGFloat = 6
        static let medium: CGFloat = 8
        static let large: CGFloat = 12
        static let xl: CGFloat = 16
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
    enum Typography {
        static var display: Font { BundledFonts.font("bricolage-500", size: 22, weight: .medium) }
        static var title: Font { BundledFonts.font("inter-variable", size: 15, weight: .semibold) }
        static var body: Font { BundledFonts.font("inter-variable", size: 13, weight: .regular) }
        static var label: Font { BundledFonts.font("inter-variable", size: 12, weight: .medium) }
        static var eyebrow: Font { BundledFonts.font("inter-variable", size: 11, weight: .semibold) }
        static var mono: Font { BundledFonts.font("jetbrains-mono-variable", size: 11, weight: .medium, monospaced: true) }
    }
    enum FaceSize {
        static let all: [CGFloat] = [16, 24, 32, 56, 120]
        static func nearest(_ size: CGFloat) -> CGFloat { all.min(by: { abs($0 - size) < abs($1 - size) }) ?? 32 }
    }
    enum TypeSize {
        static let caption: CGFloat = 12
        static let body: CGFloat = 13
        static let title: CGFloat = 15
        static let heading: CGFloat = 22
        static let display: CGFloat = 22
        static let hero: CGFloat = 32
    }
    enum Layout {
        static let controlHeight: CGFloat = 28
        static let mark: CGFloat = 22
        static let inlineIcon: CGFloat = 16
        static let statusDot: CGFloat = 6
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
        static let zoomPicker: CGFloat = 230
        static let progress: CGFloat = 140
        static let stepNumber: CGFloat = 28
        static let stepInset: CGFloat = 40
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

}
