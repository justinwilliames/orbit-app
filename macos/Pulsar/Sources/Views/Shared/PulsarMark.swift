import AppKit
import SwiftUI

/// The original transparent 1024px mark; light mode uses its alpha as a template.
struct BrandMark: View {
    @Environment(\.colorScheme) private var colorScheme
    var size: CGFloat = 34

    static let resourceName = "orbit-icon-white"
    private static let originalImage = load(resourceName)

    static func image(dark: Bool) -> NSImage? { originalImage }

    private static func load(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Brand")
            ?? Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Brand") else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Group {
            if let image = Self.image(dark: colorScheme == .dark) {
                Image(nsImage: image)
                    .renderingMode(colorScheme == .light ? .template : .original)
                    .resizable().interpolation(.high).scaledToFit()
                    .foregroundStyle(DesignTokens.textPrimary)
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
