import SwiftUI

/// Compatibility names share the active semantic palette.
extension Color {
    static var ink: Color { DesignTokens.text }
    static var paper: Color { DesignTokens.surface }
    static var orbit: Color { DesignTokens.accent }
    static var orbitHover: Color { DesignTokens.accentStrong }
    static var orbitMuted: Color { DesignTokens.accentTint }
    static var pulsarGlow: Color { DesignTokens.castRing(for: "pulsar") }
    static var pulsarGlowLight: Color { DesignTokens.castRing(for: "pulsar") }
    static var pulsarGlowMuted: Color { DesignTokens.accentText }
}
