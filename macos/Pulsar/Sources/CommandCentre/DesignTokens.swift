import AppKit
import SwiftUI

enum DesignTokens {
    // Orbit globals.css; page surface from layout.tsx, danger from error.tsx (Tailwind red-700/400).
    static let surface = dynamic("surface", light: rgb(0xFFFFFF), dark: rgb(0x0A0A0B))
    static let raisedSurface = dynamic("raisedSurface", light: .black.withAlphaComponent(0.05), dark: .white.withAlphaComponent(0.06))
    static let border = dynamic("border", light: .black.withAlphaComponent(0.10), dark: .white.withAlphaComponent(0.10))
    static let textPrimary = dynamic("textPrimary", light: .black.withAlphaComponent(0.90), dark: .white.withAlphaComponent(0.93))
    static let textSecondary = dynamic("textSecondary", light: .black.withAlphaComponent(0.70), dark: .white.withAlphaComponent(0.75))
    static let textTertiary = dynamic("textTertiary", light: .black.withAlphaComponent(0.58), dark: .white.withAlphaComponent(0.45))
    static let primaryButtonFill = Color(nsColor: rgb(0x4F46E5))
    static let accent = dynamic("accent", light: rgb(0x6366F1), dark: rgb(0x818CF8))
    static let success = dynamic("success", light: rgb(0x047857), dark: rgb(0x10B981))
    static let warning = dynamic("warning", light: rgb(0xB45309), dark: rgb(0xF59E0B))
    static let danger = dynamic("danger", light: NSColor(srgbRed: 0.756885, green: 0.000000, blue: 0.028754, alpha: 1), dark: NSColor(srgbRed: 1.000000, green: 0.391153, blue: 0.403857, alpha: 1))

    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }
    enum Radius {
        static let small: CGFloat = 4
        static let medium: CGFloat = 8
        static let large: CGFloat = 12
    }
    enum TypeSize {
        static let caption: CGFloat = 12
        static let body: CGFloat = 14
        static let title: CGFloat = 16
        static let heading: CGFloat = 20
        static let display: CGFloat = 24
        static let hero: CGFloat = 32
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
