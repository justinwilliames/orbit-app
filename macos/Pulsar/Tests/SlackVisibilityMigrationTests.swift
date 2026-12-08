import XCTest
@testable import Pulsar

/// The layout store is the only source of truth for whether Slack shows. The retired
/// `commandCentre.showSlack` key is read once, then removed.
@MainActor
final class SlackVisibilityMigrationTests: XCTestCase {
    private var names: [String] = []

    private func isolatedDefaults() -> UserDefaults {
        let name = "PulsarTests.slackVisibility." + UUID().uuidString
        names.append(name)
        return TestDefaults.suite(name)!
    }

    override func tearDown() {
        for name in names { TestDefaults.suite(name)?.removePersistentDomain(forName: name) }
        names = []
        super.tearDown()
    }

    func testLegacyShowSlackFalseHidesSlackAndKeepsSavedViews() throws {
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: SlackVisibilityMigration.legacyKey)
        var shown = ModuleLayout.preset(.default)
        shown.hidden.remove(.slack)
        XCTAssertTrue(shown.isValid)
        let views = try XCTUnwrap(ModuleLayoutReader.data([SavedView(name: "Chat", layout: shown)]))
        defaults.set(views, forKey: ModuleLayoutStore.storageKey + ".views")
        XCTAssertNil(defaults.data(forKey: ModuleLayoutStore.storageKey))

        let store = ModuleLayoutStore(defaults: defaults)

        XCTAssertTrue(store.layout.hidden.contains(.slack))
        let saved = try XCTUnwrap(store.savedViews.first { $0.name == "Chat" })
        XCTAssertFalse(saved.layout.hidden.contains(.slack))
        XCTAssertEqual(defaults.data(forKey: ModuleLayoutStore.storageKey + ".views"), views)
        XCTAssertNil(defaults.object(forKey: SlackVisibilityMigration.legacyKey))
        let persisted = try XCTUnwrap(defaults.data(forKey: ModuleLayoutStore.storageKey).flatMap(ModuleLayoutReader.layout))
        XCTAssertTrue(persisted.hidden.contains(.slack))
    }

    func testCurrentLayoutShowingSlackWinsOverLegacyFalse() throws {
        let defaults = isolatedDefaults()
        var current = ModuleLayout.preset(.default)
        current.hidden.remove(.slack)
        XCTAssertTrue(current.isValid)
        defaults.set(try JSONEncoder().encode(current), forKey: ModuleLayoutStore.storageKey)
        defaults.set(false, forKey: SlackVisibilityMigration.legacyKey)

        let store = ModuleLayoutStore(defaults: defaults)

        XCTAssertFalse(store.layout.hidden.contains(.slack))
        XCTAssertNil(defaults.object(forKey: SlackVisibilityMigration.legacyKey))
    }

    func testHiddenSlackNeverLoads() {
        let defaults = isolatedDefaults()
        XCTAssertNil(defaults.object(forKey: SlackVisibilityMigration.legacyKey))
        let store = ModuleLayoutStore(defaults: defaults)
        store.apply(.default)
        XCTAssertTrue(store.layout.hidden.contains(.slack))

        let slack = SlackWebModel()
        _ = slack.webView

        XCTAssertFalse(slack.started, "Building the Slack web view must not load Slack")
    }
}
