import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// The nav bar that replaced the top toolbar: it mounts offscreen and its items are pressed
/// through accessibility, the way VoiceOver would.
@MainActor
struct NavRailFixture {
    let window: OffscreenTestWindow
    let host: NSView
    let placement: NavRailPlacement

    init(store: ModuleLayoutStore, model: DashboardViewModel? = nil, meeting: MeetingAutoMute,
         strip: Bool = false, size: CGSize = CGSize(width: 70, height: 760), openSettings: @escaping () -> Void = {}) {
        _ = NSApplication.shared
        placement = NavRailPlacement(); placement.strip = strip
        let actions = ModuleMenu(store: store), model = model ?? DashboardViewModel()
        host = NSHostingView(rootView: NavRailView(store: store, placement: placement, actions: actions, viewModel: model,
                                                   meeting: meeting, openSettings: openSettings).interfaceScaleRoot())
        window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host.frame = CGRect(origin: .zero, size: size)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
    }

    func element(_ identifier: String) -> AnyObject? {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func find(_ object: AnyObject, depth: Int) -> AnyObject? {
            guard depth < 40 else { return nil }
            if object.accessibilityIdentifier?() == identifier { return object }
            for child in object.accessibilityChildren?() ?? [] {
                if let found = find(child as AnyObject, depth: depth + 1) { return found }
            }
            return nil
        }
        return find(host, depth: 0)
    }
    @discardableResult func press(_ identifier: String) -> Bool { element(identifier)?.accessibilityPerformPress?() ?? false }
    func help(_ identifier: String) -> String? { element(identifier)?.accessibilityHelp?() }
    func text() -> String { UISnapshotHarness.visibleText(in: window) }
    func close() { window.contentView = nil; window.close() }
}

@MainActor
final class NavRailTests: XCTestCase {
    override func setUp() { _ = NSApplication.shared }

    private func defaults() -> (UserDefaults, String) {
        let name = "Pulsar.NavRail." + UUID().uuidString
        return (TestDefaults.suite(name)!, name)
    }

    func testRailHasEveryToggleThenVoiceSaveViewsAndSettings() throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        let nav = NavRailFixture(store: ModuleLayoutStore(defaults: defaults), meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }))
        defer { nav.close() }
        let ids = ModuleID.toggleOrder.map { "NavRail.toggle." + $0.rawValue } + ["NavRail.voice", "NavRail.save_view", "NavRail.views", "NavRail.settings"]
        for id in ids { XCTAssertNotNil(nav.element(id), id) }
        let text = nav.text()
        for label in ["Agents", "Missions", "Pulsar", "Map", "Health", "Slack", "Voice", "Save", "Views", "Settings"] {
            XCTAssertTrue(text.contains(label), "\(label) in \(text)")
        }
        XCTAssertFalse(nav.window.isOnAnyScreen)
    }

    func testEveryToggleShowsAndHidesItsModuleInOneClick() throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let nav = NavRailFixture(store: store, meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }))
        defer { nav.close() }
        for id in ModuleID.toggleOrder {
            for _ in 0..<2 {
                let wasShown = !store.layout.hidden.contains(id)
                XCTAssertTrue(nav.press("NavRail.toggle." + id.rawValue), id.rawValue)
                XCTAssertEqual(store.layout.hidden.contains(id), wasShown, id.rawValue)
                XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout.hidden, store.layout.hidden)
            }
        }
    }

    func testSaveAsksForANameAndSettingsOpens() throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        var opened = 0, asked = 0
        let nav = NavRailFixture(store: ModuleLayoutStore(defaults: defaults), meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }),
                                 openSettings: { opened += 1 })
        defer { nav.close() }
        let token = NotificationCenter.default.addObserver(forName: ModuleMenu.saveRequested, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { asked += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        XCTAssertTrue(nav.press("NavRail.save_view")); XCTAssertEqual(asked, 1)
        XCTAssertTrue(nav.press("NavRail.settings")); XCTAssertEqual(opened, 1)
    }

    func testViewsItemNamesTheCurrentViewAndMarksEdits() async throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let nav = NavRailFixture(store: store, meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }))
        defer { nav.close() }
        XCTAssertEqual(ModuleMenu.viewTitle(store), "Default")
        store.hide(.cast)
        XCTAssertEqual(ModuleMenu.viewTitle(store), "Default · edited")
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertEqual(nav.element("NavRail.views")?.accessibilityValue?() as Any? as? String, "Default · edited")
        store.savePreset("Mine")
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertEqual(nav.element("NavRail.views")?.accessibilityValue?() as Any? as? String, "Mine")
    }

    func testVoiceReflectsSpeechAndMeetingChanges() async throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        let model = DashboardViewModel()
        let meeting = MeetingAutoMute(defaults: defaults, apply: { _ in })
        let nav = NavRailFixture(store: ModuleLayoutStore(defaults: defaults), model: model, meeting: meeting)
        defer { nav.close() }
        func status() -> String? { nav.element("NavRail.voice")?.accessibilityValue?() as Any? as? String }
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertEqual(status(), "Agents speak: on")
        for muted in [true, false, true] {
            let event = try XCTUnwrap(SSEEvent.decode(name: "settings", data: Data("{\"muted\":\(muted)}".utf8)))
            model.applySSEUpdate([event])
            try await waitFor { status() == (muted ? "Agents speak: off" : "Agents speak: on") }
        }
        meeting.update(MeetingSignals(microphone: true))
        try await waitFor { status() == "Muted: meeting" }
        meeting.enabled = false
        try await waitFor { status() == "Agents speak: off" }
    }

    func testStripLaysTheSameItemsInARow() throws {
        let (defaults, name) = defaults(); defer { defaults.removePersistentDomain(forName: name) }
        let nav = NavRailFixture(store: ModuleLayoutStore(defaults: defaults), meeting: MeetingAutoMute(defaults: defaults, apply: { _ in }),
                                 strip: true, size: CGSize(width: 1200, height: 52))
        defer { nav.close() }
        let frames = ["NavRail.toggle.cast", "NavRail.toggle.missions", "NavRail.voice", "NavRail.settings"].compactMap {
            nav.element($0)?.accessibilityFrame?()
        }
        XCTAssertEqual(frames.count, 4)
        for pair in zip(frames, frames.dropFirst()) {
            XCTAssertLessThan(pair.0.minX, pair.1.minX)
            XCTAssertEqual(pair.0.midY, pair.1.midY, accuracy: 4)
        }
    }

    func testWindowChromeHasNoToolbarAndNoTitle() {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = NSToolbar(identifier: "old")
        CommandCentreWindowController.applyChrome(window)
        XCTAssertNil(window.toolbar)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
    }

    private func waitFor(_ condition: () -> Bool, timeout: Duration = .seconds(2)) async throws {
        let clock = ContinuousClock(), end = clock.now + timeout
        while !condition() {
            if clock.now > end { XCTFail("condition not met"); return }
            try await SafeSleep.sleep(.milliseconds(20))
        }
    }
}
