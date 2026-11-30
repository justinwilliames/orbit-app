import AppKit
import CoreText
import SwiftUI

enum BundledFonts {
    static let faces: [String: String] = {
        var registered: [String: String] = [:]
        for name in ["inter-variable", "bricolage-500", "jetbrains-mono-variable"] {
            guard let url = Bundle.main.url(forResource: name, withExtension: "woff2", subdirectory: "Fonts")
                    ?? Bundle.module.url(forResource: name, withExtension: "woff2", subdirectory: "Fonts") else {
                NSLog("Pulsar fonts: %@ missing; using system font", name)
                continue
            }
            var error: Unmanaged<CFError>?
            guard CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) else {
                let reason = error?.takeRetainedValue().localizedDescription ?? "Registration failed"
                NSLog("Pulsar fonts: %@: %@; using system font", name, reason)
                continue
            }
            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
                  let descriptor = descriptors.first,
                  let postScriptName = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String else {
                NSLog("Pulsar fonts: %@ has no font descriptor; using system font", name)
                continue
            }
            let font = CTFontCreateWithFontDescriptor(descriptor, 13, nil)
            let family = CTFontCopyFamilyName(font) as String
            guard NSFont(name: family, size: 13)?.familyName == family else {
                NSLog("Pulsar fonts: %@ family %@ did not resolve; using system font", name, family)
                continue
            }
            registered[name] = family
            NSLog("Pulsar fonts: registered %@ family=%@ (file face=%@)", name, family, postScriptName)
        }
        return registered
    }()

    /// Use the OpenType weight axis when resolving a native font, never the
    /// variable file's default (Thin) PostScript instance.
    static func resolvedFont(_ name: String, size: CGFloat, weight: Int) -> NSFont? {
        guard let family = faces[name] else { return nil }
        let descriptor = NSFontDescriptor(fontAttributes: [
            .family: family,
            .variation: [NSNumber(value: 0x77676874): NSNumber(value: weight)]
        ])
        return NSFont(descriptor: descriptor, size: size)
    }

    static func register() { _ = faces }

    static func font(_ name: String, size: CGFloat, weight: Font.Weight, monospaced: Bool = false) -> Font {
        guard let face = faces[name] else {
            return .system(size: size, weight: weight, design: monospaced ? .monospaced : .default)
        }
        return .custom(face, size: size).weight(weight)
    }
}

enum PulsarTextStyle {
    case display, title, body, label, eyebrow, mono

    var font: Font {
        switch self {
        case .display: DesignTokens.Typography.display
        case .title: DesignTokens.Typography.title
        case .body: DesignTokens.Typography.body
        case .label: DesignTokens.Typography.label
        case .eyebrow: DesignTokens.Typography.eyebrow
        case .mono: DesignTokens.Typography.mono
        }
    }
}

extension View {
    func pulsarText(_ style: PulsarTextStyle) -> some View {
        font(style.font)
            .tracking(style == .display ? -0.44 : style == .title ? -0.15 : style == .eyebrow ? 1.32 : 0)
            .lineSpacing(style == .body ? 6.5 : 0)
            .textCase(style == .eyebrow ? .uppercase : nil)
    }
}
