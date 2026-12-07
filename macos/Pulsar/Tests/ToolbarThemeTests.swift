import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Command Centre top toolbar: the colour theme recolours its controls. Offscreen only.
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

    private struct Fixture {
        let window: OffscreenTestWindow
        let coordinator: ModuleToolbar.Coordinator
        let defaults: UserDefaults
        let suite: String
    }
    private func mount() throws -> Fixture {
        _ = NSApplication.shared
        let suite = "Pulsar.ToolbarThemeTests." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: defaults), viewModel: DashboardViewModel())
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 200),
                                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1300, height: 200))
        window.orderFrontRegardless()
        coordinator.install(on: window)
        window.displayIfNeeded()
        return Fixture(window: window, coordinator: coordinator, defaults: defaults, suite: suite)
    }
    private func item(_ id: String, in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == id }
    }

    @available(macOS 26, *)
    func testThemeSwitchRecoloursEveryToolbarControlInLightAndDark() throws {
        let previous = ThemeStore.shared.selected
        let stored = UISnapshotMode.defaults.string(forKey: ThemeStore.preferenceKey)
        defer {
            ThemeStore.shared.selected = previous
            if let stored { UISnapshotMode.defaults.set(stored, forKey: ThemeStore.preferenceKey) }
            else { UISnapshotMode.defaults.removeObject(forKey: ThemeStore.preferenceKey) }
        }
        let fixture = try mount()
        defer { fixture.window.orderOut(nil); fixture.window.close(); fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        let window = fixture.window, coordinator = fixture.coordinator
        let popup = try XCTUnwrap(item("Pulsar.layout", in: window)?.view as? NSPopUpButton)
        let save = try XCTUnwrap(item("Pulsar.saveView", in: window))
        let settings = try XCTUnwrap(item("Pulsar.settings", in: window))

        var seen: [ColourTheme: [Bool: [[CGFloat]]]] = [:]
        for theme in [ColourTheme.dusk, .tide, .ember] {
            ThemeStore.shared.selected = theme
            coordinator.refreshColours(theme: theme)
            for dark in [false, true] {
                let expected = rgb(DesignTokens.nativeColour(.accent), dark: dark)
                let colours = [
                    rgb(try XCTUnwrap(coordinator.toggles.selectedSegmentBezelColor), dark: dark),
                    rgb(try XCTUnwrap(popup.bezelColor), dark: dark),
                    rgb(try XCTUnwrap(save.backgroundTintColor), dark: dark),
                    rgb(try XCTUnwrap(settings.backgroundTintColor), dark: dark),
                ]
                for colour in colours { XCTAssertEqual(colour, expected, "\(theme) \(dark ? "dark" : "light")") }
                seen[theme, default: [:]][dark] = colours
            }
        }
        // A different theme gives a different colour, and light differs from dark.
        XCTAssertNotEqual(seen[.dusk]![false]![0], seen[.tide]![false]![0])
        XCTAssertNotEqual(seen[.tide]![false]![0], seen[.ember]![false]![0])
        XCTAssertNotEqual(seen[.tide]![false]![0], seen[.tide]![true]![0])
    }

    func testAppearanceChangeReappliesTheColours() throws {
        let previous = ThemeStore.shared.selected
        defer { ThemeStore.shared.selected = previous }
        ThemeStore.shared.selected = .grove
        let fixture = try mount()
        defer { fixture.window.orderOut(nil); fixture.window.close(); fixture.defaults.removePersistentDomain(forName: fixture.suite) }
        fixture.coordinator.toggles.selectedSegmentBezelColor = .systemPink
        fixture.window.appearance = NSAppearance(named: .darkAqua)
        fixture.window.displayIfNeeded()
        XCTAssertEqual(rgb(try XCTUnwrap(fixture.coordinator.toggles.selectedSegmentBezelColor), dark: true),
                       rgb(DesignTokens.nativeColour(.accent), dark: true))
    }

    /// Opt-in proof: the toolbar before (dusk, default) and after (ember), light and dark.
    func testProofRenders() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PULSAR_UI_PROOF"] else { throw XCTSkip("Set PULSAR_UI_PROOF for proof renders.") }
        let previous = ThemeStore.shared.selected
        let stored = UISnapshotMode.defaults.string(forKey: ThemeStore.preferenceKey)
        defer {
            ThemeStore.shared.selected = previous
            if let stored { UISnapshotMode.defaults.set(stored, forKey: ThemeStore.preferenceKey) }
            else { UISnapshotMode.defaults.removeObject(forKey: ThemeStore.preferenceKey) }
        }
        for dark in [false, true] {
            let fixture = try mount()
            defer { fixture.window.orderOut(nil); fixture.window.close(); fixture.defaults.removePersistentDomain(forName: fixture.suite) }
            fixture.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (label, theme) in [("before-dusk", ColourTheme.dusk), ("after-ember", .ember)] {
                ThemeStore.shared.selected = theme
                fixture.coordinator.refreshColours(theme: theme)
                try await SafeSleep.sleep(.milliseconds(300))
                fixture.window.displayIfNeeded()
                let frame = try XCTUnwrap(fixture.window.contentView?.superview)
                let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("ui-toolbar-\(label)-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
