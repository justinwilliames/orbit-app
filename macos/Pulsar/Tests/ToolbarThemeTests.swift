import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// The nav bar replaced the themed top toolbar. It keeps one dark surface in every colour theme
/// and both appearances, so its white icons and labels stay readable. Offscreen only.
@MainActor
final class ToolbarThemeTests: XCTestCase {
    private func rgb(_ colour: NSColor, dark: Bool) -> [CGFloat] {
        var out: [CGFloat] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = colour.usingColorSpace(.sRGB)!
            out = [c.redComponent, c.greenComponent, c.blueComponent]
        }
        return out
    }

    func testNavSurfaceStaysDarkInEveryThemeAndAppearance() {
        let previous = ThemeStore.shared.selected
        defer { ThemeStore.shared.selected = previous }
        let surface = NSColor(NavRailView.background)
        var seen: Set<[CGFloat]> = []
        for theme in [ColourTheme.dusk, .tide, .ember, .grove] {
            ThemeStore.shared.selected = theme
            for dark in [false, true] {
                let c = rgb(surface, dark: dark)
                let luminance = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
                XCTAssertLessThan(luminance, 0.2, "\(theme) \(dark ? "dark" : "light")")
                seen.insert(c)
            }
        }
        XCTAssertEqual(seen.count, 2, "one colour per appearance, whatever the theme")
    }

    func testNavRendersInLightAndDarkWindows() async throws {
        let suite = "Pulsar.ToolbarThemeTests." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for dark in [false, true] {
            let nav = NavRailFixture(store: ModuleLayoutStore(defaults: defaults), meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }))
            defer { nav.close() }
            nav.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await SafeSleep.sleep(.milliseconds(60))
            XCTAssertTrue(nav.text().contains("Settings"), dark ? "dark" : "light")
            XCTAssertFalse(nav.window.isOnAnyScreen)
        }
    }
}
