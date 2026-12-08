import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Justin, 8 Dec 2026: the Pulsar (claude.ai) module has no page-loaded or status strip at
/// the top. The web view fills the module; Reload lives in the module bar and a failed load
/// shows inside the web area.
@MainActor
final class PulsarModuleFillTests: XCTestCase {
    private func panelSource() throws -> String {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: package.appendingPathComponent("Sources/CommandCentre/ChiefOfStaffPanel.swift"), encoding: .utf8)
    }

    func testPulsarModuleHasNoStatusStrip() throws {
        let body = try XCTUnwrap(panelSource().components(separatedBy: "struct ChiefOfStaffPanel: View").last)
        for strip in ["PaneHealthBanner", "LiveFreshness", "lastSuccessfulLoad"] {
            XCTAssertFalse(body.contains(strip), "\(strip) in the Pulsar module")
        }
    }

    func testReloadAndFailureHandlingStay() throws {
        let body = try XCTUnwrap(panelSource().components(separatedBy: "struct ChiefOfStaffPanel: View").last)
        XCTAssertTrue(body.contains("WebModuleOverlay.claudeState(failed: model.needsReconnect) == .failed"),
                      "a failed load still shows inside the web area")
        XCTAssertTrue(body.contains("ErrorState("), "the error state keeps its Retry")
        XCTAssertTrue(body.contains("model.retryLoad()"))
        XCTAssertTrue(WebModuleReload.isWebModule(.chat, nativeChat: false), "the module bar's Reload covers claude.ai")
        XCTAssertEqual(WebModuleOverlay.claudeState(failed: false), .none)
    }

    /// The claude.ai web view's page zoom follows the Interface size setting, live.
    func testPageZoomFollowsInterfaceSize() async throws {
        let name = "PulsarTests.pulsarPageZoom." + UUID().uuidString
        let defaults = try XCTUnwrap(TestDefaults.suite(name))
        defer { defaults.removePersistentDomain(forName: name) }
        let scale = InterfaceScaleStore(defaults: defaults)
        scale.scale = 0.85
        let model = ChiefOfStaffWebModel(voicePage: VoiceComposerPage(url: { nil }, isLoading: { false }, generation: { 0 },
                                                                      evaluate: { _ in nil }, focus: {}),
                                         sessionURL: URL(string: "about:blank")!, coordinator: ComposerCoordinator(),
                                         store: .nonPersistent(), interfaceScale: scale)
        model.retryLoad() // no web view yet: creates it on the next turn
        let deadline = Date().addingTimeInterval(10)
        while model.webView == nil, Date() < deadline { try await SafeSleep.sleep(.milliseconds(50)) }
        let webView = try XCTUnwrap(model.webView)
        defer { webView.stopLoading() }
        XCTAssertEqual(webView.pageZoom, 0.85, accuracy: 0.001, "a new web view starts at the current size")
        scale.scale = 1.10
        XCTAssertEqual(webView.pageZoom, 1.10, accuracy: 0.001, "a size change applies without a reload")
        scale.reset()
        XCTAssertEqual(webView.pageZoom, 1.0, accuracy: 0.001)
        XCTAssertEqual(ChiefOfStaffWebModel.pageZoom(for: 5), 1.10, accuracy: 0.001, "out-of-range values clamp")
    }

    /// Renders the module offscreen. Needs PULSAR_UI_SNAPSHOTS=1 so the panel never opens a
    /// live claude.ai web view; the web area is the module's own surface in that mode.
    /// PULSAR_MODULE_SHOT=<file.png> also writes the render.
    func testTopOfModuleIsTheWebArea() throws {
        guard UISnapshotMode.enabled else { throw XCTSkip("Set PULSAR_UI_SNAPSHOTS=1 for the offscreen render.") }
        _ = NSApplication.shared
        let model = ChiefOfStaffWebModel(voicePage: VoiceComposerPage(url: { nil }, isLoading: { false }, generation: { 0 },
                                                                      evaluate: { _ in nil }, focus: {}),
                                         sessionURL: URL(string: "about:blank")!, coordinator: ComposerCoordinator(),
                                         store: .nonPersistent())
        model.signedIn = false
        model.lastSuccessfulLoad = Date()
        let size = NSSize(width: 480, height: 560)
        let host = NSHostingView(rootView: ChiefOfStaffPanel(model: model).frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = OffscreenTestWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.pinnedBackingScale = 2
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let path = ProcessInfo.processInfo.environment["PULSAR_MODULE_SHOT"] {
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        // The top 40 points match the web area below them: no strip, no text.
        let reference = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2))
        var differing = 0
        let topRows = Int(40 * CGFloat(rep.pixelsHigh) / size.height)
        for y in stride(from: 0, to: topRows, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let colour = rep.colorAt(x: x, y: y) else { continue }
                let delta = abs(colour.redComponent - reference.redComponent) + abs(colour.greenComponent - reference.greenComponent)
                    + abs(colour.blueComponent - reference.blueComponent)
                if delta > 0.02 { differing += 1 }
            }
        }
        XCTAssertEqual(differing, 0, "something is drawn across the top of the module")
    }
}
