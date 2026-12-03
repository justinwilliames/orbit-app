import AppKit
import XCTest
@testable import Pulsar

@MainActor
final class SetupOnceTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("setup-once-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func fresh() -> UserDefaults { TestDefaults.suite("setup." + UUID().uuidString)! }

    func testANewMacSeesSetup() throws {
        let home = try home(), defaults = fresh()
        XCTAssertFalse(SetupRecord.alreadyDone(defaults: defaults, home: home))
        SetupRecord.restore(defaults: defaults, home: home)
        XCTAssertFalse(defaults.bool(forKey: "onboarding.complete"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: SetupRecord.file(home: home).path))
    }
    func testFinishedOnceStaysFinishedWithoutItsSettings() throws {
        let home = try home()
        SetupRecord.finish(defaults: fresh(), home: home)
        // Killed before the settings were saved, or the settings service unreadable: nothing in them.
        for _ in 0..<3 {
            let relaunched = fresh()
            XCTAssertTrue(SetupRecord.alreadyDone(defaults: relaunched, home: home))
            SetupRecord.restore(defaults: relaunched, home: home)
            XCTAssertTrue(relaunched.bool(forKey: "onboarding.complete"), "an older build reads this flag")
        }
    }
    func testASavedLayoutOrAnAssignedOrchestratorIsEnough() throws {
        let withLayout = fresh(), first = try home()
        ModuleLayoutStore(defaults: withLayout).persist()
        SetupRecord.restore(defaults: withLayout, home: first)
        XCTAssertTrue(withLayout.bool(forKey: "onboarding.complete"))
        let midway = fresh(); midway.set(2, forKey: "onboarding.currentStep"); ModuleLayoutStore(defaults: midway).persist()
        XCTAssertFalse(SetupRecord.alreadyDone(defaults: midway, home: try home()), "a setup in progress carries on")
        let second = try home(), seats = second.appendingPathComponent(".claude/command-centre.json")
        try FileManager.default.createDirectory(at: seats.deletingLastPathComponent(), withIntermediateDirectories: true)
        for (text, done) in [("{}", false), (#"{"chiefOfStaffSessionId":""}"#, false), ("broken", false), (#"{"chiefOfStaffSessionId":"local_sample"}"#, true)] {
            try Data(text.utf8).write(to: seats)
            XCTAssertEqual(SetupRecord.alreadyDone(defaults: fresh(), home: second), done, text)
        }
    }
    func testTheToolbarShowsOnlyTheNameDuringSetup() throws {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let coordinator = ModuleToolbar.Coordinator(store: ModuleLayoutStore(defaults: fresh()), viewModel: DashboardViewModel())
        coordinator.install(on: window)
        let normal = try XCTUnwrap(window.toolbar?.items.map(\.itemIdentifier.rawValue))
        coordinator.show(setup: true)
        XCTAssertEqual(window.toolbar?.items.map(\.itemIdentifier.rawValue), ["Pulsar.mark"])
        coordinator.show(setup: false)
        XCTAssertEqual(window.toolbar?.items.map(\.itemIdentifier.rawValue), normal)
        XCTAssertTrue(window.toolbar!.items.contains { $0.view is ModuleToggleBar })
    }
}
