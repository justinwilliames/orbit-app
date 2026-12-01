import AppKit
import SwiftUI

enum DesignTokens {
    // layout.tsx:200
    static let surface = dynamic("surface", light: rgb(0xFFFFFF), dark: rgb(0x0A0A0B))
    // page.tsx:332
    static let surfaceAlt = dynamic("surfaceAlt", light: rgb(0xFAFAFA), dark: rgb(0x111113))
    // orbit-demo.tsx:751
    static let raised = dynamic("raised", light: rgb(0xFFFFFF), dark: rgb(0x14141A))
    // globals.css:265-266
    static let fill = dynamic("fill", light: .black.withAlphaComponent(0.05), dark: .white.withAlphaComponent(0.06))
    // nav.tsx:220
    static let border = dynamic("border", light: .black.withAlphaComponent(0.10), dark: .white.withAlphaComponent(0.10))
    // page.tsx:450
    static let borderStrong = dynamic("borderStrong", light: rgb(0x171717), dark: .white.withAlphaComponent(0.20))
    // globals.css:248,253
    static let text = dynamic("text", light: .black.withAlphaComponent(0.90), dark: .white.withAlphaComponent(0.93))
    // globals.css:242,246
    static let textSecondary = dynamic("textSecondary", light: .black.withAlphaComponent(0.70), dark: .white.withAlphaComponent(0.75))
    // Hardening R1 A1: tertiary text contrast.
    static let textTertiary = dynamic("textTertiary", light: .black.withAlphaComponent(0.58), dark: rgb(0xA1A1AA))
    // globals.css:24,26
    static let accent = dynamic("accent", light: rgb(0x6366F1), dark: rgb(0x818CF8))
    // globals.css:25 (dark extension)
    static let accentStrong = dynamic("accentStrong", light: rgb(0x4F46E5), dark: rgb(0x6366F1))
    // page.tsx:247
    static let accentTint = dynamic("accentTint", light: rgb(0x6366F1).withAlphaComponent(0.08), dark: rgb(0x818CF8).withAlphaComponent(0.10))
    // globals.css:27,34
    static let attention = dynamic("attention", light: rgb(0xB45309), dark: rgb(0xF59E0B))
    // globals.css:35-36
    static let done = dynamic("done", light: rgb(0x047857), dark: rgb(0x10B981))
    // SPEC extension: Tailwind red-700/400
    static let danger = dynamic("danger", light: rgb(0xB91C1C), dark: rgb(0xF87171))
    // Hardening R1 A1: white button labels require this fill in both appearances.
    static let primaryButtonFill = Color(nsColor: rgb(0x4F46E5))
    static let accentText = dynamic("accentText", light: rgb(0x4F46E5), dark: rgb(0xA5B4FC))
    static let cardSurface = dynamic("cardSurface", light: rgb(0xFFFFFF), dark: .white.withAlphaComponent(0.02))
    static let controlFill = fill
    static let textPrimary = text
    static let warning = attention
    static let success = done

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

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    private static func dynamic(_ name: String, light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name("CommandCentre.\(name)")) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}
