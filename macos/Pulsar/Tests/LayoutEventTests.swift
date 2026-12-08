import AppKit
import XCTest
@testable import Pulsar

/// `layout.apply` for every view switch and one `layout.active` row per calendar day.
@MainActor
final class LayoutEventTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private final class Clock { var now = Date(timeIntervalSince1970: 1_796_000_000) }
    private func fixture(_ body: (ModuleLayoutStore, LocalEvents, URL, UserDefaults, Clock) throws -> Void) throws {
        let name = "PulsarTests.layoutEvents." + UUID().uuidString, defaults = TestDefaults.suite(name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-layout-events-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        let clock = Clock()
        let events = LocalEvents(directory: directory, mirror: false, clock: { clock.now })
        try body(ModuleLayoutStore(defaults: defaults, events: events, clock: { clock.now }), events, directory, defaults, clock)
    }
    private func rows(_ events: LocalEvents, _ directory: URL, _ name: String) throws -> [[String: Any]] {
        events.flush()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
        return try files.flatMap { file in
            try Data(contentsOf: file).split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        }.filter { $0["name"] as? String == name }
            .sorted { ($0["ts"] as? Double ?? 0) < ($1["ts"] as? Double ?? 0) }
    }

    func testEveryViewSwitchRecordsItsStoredKeySourceAndCause() throws {
        try fixture { store, events, directory, _, _ in
            store.savePreset("Mine")
            let menu = NSMenu(title: "View"), actions = ModuleMenu(store: store)
            actions.populate(menu)
            let comms = try XCTUnwrap(menu.items.first { $0.representedObject as? String == "view:" + ModulePreset.comms.rawValue })
            actions.select(comms)
            store.applySaved("Mine")
            store.reset()
            let popup = NSMenu(title: "Layout popup"); actions.populate(popup)
            actions.select(try XCTUnwrap(popup.items.first { $0.representedObject as? String == "view:" + ModulePreset.mapFocus.rawValue }))
            let applied = try rows(events, directory, "layout.apply")
            XCTAssertEqual(applied.map { $0["target"] as? String }, ["Comms", "Mine", "Default", "Map focus"])
            XCTAssertEqual(applied.map { ($0["props"] as? [String: Any])?["source"] as? String }, ["built-in", "saved", "built-in", "built-in"])
            XCTAssertEqual(applied.map { ($0["props"] as? [String: Any])?["cause"] as? String }, ["menu", "app", "reset", "toolbar"])
            XCTAssertTrue(applied.allSatisfy { $0["surface"] as? String == "layout" })
        }
    }

    func testOneActiveRowPerCalendarDay() throws {
        try fixture { store, events, directory, defaults, clock in
            // The store's launch wrote today's row; more switches and launches the same day add none.
            store.apply(.comms); store.recordActiveIfNewDay()
            _ = ModuleLayoutStore(defaults: defaults, events: events, clock: { clock.now })
            XCTAssertEqual(try rows(events, directory, "layout.active").count, 1)
            clock.now += 26 * 3600
            store.recordActiveIfNewDay(); store.recordActiveIfNewDay(); store.apply(.default)
            let active = try rows(events, directory, "layout.active")
            XCTAssertEqual(active.count, 2)
            XCTAssertEqual(active.map { $0["target"] as? String }, ["Default", "Comms"])
            XCTAssertEqual((active[1]["props"] as? [String: Any])?["source"] as? String, "built-in")
            XCTAssertNotEqual((active[0]["props"] as? [String: Any])?["day"] as? String, (active[1]["props"] as? [String: Any])?["day"] as? String)
        }
    }

    func testActiveRowNamesASavedViewAndACustomArrangement() throws {
        try fixture { store, events, directory, _, clock in
            store.savePreset("Mine")
            clock.now += 86_400; store.recordActiveIfNewDay()
            store.toggle(.cast); store.deleteView("Mine")
            clock.now += 86_400; store.recordActiveIfNewDay()
            let active = try rows(events, directory, "layout.active")
            XCTAssertEqual(active.map { $0["target"] as? String }, ["Default", "Mine", "custom"])
            XCTAssertEqual(active.map { ($0["props"] as? [String: Any])?["source"] as? String }, ["built-in", "saved", "custom"])
        }
    }
}
