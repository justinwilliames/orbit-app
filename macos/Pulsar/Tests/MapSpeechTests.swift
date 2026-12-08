import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
private final class SpeechClock {
    private(set) var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var ticks: [UUID: @MainActor () -> Void] = [:]
    var scheduledCount: Int { ticks.count }
    var timeline: AnimationTimeline {
        AnimationTimeline(now: { self.now }, uptime: { self.now.timeIntervalSince1970 }, schedule: { _, tick in
            let id = UUID()
            self.ticks[id] = tick
            return { self.ticks.removeValue(forKey: id) }
        })
    }
    func advance(by seconds: TimeInterval) {
        now.addTimeInterval(seconds)
        for tick in Array(ticks.values) { tick() }
    }
}

/// The speaker's mouth, wherever that face shows. No audio is played: the envelope is synthetic.
@MainActor final class MapSpeechTests: XCTestCase {
    private func row(_ id: String, _ category: String, parent: String = "seat", start: TimeInterval = 0) -> LiveSession {
        let now = Date()
        var row = LiveSession(id: id, title: "Example work", startedAt: now.addingTimeInterval(start), lastActivityAt: now)
        row.parentId = parent; row.droneCategory = category; row.state = .tool; row.isRunning = true
        return row
    }
    func testOneFaceTalksAndItIsTheOneWhoSpoke() {
        let rows = [row("a/agent-1", "nova", parent: "a", start: -50), row("b/agent-1", "nova", parent: "b", start: -10), row("b/agent-2", "echo", parent: "b")]
        func who(_ category: String, _ ref: String?) -> String? { SpeakingFace.id(category: category, sessionRef: ref, rows: rows, isSeat: { $0.id == "seat" }) }
        XCTAssertEqual(who("nova", "b"), "b/agent-1"); XCTAssertEqual(who("nova", "a"), "a/agent-1")
        XCTAssertEqual(who("nova", nil), "a/agent-1"); XCTAssertEqual(who("nova", "gone"), "a/agent-1")
        XCTAssertEqual(SpeakingFace.id(category: "nova", sessionRef: nil, rows: rows.reversed(), isSeat: { _ in false }), "a/agent-1", "Whatever the order")
        XCTAssertNil(who("iris", "b")); XCTAssertEqual(who("pulsar", "b"), MapGeometry.pulsarID)
        XCTAssertEqual(SpeakingFace.id(category: "nova", sessionRef: "x", rows: [row("local_x/agent-1", "nova", parent: "local_x", start: -1), rows[0]], isSeat: { _ in false }), "local_x/agent-1")
    }
    func testEveryCharacterHasFiveDifferentMouths() {
        for drone in DroneRegistry.drones {
            let frames = PortraitView.loadFrames(droneName: drone.category)
            XCTAssertEqual(frames.count, 5, drone.category)
            XCTAssertEqual(Set(frames.compactMap { $0.tiffRepresentation }).count, 5, drone.category)
        }
    }
    /// The portrait itself, with no ring, shadow or movement around it to differ instead.
    func testThePortraitsOwnMouthOpensAndCloses() async throws {
        for drone in DroneRegistry.drones {
            struct Holder: View { let model: DashboardViewModel, category: String
                var body: some View {
                    PortraitView(voiceName: category, amplitude: model.lipSync.amplitude, size: 120, voiceColor: .clear, portraitManager: model.portraitManager, droneName: category, animated: model.playback.speechAnimationActive)
                } }
            let rig = rig({ AnyView(Holder(model: $0, category: drone.category)) }, CGSize(width: 120, height: 120)); defer { close(rig) }
            try await settle(rig)
            let still = try picture(rig, "portrait-\(drone.category)-silent")
            rig.model.applySSEUpdate([try event("speak", drone.category, rig.clock)]); rig.clock.advance(by: 1.2); try await settle(rig)
            XCTAssertNotEqual(still, try picture(rig, "portrait-\(drone.category)-open"), drone.category)
            rig.model.applySSEUpdate([try event("ended", drone.category, rig.clock)]); try await settle(rig)
            XCTAssertEqual(still, try picture(rig, "portrait-\(drone.category)-after"), drone.category)
        }
    }
    /// The stage and the panel put a portrait up only as its line starts: it must talk from the first word.
    func testAPortraitMountedAsTheLineStartsTalks() async throws {
        struct Holder: View { let model: DashboardViewModel
            var body: some View {
                if model.playback.speechAnimationActive {
                    PortraitView(voiceName: "nova", amplitude: model.lipSync.amplitude, size: 120, voiceColor: .clear, portraitManager: model.portraitManager, droneName: "nova", animated: true)
                } else { Color.clear.frame(width: 120, height: 120) }
            } }
        let rig = rig({ AnyView(Holder(model: $0)) }, CGSize(width: 120, height: 120)); defer { close(rig) }
        try await settle(rig)
        rig.model.applySSEUpdate([try event("speak", "nova", rig.clock)]); try await settle(rig)
        let closed = try picture(rig, "mounted-closed")
        rig.clock.advance(by: 1.2); try await settle(rig)
        XCTAssertNotEqual(closed, try picture(rig, "mounted-open"))
        rig.model.applySSEUpdate([try event("ended", "nova", rig.clock)])
    }
    private struct Rig { var window: OffscreenTestWindow; var host: NSView; var model: DashboardViewModel; var clock: SpeechClock }
    private func rig(_ content: (DashboardViewModel) -> AnyView, _ size: CGSize) -> Rig {
        _ = NSApplication.shared
        let clock = SpeechClock(), model = DashboardViewModel()
        model.lipSync = LipSyncEngine(timeline: clock.timeline)
        model.playback = PlaybackState(spokenHistoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), timeline: clock.timeline)
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host = NSHostingView(rootView: content(model)); window.contentView = host; window.orderFront(nil)
        return Rig(window: window, host: host, model: model, clock: clock)
    }
    private func event(_ type: String, _ category: String, _ clock: SpeechClock, ref: String = "seat") throws -> SSEEvent {
        let raw: [String: Any] = ["id": "line", "type": type, "voice": "fixture", "agent": category, "text": "Example line", "duration": 30,
            "session_ref": ref, "envelope": [0, 1, 0.3, 1, 1, 1], "chunk_ms": 1000, "audio_started_at": clock.now.timeIntervalSince1970]
        return .voiceActive(try JSONDecoder().decode(VoiceActiveEvent.self, from: JSONSerialization.data(withJSONObject: raw)))
    }
    private func settle(_ rig: Rig) async throws { for _ in 0..<12 { try await SafeSleep.sleep(.milliseconds(25)); rig.host.layoutSubtreeIfNeeded() } }
    private func picture(_ rig: Rig, _ name: String) throws -> Data {
        let image = try XCTUnwrap(rig.host.bitmapImageRepForCachingDisplay(in: rig.host.bounds)); rig.host.cacheDisplay(in: rig.host.bounds, to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        if let folder = ProcessInfo.processInfo.environment["PULSAR_MOUTH_SHOTS"] { try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")) }
        return try XCTUnwrap(image.tiffRepresentation)
    }
    private func close(_ rig: Rig) { rig.window.orderOut(nil); rig.window.contentView = nil; rig.window.close() }
    private func map(_ rows: [LiveSession], _ model: DashboardViewModel, _ size: CGSize) -> AnyView {
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) } })
        struct Holder: View {
            let rows: [LiveSession], model: DashboardViewModel, portraits: [String: Image], size: CGSize
            var body: some View {
                StackedMapView(rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), portraits: portraits, size: size, stale: false, isSeat: { $0.id == "seat" }, ask: { _ in },
                               voice: model, talking: SpeakingFace.id(model.playback, rows: rows, isSeat: { $0.id == "seat" })).equatable()
            }
        }
        return AnyView(Holder(rows: rows, model: model, portraits: portraits, size: size))
    }
    func testTheMouthMovesOnTheMapForAllTenAndStopsWithTheLine() async throws {
        let size = CGSize(width: 760, height: 600), nine = WorkerCasting.generalists
        let rows = nine.enumerated().map { row("seat/agent-\($0.offset)", $0.element, start: Double($0.offset)) }
        let rig = rig({ map(rows, $0, size) }, CGSize(width: 760, height: 634)); defer { close(rig) }
        try await settle(rig)
        let still = try picture(rig, "map-silent")
        XCTAssertEqual(rig.clock.scheduledCount, 0, "Silent: no timer")
        for category in nine + ["pulsar"] {
            rig.model.applySSEUpdate([try event("speak", category, rig.clock)]); try await settle(rig)
            let closed = try picture(rig, "map-\(category)-closed")
            rig.clock.advance(by: 1.2); try await settle(rig)
            let open = try picture(rig, "map-\(category)-open")
            rig.clock.advance(by: 1); try await settle(rig)
            let part = try picture(rig, "map-\(category)-part")
            XCTAssertNotEqual(closed, open, category); XCTAssertNotEqual(open, part, category)
            rig.model.applySSEUpdate([try event("ended", category, rig.clock)]); try await settle(rig)
            XCTAssertEqual(rig.clock.scheduledCount, 0, "After \(category): no timer")
            XCTAssertFalse(rig.model.lipSync.isActive)
        }
        XCTAssertEqual(try picture(rig, "map-after"), still)
    }
    func testOnlyOneOfTwoSharedFacesMoves() async throws {
        let size = CGSize(width: 760, height: 600), rows = [row("seat/agent-1", "nova", start: -2), row("seat/agent-2", "nova", start: -1)]
        let rig = rig({ map(rows, $0, size) }, CGSize(width: 760, height: 634)); defer { close(rig) }
        try await settle(rig)
        func half(_ left: Bool) throws -> Data {
            let image = try XCTUnwrap(rig.host.bitmapImageRepForCachingDisplay(in: rig.host.bounds)); rig.host.cacheDisplay(in: rig.host.bounds, to: image)
            // 90 points either side of the middle, in this display's pixels.
            let cg = try XCTUnwrap(image.cgImage), w = cg.width / 2, gap = 90 * cg.width / Int(rig.host.bounds.width)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(cg.cropping(to: CGRect(x: left ? 0 : w + gap, y: 0, width: w - gap, height: cg.height)))).tiffRepresentation)
        }
        let left = try half(true), right = try half(false)
        rig.model.applySSEUpdate([try event("speak", "nova", rig.clock)]); rig.clock.advance(by: 1.2); try await settle(rig)
        XCTAssertEqual([try half(true) != left, try half(false) != right].filter { $0 }.count, 1)
        rig.model.applySSEUpdate([try event("ended", "nova", rig.clock)])
    }
    func testTheMouthMovesInThePanelRowsAndOnTheStage() async throws {
        let rows = WorkerCasting.generalists.enumerated().map { index, category -> LiveSession in var value = row("seat/agent-\(index)", category, start: Double(index)); value.live = true; return value }
        let store = LiveSessionStore(snapshot: .init(sessions: rows))
        for category in WorkerCasting.generalists + ["pulsar"] {
            for (name, content) in [("stage", { (model: DashboardViewModel) in AnyView(CastStageView(viewModel: model).frame(width: 400)) }),
                                    ("row", { (model: DashboardViewModel) in AnyView(AgentRowFace(viewModel: model, row: rows.first { $0.castCategory == category } ?? rows[0], category: category, size: 48, visible: true, sessions: store)) })] {
                if name == "row", category == "pulsar" { continue }
                let rig = rig(content, CGSize(width: 400, height: 240))
                try await settle(rig)
                let silent = rig.clock.scheduledCount
                rig.model.applySSEUpdate([try event("speak", category, rig.clock)]); try await settle(rig)
                let closed = try picture(rig, "\(name)-\(category)-closed")
                rig.clock.advance(by: 1.2); try await settle(rig)
                XCTAssertNotEqual(closed, try picture(rig, "\(name)-\(category)-open"), "\(name) \(category)")
                XCTAssertGreaterThan(MouthFrames(amplitude: rig.model.lipSync.amplitude).lower, 2)
                rig.model.applySSEUpdate([try event("ended", category, rig.clock)]); try await settle(rig)
                XCTAssertEqual(silent, 0); XCTAssertEqual(rig.clock.scheduledCount, 0)
                close(rig)
            }
        }
    }
    func testCostOfSpeaking() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_MAP_ALL_COST"] != nil else { throw XCTSkip("Set PULSAR_MAP_ALL_COST") }
        func cpu() -> Double { var u = rusage(); getrusage(RUSAGE_SELF, &u); return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6 }
        let size = CGSize(width: 760, height: 600), rows = WorkerCasting.generalists.enumerated().map { row("seat/agent-\($0.offset)", $0.element) }
        let rig = rig({ map(rows, $0, size) }, CGSize(width: 760, height: 634)); defer { close(rig) }
        try await settle(rig); try await SafeSleep.sleep(.seconds(2))
        func percent() async throws -> Double { let a = cpu(); try await SafeSleep.sleep(.seconds(4)); return (cpu() - a) / 4 * 100 }
        let before = try await percent()
        rig.model.lipSync = LipSyncEngine()
        rig.model.playback.isPlaying = true; rig.model.playback.audibleCategory = "nova"
        rig.model.lipSync.start(voiceName: "fixture", envelope: (0..<400).map { Float($0 % 7) / 7 })
        let during = try await percent()
        rig.model.lipSync.stop(); rig.model.playback.isPlaying = false; rig.model.playback.audibleCategory = nil
        try await SafeSleep.sleep(.seconds(1))
        let after = try await percent()
        print("MOUTH_COST before=\(before) speaking=\(during) after=\(after)")
    }
}
