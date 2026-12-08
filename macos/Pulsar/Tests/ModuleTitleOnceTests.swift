import XCTest
import SwiftUI
@testable import Pulsar

/// The module bar names every module. A module body that repeats that name as its own
/// heading shows the title twice. Live map is checked in its own lane; the Orchestrator and
/// Slack bodies are web pages the app does not draw.
@MainActor
final class ModuleTitleOnceTests: XCTestCase {
    private func shownText<V: View>(_ view: V, size: CGSize = CGSize(width: 360, height: 600)) -> [String] {
        _ = NSApplication.shared
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = host; window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.08)) }
        func walk(_ value: AnyObject, _ depth: Int = 0) -> [String] {
            guard depth < 40 else { return [] }
            var found = [value.accessibilityLabel?()].compactMap { $0 }
            if let object = value as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = object.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { found.append(text) }
            return found + (value.accessibilityChildren?() ?? []).flatMap { walk($0 as AnyObject, depth + 1) }
        }
        return walk(host).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("module-title-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".claude/pulsar"), withIntermediateDirectories: true)
        return url
    }

    /// The checker must see a heading when one is drawn, or a pass means nothing.
    func testCheckerSeesAHeadingWhenOneIsDrawn() {
        XCTAssertTrue(shownText(SystemHealthView(model: SystemHealthModel(), fixture: true)).contains(ModuleID.systemHealth.title))
    }

    func testAgentsModuleKeepsItsCountWithoutRepeatingItsTitle() {
        let defaults = TestDefaults.suite("PulsarTests.titleOnce." + UUID().uuidString)!
        let shown = shownText(AgentBar(viewModel: DashboardViewModel(), sessions: LiveSessionStore(), embedded: true).defaultAppStorage(defaults))
        XCTAssertFalse(shown.contains(ModuleID.cast.title), shown.joined(separator: " | "))
        XCTAssertTrue(shown.contains { $0.contains("session") || $0.contains("agent") }, "the live count stays: " + shown.joined(separator: " | "))
    }

    func testSystemHealthModuleDoesNotRepeatItsTitle() {
        let shown = shownText(SystemHealthView(model: SystemHealthModel(), fixture: true, embedded: true))
        XCTAssertFalse(shown.contains(ModuleID.systemHealth.title), shown.joined(separator: " | "))
    }

    func testMissionsModuleDoesNotRepeatItsTitle() throws {
        let home = try home(); defer { try? FileManager.default.removeItem(at: home) }
        let shown = shownText(WorkLogView(store: WorkLogStore(home: home), fixedNow: Date()))
        XCTAssertFalse(shown.contains(ModuleID.missions.title), shown.joined(separator: " | "))
    }
}
