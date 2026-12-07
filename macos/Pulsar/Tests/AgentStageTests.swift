import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// 4 Dec: in the Agents panel only the agent whose voice is playing has a head.
@MainActor
final class AgentStageTests: XCTestCase {
    private func line(_ id: String, _ type: String, _ agent: String, duration: Double = 30) throws -> SSEEvent {
        let raw: [String: Any] = ["id": id, "type": type, "voice": "fixture", "agent": agent, "text": "Example line", "duration": duration,
            "session_ref": "seat", "envelope": [0, 1, 0.3, 1], "chunk_ms": 500, "audio_started_at": Date().timeIntervalSince1970]
        return .voiceActive(try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw)))
    }
    private func mount(_ size: CGSize = CGSize(width: 300, height: 400), panel: Bool = false) -> (DashboardViewModel, NSView, OffscreenTestWindow) {
        _ = NSApplication.shared
        // Port 9 has no listener: the queue poll fails, as it does with no daemon. A live
        // Pulsar on 7865 that is paused must not pause this fixture (it did, 7 Dec).
        let model = DashboardViewModel(api: DaemonAPI(port: 9))
        model.playback = PlaybackState(spokenHistoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        model.playback.recentLines = (0..<6).map { .init(id: "old-\($0)", timestamp: Date().addingTimeInterval(Double(-$0) * 600), category: "nova", text: "Earlier sample line.") }
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host: NSView = panel ? NSHostingView(rootView: CastTranscriptModule(viewModel: model).environment(\.webPanelVisible, true))
            : NSHostingView(rootView: VStack(spacing: 0) { CastStageView(viewModel: model); Color.clear.frame(height: 1).accessibilityIdentifier("below"); Spacer(minLength: 0) })
        window.contentView = host; window.orderFront(nil)
        return (model, host, window)
    }
    private func settle(_ host: NSView, _ ticks: Int = 30) async throws { for _ in 0..<ticks { try await SafeSleep.sleep(.milliseconds(20)); host.layoutSubtreeIfNeeded() } }
    private func heads(_ host: NSView) -> [String] {
        var found: [String] = []
        func visit(_ object: AnyObject, _ depth: Int) {
            guard depth < 40 else { return }
            if let id = object.accessibilityIdentifier?(), id.hasPrefix("cast-head-") { found.append(String(id.dropFirst(10))) }
            for child in object.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth + 1) }
        }
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"), before = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced); defer { NSApp.accessibilitySetValue(before, forAttribute: enhanced) }
        visit(host, 0)
        return Array(Set(found)).sorted()
    }
    private func height(_ host: NSView) -> CGFloat { host.fittingSize.height }

    func testSilentLeavesNothingAtAll() async throws {
        let (_, host, window) = mount(); defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host)
        XCTAssertEqual(heads(host), [])
        XCTAssertLessThanOrEqual(height(host), 2, "no placeholder, ring or gap")
        XCTAssertFalse(UISnapshotHarness.visibleText(in: window).lowercased().contains("speaking"))
    }
    func testOnlyTheSpeakerHasAHeadAndItGoesWithTheAudio() async throws {
        let (model, host, window) = mount(); defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host, 8)
        model.applySSEUpdate([try line("a", "speak", "nova")]); try await settle(host)
        XCTAssertEqual(heads(host), ["nova"]); XCTAssertGreaterThan(height(host), 120)
        model.applySSEUpdate([try line("a", "ended", "nova")]); try await settle(host)
        XCTAssertEqual(heads(host), []); XCTAssertLessThanOrEqual(height(host), 2)
    }
    func testTwoInARowAreNeverTwoHeads() async throws {
        let (model, host, window) = mount(); defer { window.orderOut(nil); window.contentView = nil }
        for (index, agent) in ["nova", "iris", "pulsar", "echo"].enumerated() {
            if index > 0 { model.applySSEUpdate([try line("l\(index - 1)", "ended", "x")]) }
            model.applySSEUpdate([try line("l\(index)", "speak", agent)])
            for _ in 0..<14 { try await settle(host, 1); XCTAssertLessThanOrEqual(heads(host).count, 1, agent) }
            try await settle(host, 10)
            XCTAssertEqual(heads(host), [agent])
        }
    }
    func testEveryWayOfStoppingClearsTheHead() async throws {
        let (model, host, window) = mount(); defer { window.orderOut(nil); window.contentView = nil }
        func start(_ id: String, _ duration: Double = 30) async throws { model.applySSEUpdate([try line(id, "speak", "nova", duration: duration)]); try await settle(host, 20); XCTAssertEqual(heads(host), ["nova"], id) }
        try await start("skip"); model.applySSEUpdate([try line("skip", "ended", "nova")]); try await settle(host); XCTAssertEqual(heads(host), [])
        try await start("idle"); model.applySSEUpdate([try line("idle", "idle", "nova")]); try await settle(host); XCTAssertEqual(heads(host), [])
        try await start("pause"); model.playback.globalPaused = true; try await settle(host); XCTAssertEqual(heads(host), []); model.playback.globalPaused = false
        model.applySSEUpdate([try line("pause", "ended", "nova")]); try await settle(host)
        try await start("lost", 1); try await settle(host, 230)
        XCTAssertEqual(heads(host), [], "a line whose end was never reported")
        // Interrupted on the way out: the next speaker still appears.
        try await start("last"); model.applySSEUpdate([try line("last", "ended", "nova"), try line("again", "speak", "iris")]); try await settle(host); XCTAssertEqual(heads(host), ["iris"])
    }
    func testPictures() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PULSAR_STAGE_SHOTS"] else { throw XCTSkip("opt-in") }
        let (model, host, window) = mount(CGSize(width: 320, height: 700), panel: true); defer { window.orderOut(nil); window.contentView = nil }
        for name in ["silent", "speaking", "after"] {
            if name == "speaking" { model.applySSEUpdate([try line("p", "speak", "iris")]) }
            if name == "after" { model.applySSEUpdate([try line("p", "ended", "iris")]) }
            try await settle(host, 45)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("stage-\(name).png"))
        }
    }
}
