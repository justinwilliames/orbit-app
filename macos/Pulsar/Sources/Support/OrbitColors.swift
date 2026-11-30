import AppKit
import SwiftUI

/// Pulsar's chrome is black and white: `ink` on `paper`, adapting to light and
/// dark mode. The only colours in the app are the drones' own (DroneRegistry),
/// plus semantic state colours (orange warning, red error, green success).
extension Color {
    /// Foreground / filled-mark colour: black in light mode, white in dark.
    static let ink = Color(nsColor: .labelColor)
    /// Background the `ink` sits on: white in light mode, near-black in dark.
    static let paper = Color(nsColor: .windowBackgroundColor)

    /// Brand accent for chrome (tints, selected states, links) — monochrome.
    static let orbit = ink
    static let orbitHover = ink.opacity(0.8)
    static let orbitMuted = ink.opacity(0.15)

    /// Pulsar's own drone glow (the floating head, its roster row, subtitles).
    /// An agent colour, like every other drone's, so it keeps its hue.
    static let pulsarGlow = Color(red: 0x63 / 255, green: 0x66 / 255, blue: 0xF1 / 255)
    static let pulsarGlowLight = Color(red: 0x81 / 255, green: 0x8C / 255, blue: 0xF8 / 255)
    static let pulsarGlowMuted = Color(red: 0xA5 / 255, green: 0xB4 / 255, blue: 0xFC / 255)
}

/// The Orbit planet glyph (from Orbit's own logo file), as a template image so
/// it takes whatever foreground style it is given.
enum OrbitGlyph {
    static var menuBar: NSImage? = {
        let img = NSImage(named: "OrbitMenuTemplate")
        img?.isTemplate = true
        img?.size = NSSize(width: 18, height: 18)
        return img
    }()

    static var mark: NSImage? = {
        let img = NSImage(named: "OrbitMark")
        img?.isTemplate = true
        return img
    }()
}
