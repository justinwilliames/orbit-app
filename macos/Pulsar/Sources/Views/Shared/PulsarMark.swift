import AppKit
import SwiftUI

/// Original 1024px Orbit assets, selected without tinting or redrawing.
struct BrandMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 34

    private static let lightImage = load("orbit-icon")
    private static let darkImage = load("orbit-icon-white")

    static func image(dark: Bool) -> NSImage? { dark ? darkImage : lightImage }

    private static func load(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Brand")
            ?? Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Brand") else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Group {
            if let image = Self.image(dark: colorScheme == .dark) {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.large, style: .continuous))
        .accessibilityLabel("Orbit")
    }
}

struct PulsarMark: View {
    var size: CGFloat = 34
    var body: some View { BrandMark(size: size) }
}
