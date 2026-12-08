import AppKit
import XCTest
@testable import Pulsar

@MainActor
final class SetupOnceTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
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
    func testALostSettingsFileOnAMacThatWasSetUpIsRecognised() throws {
        let home = try home(), seats = home.appendingPathComponent(".claude/command-centre.json")
        let skill = home.appendingPathComponent(".claude/skills/pulsar/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        let both = #"{"chiefOfStaffSessionId":"local_a","commandCentreSessionId":"local_b"}"#
        try Data(both.utf8).write(to: seats)
        XCTAssertFalse(SetupRecord.alreadyDone(defaults: fresh(), home: home), "seats alone are setup's third step")
        try Data("skill".utf8).write(to: skill)
        for (text, done) in [("{}", false), ("broken", false), (#"{"chiefOfStaffSessionId":"local_a"}"#, false),
                             (#"{"chiefOfStaffSessionId":"local_a","commandCentreSessionId":""}"#, false), (both, true)] {
            try Data(text.utf8).write(to: seats)
            XCTAssertEqual(SetupRecord.alreadyDone(defaults: fresh(), home: home), done, text)
        }
        for key in ["onboarding.currentStep", "onboarding.welcomed", "onboarding.skipped", "onboarding.skippedSteps"] {
            let midway = fresh(); midway.set(1, forKey: key)
            XCTAssertFalse(SetupRecord.alreadyDone(defaults: midway, home: home), "a setup in progress carries on: " + key)
        }
    }
    func testALayoutSavedDuringSetupNeverSkipsIt() throws {
        let defaults = fresh(), home = try home()
        ModuleLayoutStore(defaults: defaults).reveal(.chat)
        SetupRecord.restore(defaults: defaults, home: home)
        XCTAssertFalse(defaults.bool(forKey: "onboarding.complete"))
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
