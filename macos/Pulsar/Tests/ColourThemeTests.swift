import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class ColourThemeTests: XCTestCase {
    /// Deliberately independent of the palette's correction/luminance implementation.
    private func contrast(_ foreground: NSColor, _ background: NSColor) -> Double {
        func luminance(_ value: NSColor) -> Double {
            let rgb = value.usingColorSpace(.sRGB)!
            func linear(_ component: CGFloat) -> Double {
                let v = Double(component)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return linear(rgb.redComponent) * 0.2126 + linear(rgb.greenComponent) * 0.7152 + linear(rgb.blueComponent) * 0.0722
        }
        let a = luminance(foreground), b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    func testEveryThemeTokenPairMeetsContrastContract() {
        var pairs = 0
        for theme in ColourTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark)
                XCTAssertEqual(Set(palette.colours.keys), Set(ThemePalette.Token.allCases))
                XCTAssertEqual(palette.castRings.count, DesignTokens.castCategories.count)
                let label = "\(theme.name) \(dark ? "dark" : "light")"
                for surface in ThemePalette.surfaceTokens {
                    let background = palette[surface].nsColor
                    for text in ThemePalette.textTokens {
                        XCTAssertGreaterThanOrEqual(contrast(palette[text].nsColor, background), 4.5,
                            "\(label): \(text) on \(surface)")
                        pairs += 1
                    }
                    for state in ThemePalette.stateTokens {
                        // Glyph requirement is 3:1; these colours also carry visible labels (4.5:1).
                        let ratio = contrast(palette[state].nsColor, background)
                        XCTAssertGreaterThanOrEqual(ratio, 3, "\(label): \(state) glyph on \(surface)")
                        XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(label): \(state) label on \(surface)")
                        pairs += 1
                    }
                    XCTAssertGreaterThanOrEqual(contrast(palette[.accent].nsColor, background), 3, "\(label): accent on \(surface)")
                    for (index, ring) in palette.castRings.enumerated() {
                        XCTAssertGreaterThanOrEqual(contrast(ring.nsColor, background), 4.5,
                            "\(label): \(DesignTokens.castCategories[index]) ring/label on \(surface)")
                        pairs += 1
                    }
                }
                let button = palette[.primaryButtonFill]
                let hovered = NSColor(srgbRed: button.red * 0.94 + 0.06, green: button.green * 0.94 + 0.06,
                    blue: button.blue * 0.94 + 0.06, alpha: 1)
                XCTAssertGreaterThanOrEqual(contrast(palette[.onPrimary].nsColor, hovered), 4.5, "\(label): hovered primary label")
                for fill in [ThemePalette.Token.primaryButtonFill, .accentStrong] {
                    XCTAssertGreaterThanOrEqual(contrast(palette[.onPrimary].nsColor, palette[fill].nsColor), 4.5,
                        "\(label): primary label on \(fill)")
                }
            }
        }
        XCTAssertEqual(pairs, 2400)
    }

    func testTenUniqueThemesDefaultAndPreferenceRoundTrip() throws {
        XCTAssertEqual(ColourTheme.allCases.count, 10)
        XCTAssertEqual(ColourTheme.allCases.first, .dusk)
        XCTAssertEqual(Set(ColourTheme.allCases.map(\.name)).count, 10)
        for dark in [false, true] {
            XCTAssertEqual(Set(ColourTheme.allCases.map { $0.palette(dark: dark)[.accent] }).count, 10)
        }
        let suite = "ColourThemeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("retired-theme", forKey: ThemeStore.preferenceKey)
        let store = ThemeStore(defaults: defaults)
        XCTAssertEqual(store.selected, .dusk)
        for theme in ColourTheme.allCases {
            store.selected = theme
            XCTAssertEqual(ThemeStore(defaults: defaults).selected, theme)
        }
    }

    func testTokenReadsParticipateInLiveObservationAndResolveBothAppearances() throws {
        let previous = ThemeStore.shared.selected
        let stored = UISnapshotMode.defaults.string(forKey: ThemeStore.preferenceKey)
        defer {
            ThemeStore.shared.selected = previous
            if let stored { UISnapshotMode.defaults.set(stored, forKey: ThemeStore.preferenceKey) }
            else { UISnapshotMode.defaults.removeObject(forKey: ThemeStore.preferenceKey) }
        }
        ThemeStore.shared.selected = .dusk
        let changed = expectation(description: "Token observation invalidates")
        withObservationTracking { _ = DesignTokens.accent } onChange: { changed.fulfill() }
        ThemeStore.shared.selected = .tide
        wait(for: [changed], timeout: 0.1)
        for theme in ColourTheme.allCases {
            ThemeStore.shared.selected = theme
            for dark in [false, true] {
                let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
                appearance.performAsCurrentDrawingAppearance {
                    for token in ThemePalette.Token.allCases {
                        let actual = DesignTokens.nativeColour(token).usingColorSpace(.sRGB)!
                        let expected = theme.palette(dark: dark)[token].nsColor
                        XCTAssertEqual(actual.redComponent, expected.redComponent, accuracy: 0.00001)
                        XCTAssertEqual(actual.greenComponent, expected.greenComponent, accuracy: 0.00001)
                        XCTAssertEqual(actual.blueComponent, expected.blueComponent, accuracy: 0.00001)
                    }
                }
            }
        }
    }

    func testActivityMeaningRetainsDistinctShapesAndLabels() {
        let activities: [LiveSession.Activity] = [.working, .waiting, .idle, .done, .stale]
        XCTAssertEqual(activities.map(\.rawValue), ["Working", "Waiting on you", "Idle", "Done", "Stale"])
        XCTAssertEqual(Set(activities.map(\.symbol)).count, activities.count)
    }
}
