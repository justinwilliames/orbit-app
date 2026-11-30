import AppKit
import SwiftUI

/// The transparent 1024px Orbit mark. orbit-icon.png is a white mark on an opaque black tile,
/// so it is never used; light mode tints the transparent white mark to ink instead (the real
/// shape, recoloured, not redrawn or upscaled).
struct BrandMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 34

    private static let mark = load("orbit-icon-white")

    static func image(dark: Bool) -> NSImage? { mark }

    private static func load(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Brand")
            ?? Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Brand") else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Group {
            if let image = Self.image(dark: colorScheme == .dark) {
                if colorScheme == .dark {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                    Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
                        .foregroundStyle(DesignTokens.textPrimary)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Orbit")
    }
}

struct PulsarMark: View {
    var size: CGFloat = 34
    var body: some View { BrandMark(size: size) }
}
