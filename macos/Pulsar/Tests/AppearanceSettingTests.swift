import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class AppearanceSettingTests: XCTestCase {
    private var suite = ""
    override func setUp() { suite = "PulsarTests.appearance." + UUID().uuidString }
    override func tearDown() { TestDefaults.suite(suite)?.removePersistentDomain(forName: suite) }

    func testEachModeMapsToTheRightAppearance() {
        XCTAssertNil(AppearanceOverride.system.appearance)
        XCTAssertEqual(AppearanceOverride.light.appearance?.name, .aqua)
        XCTAssertEqual(AppearanceOverride.dark.appearance?.name, .darkAqua)
        XCTAssertEqual(AppearanceOverride.allCases.map(\.name), ["System", "Light", "Dark"])
    }

    func testDefaultsToSystem() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        XCTAssertEqual(AppearanceStore(defaults: defaults).selected, .system)
        defaults.set("sepia", forKey: AppearanceStore.preferenceKey)
        XCTAssertEqual(AppearanceStore(defaults: defaults).selected, .system, "unknown values fall back to System")
    }

    func testChoicePersistsAndAppliesLive() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        let previous = NSApp.appearance
        defer { NSApp.appearance = previous }
        let store = AppearanceStore(defaults: defaults)
        for mode in [AppearanceOverride.dark, .light, .system] {
            store.selected = mode
            XCTAssertEqual(defaults.string(forKey: AppearanceStore.preferenceKey), mode.rawValue)
            XCTAssertEqual(AppearanceStore(defaults: defaults).selected, mode)
            XCTAssertEqual(NSApp.appearance?.name, mode.appearance?.name)
        }
    }

    func testEnvironmentOverrideWinsAtLaunchOnlyWhenValid() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        defaults.set("dark", forKey: AppearanceStore.preferenceKey)
        let store = AppearanceStore(defaults: defaults)
        XCTAssertEqual(store.launchMode(environment: [:]), .dark)
        XCTAssertEqual(store.launchMode(environment: [AppearanceStore.environmentKey: "light"]), .light)
        XCTAssertEqual(store.launchMode(environment: [AppearanceStore.environmentKey: "bogus"]), .dark)
    }

    /// Every surface inherits NSApp.appearance; a view or window that pins its own scheme breaks the setting.
    func testNoSurfacePinsItsOwnScheme() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
        let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        XCTAssertGreaterThan(files.count, 100)
        let allowed: Set<String> = ["AppearanceSetting.swift", "AppDelegate.swift"]
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains(".preferredColorScheme("), file.lastPathComponent)
            XCTAssertFalse(text.contains("environment(\\.colorScheme"), file.lastPathComponent)
            XCTAssertFalse(text.contains("color-scheme:"), file.lastPathComponent)
            guard !allowed.contains(file.lastPathComponent) else { continue }
            XCTAssertFalse(text.contains("NSAppearance(named"), file.lastPathComponent)
            XCTAssertFalse(text.range(of: #"\.appearance\s*=[^=]"#, options: .regularExpression) != nil, file.lastPathComponent)
        }
    }

    // MARK: Settings sidebar

    func testEverySectionIsReachableFromTheSidebarWithIconAndLabel() {
        let sections = SettingsSection.allCases
        XCTAssertEqual(sections.map(\.title), ["General", "Appearance", "Accounts", "Models", "Drones", "Voice", "Dictation", "Panels", "Setup", "Advanced"])
        XCTAssertEqual(Set(sections.map(\.systemImage)).count, sections.count)
        for section in sections {
            XCTAssertNotNil(NSImage(systemSymbolName: section.systemImage, accessibilityDescription: nil), section.title)
        }
        let action = SettingsWindowAction()
        action.handler = {}
        for section in sections {
            XCTAssertTrue(action.open(section: section))
            XCTAssertEqual(action.section, section)
        }
    }

    func testSelectedSectionPersists() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(suite))
        XCTAssertEqual(SettingsWindowAction(defaults: defaults).section, .general)
        let action = SettingsWindowAction(defaults: defaults)
        action.section = .appearance
        XCTAssertEqual(SettingsWindowAction(defaults: defaults).section, .appearance)
        defaults.set("gone", forKey: SettingsWindowAction.sectionKey)
        XCTAssertEqual(SettingsWindowAction(defaults: defaults).section, .general)
        XCTAssertEqual(SettingsWindowAction().section, .general, "without defaults nothing is read")
    }

    func testSettingsUsesTheSidebarAndAppearanceIsItsOwnSection() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let view = try String(contentsOf: tests.deletingLastPathComponent()
            .appendingPathComponent("Sources/Views/Popover/SettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("SettingsSidebar(selection: $windowAction.section)"))
        XCTAssertFalse(view.contains("Picker(\"Section\""), "the top tab bar is gone")
        let appearance = try XCTUnwrap(view.range(of: "case .appearance:"))
        let accounts = try XCTUnwrap(view.range(of: "case .accounts:"))
        let block = view[appearance.upperBound..<accounts.lowerBound]
        XCTAssertTrue(block.contains("AppearanceModeSection()") && block.contains("ThemePicker()"))
        XCTAssertEqual(view.components(separatedBy: "ThemePicker()").count, 2, "theme picker appears only under Appearance")
    }

    // MARK: Tiles

    func testTilesLeadWithTriColourIconsFromTheTokens() {
        for theme in ColourTheme.allCases {
            let light = theme.palette(dark: false), dark = theme.palette(dark: true)
            XCTAssertEqual(ThemeSwatch.colours(theme, dark: false), [light[.surface], light[.raised], light[.accent]])
            XCTAssertEqual(ThemeSwatch.rows(for: .light, theme: theme), [[light[.surface], light[.raised], light[.accent]]])
            XCTAssertEqual(ThemeSwatch.rows(for: .dark, theme: theme), [[dark[.surface], dark[.raised], dark[.accent]]])
            XCTAssertEqual(ThemeSwatch.rows(for: .system, theme: theme),
                           [ThemeSwatch.colours(theme, dark: false), ThemeSwatch.colours(theme, dark: true)], "System is half light, half dark")
        }
    }

    func testTileVoiceOverLabelsNameTheSelection() {
        XCTAssertEqual(ThemeSwatch.accessibilityLabel("Appearance", "Dark", selected: true), "Appearance: Dark, selected")
        XCTAssertEqual(ThemeSwatch.accessibilityLabel("Appearance", "Light", selected: false), "Appearance: Light")
    }

    func testAppearanceSectionRendersItsTiles() {
        let host = NSHostingView(rootView: Form { AppearanceModeSection(); ThemePicker() }.formStyle(.grouped))
        host.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 100)
    }
}
