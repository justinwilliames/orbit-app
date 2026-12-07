import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Agents module: hovering a transcript portrait shows a larger portrait, name and role.
@MainActor
final class AgentPortraitHoverTests: XCTestCase {
    func testLabelNamesTheDroneAndItsRole() {
        for category in ["nebula", "nova", "pulsar"] {
            let label = AgentPortraitCard.label(for: category)
            XCTAssertEqual(label, "\(DroneRegistry.speaker(for: category).name), \(DroneRegistry.role(for: category))")
        }
        XCTAssertTrue(AgentPortraitCard.label(for: "nebula").hasSuffix("Product Designer"))
    }

    func testCardPortraitIsFarLargerThanTheTranscriptPortrait() {
        XCTAssertEqual(AgentPortraitCard.portraitSize, 96)
    }

    func testTrackerWorksWhileAnotherAppIsFrontAndNeverTakesClicks() throws {
        let probe = AgentPortraitHover.Probe(category: "nebula", portraitManager: nil)
        probe.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        probe.updateTrackingAreas()
        let area = try XCTUnwrap(probe.trackingAreas.first)
        XCTAssertTrue(area.options.contains(.activeAlways))
        XCTAssertTrue(area.options.contains(.mouseEnteredAndExited))
        XCTAssertNil(probe.hitTest(NSPoint(x: 5, y: 5)))
    }

    func testEnteringShowsTheCardAndLeavingClosesIt() throws {
        _ = NSApplication.shared
        let probe = AgentPortraitHover.Probe(category: "nebula", portraitManager: nil)
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        probe.frame = NSRect(x: 10, y: 10, width: 24, height: 24)
        content.addSubview(probe)
        window.contentView = content
        window.orderFrontRegardless()
        defer { probe.hideCard(); window.orderOut(nil); window.close() }
        let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        probe.mouseEntered(with: event)
        let popover = try XCTUnwrap(probe.popover)
        XCTAssertTrue(popover.isShown)
        let hosted = try XCTUnwrap(popover.contentViewController as? NSHostingController<AgentPortraitCard>)
        XCTAssertEqual(hosted.rootView.category, "nebula")
        probe.mouseExited(with: event)
        XCTAssertNil(probe.popover)
        XCTAssertFalse(popover.isShown)
    }

    func testTranscriptPortraitIsLabelledForAccessibility() throws {
        let code = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CommandCentre/AgentBar.swift"), encoding: .utf8)
        XCTAssertTrue(code.contains(".accessibilityLabel(AgentPortraitCard.label(for: category))"))
        XCTAssertTrue(code.contains(".activeAlways"))
        XCTAssertFalse(code.contains("liveRows"), "user rule 7 Dec: Agents module shows only the transcript")
    }

    /// Opt-in: PULSAR_UI_PROOF=<dir> writes real-size renders. Offscreen only.
    static func png(_ view: NSView, to name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["PULSAR_UI_PROOF"] else { throw XCTSkip("Set PULSAR_UI_PROOF for proof renders.") }
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    func testProofRenders() async throws {
        _ = NSApplication.shared
        guard ProcessInfo.processInfo.environment["PULSAR_UI_PROOF"] != nil else { throw XCTSkip("Set PULSAR_UI_PROOF for proof renders.") }
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let suite = "Pulsar.AgentPortraitHoverTests." + UUID().uuidString
            let defaults = try XCTUnwrap(TestDefaults.suite(suite)); defaults.set(true, forKey: "agentBar.expanded")
            let model = DashboardViewModel(); let sessions = LiveSessionStore()
            let views: [(String, AnyView, CGSize)] = [
                ("ui-agents-module-\(tag).png", AnyView(AgentBar(viewModel: model, sessions: sessions, embedded: true).defaultAppStorage(defaults)), CGSize(width: 340, height: 700)),
                ("ui-hover-card-\(tag).png", AnyView(AgentPortraitCard(category: "nebula").background(DesignTokens.surface)), CGSize(width: 180, height: 200)),
            ]
            for (name, view, size) in views {
                let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
                let window = OffscreenTestWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host; window.orderFrontRegardless()
                try await SafeSleep.sleep(.milliseconds(300))
                window.displayIfNeeded()
                try Self.png(host, to: name)
                window.orderOut(nil); window.close()
            }
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
