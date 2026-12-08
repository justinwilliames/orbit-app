import XCTest
@testable import Pulsar

/// The Drones settings page, logic only. Every test uses a temporary context root
/// and a fixed clock, so nothing touches ~/Library/Application Support/Pulsar/context.
@MainActor
final class DronesSettingsTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_796_000_000)

    private func kit(_ drone: String, tools: Int) -> DroneToolkit {
        DroneToolkit(id: drone + "-kit", title: drone, drone: drone, pack: drone, server: "server-" + drone,
                     connectors: [], tools: (0..<tools).map { "tool\($0)" }, briefLine: "")
    }

    private func makeModel(onChange: ((Int) -> Void)? = nil) throws -> DronesSettingsModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drones-settings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = DroneContextStore(root: root, knownDrones: ["iris", "echo", "vector", "pulsar"],
                                      timeZone: TimeZone(identifier: "UTC")!) { [unowned self] in self.clock }
        let catalog = ToolkitCatalog(toolkits: [kit("iris", tools: 3), kit("echo", tools: 1),
                                                kit("vector", tools: 0), kit("pulsar", tools: 0)],
                                     connectors: [], keychainService: "test")
        return DronesSettingsModel(store: store, catalog: catalog, displayName: { $0.uppercased() }, onChange: onChange)
    }

    func testPendingListsProposalsAcrossDrones() throws {
        var badge = -1
        let model = try makeModel { badge = $0 }
        try model.store.propose(drone: "iris", text: "Prefers short subject lines.")
        try model.store.propose(drone: "echo", text: "See [this](https://example.com) for the style.")
        model.reload()
        XCTAssertEqual(model.pending.count, 2)
        XCTAssertEqual(Set(model.pending.map(\.drone)), ["iris", "echo"])
        XCTAssertEqual(Set(model.pending.map(\.droneName)), ["IRIS", "ECHO"])
        XCTAssertTrue(model.pending.allSatisfy { $0.date == "2026-11-30" }, model.pending.map(\.date).description)
        // The text is kept exactly as written: the view shows it verbatim, never as a link.
        XCTAssertTrue(model.pending.contains { $0.text == "See [this](https://example.com) for the style." })
        XCTAssertEqual(badge, 2)
    }

    func testApproveMovesTextIntoTheBrainAndClearsItFromPending() throws {
        var badge = -1
        let model = try makeModel { badge = $0 }
        try model.store.propose(drone: "iris", text: "Sends go out on Tuesdays.")
        model.reload()
        let row = try XCTUnwrap(model.pending.first)
        model.approve(row)
        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(badge, 0)
        XCTAssertEqual(model.pendingNote, DronesCopy.approved)
        XCTAssertTrue(try model.store.brain(for: "iris").contains("Sends go out on Tuesdays."))
        let iris = try XCTUnwrap(model.drones.first { $0.id == "iris" })
        XCTAssertTrue(iris.brain.contains("Sends go out on Tuesdays."), "the brain row refreshes after approval")
        XCTAssertNotNil(iris.lastChanged)
    }

    func testRejectLeavesTheBrainUnchanged() throws {
        let model = try makeModel()
        try model.store.propose(drone: "echo", text: "Always use exclamation marks.")
        model.reload()
        let before = try model.store.brain(for: "echo")
        model.reject(try XCTUnwrap(model.pending.first))
        XCTAssertTrue(model.pending.isEmpty)
        XCTAssertEqual(model.pendingNote, DronesCopy.rejected)
        XCTAssertEqual(try model.store.brain(for: "echo"), before)
        XCTAssertEqual(try model.store.proposals(for: "echo").first?.status, .rejected)
    }

    func testAboutYouSaveRoundTrips() throws {
        let model = try makeModel()
        model.reload()
        XCTAssertTrue(model.about.isEmpty)
        for (index, field) in DronesCopy.fields.enumerated() {
            model.about[keyPath: field.keyPath] = "Value \(index)\nsecond line"
        }
        model.saveAboutYou()
        XCTAssertEqual(model.aboutNote, DronesCopy.saved)
        let fresh = try makeModelSharing(model.store)
        fresh.reload()
        XCTAssertEqual(fresh.about, model.about)
        XCTAssertEqual(fresh.about.neverDo, "Value 5\nsecond line")
        XCTAssertEqual(DronesCopy.fields.count, 6)
    }

    private func makeModelSharing(_ store: DroneContextStore) throws -> DronesSettingsModel {
        DronesSettingsModel(store: store, catalog: nil)
    }

    func testStaleLabelAt91DaysWithInjectedClock() throws {
        let model = try makeModel()
        try model.store.propose(drone: "vector", text: "Roadmap reviews happen monthly.")
        model.reload()
        model.approve(try XCTUnwrap(model.pending.first))
        let brainURL = try model.store.brainURL("vector")
        try FileManager.default.setAttributes([.modificationDate: clock], ofItemAtPath: brainURL.path)
        model.reloadDrones()
        XCTAssertEqual(model.drones.first { $0.id == "vector" }?.isStale, false)
        clock = clock.addingTimeInterval(91 * 86_400)
        model.reloadDrones()
        XCTAssertEqual(model.drones.first { $0.id == "vector" }?.isStale, true)
        XCTAssertEqual(DronesCopy.stale, "Stale")
        // A drone with no brain is never stale.
        XCTAssertEqual(model.drones.first { $0.id == "iris" }?.isStale, false)
    }

    func testDroneRowsFollowPacksWithToolCounts() throws {
        let model = try makeModel()
        model.reload()
        XCTAssertEqual(model.drones.map(\.id), ["iris", "echo", "vector", "pulsar"])
        XCTAssertEqual(model.drones.map(\.toolCount), [3, 1, 0, 0])
        XCTAssertEqual(DronesCopy.tools(0), "No tools")
        XCTAssertEqual(DronesCopy.tools(1), "1 tool")
        XCTAssertEqual(DronesCopy.tools(57), "57 tools")
        let iris = try XCTUnwrap(model.drones.first)
        XCTAssertEqual(iris.folder?.lastPathComponent, "iris")
        XCTAssertTrue(iris.folder?.path.hasPrefix(model.store.root.path) ?? false)
        XCTAssertEqual(DronesSettingsModel.dayString(nil), DronesCopy.notChanged)
    }

    func testNoStringSaysMCP() throws {
        for string in DronesCopy.all {
            XCTAssertFalse(string.contains("MCP"), string)
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Views/Popover/DronesSettingsView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(text.contains("MCP"))
    }
}
