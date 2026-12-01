import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Pulsar

@MainActor
final class LiveUpdatePerformanceTests: XCTestCase {
    private struct SessionStatus: View {
        @WindowObservedObject var sessions: LiveSessionStore
        var body: some View { Text(sessions.snapshot.sessions.first?.status ?? "Initial status") }
    }

    func testHiddenObservationCoalescesWithoutDroppingLiveSourceUpdates() async throws {
        let store = LiveSessionStore(), observation = WindowObservation(store)
        var changes = 0
        let subscription = observation.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        let visibility = ModuleVisibility()
        observation.observe(store, active: true, visibility: visibility)
        visibility.setPresentationVisible(false) // Native occlusion arrives before SwiftUI can lay out.
        let now = Date()
        for index in 0..<20 {
            store.apply(LiveSessionsSnapshot(sessions: [LiveSession(id: "fixture", title: "Fixture",
                status: "Update \(index)", startedAt: now, lastActivityAt: now)]), now: now)
        }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(store.snapshot.sessions.first?.status, "Update 19")
        visibility.setPresentationVisible(true)
        try await SafeSleep.sleep(.milliseconds(20))
        XCTAssertEqual(changes, 1, "Reopening renders the current source once")
        store.apply(LiveSessionsSnapshot(), now: now)
        XCTAssertEqual(changes, 2)
    }

    func testDuplicateSessionAndMissionSnapshotsDoNotPublish() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var value = LiveSessionsSnapshot(sessions: [LiveSession(id: "fixture", title: "Fixture", state: .tool,
            startedAt: now, lastActivityAt: now, isRunning: true, live: true)])
        let sessions = LiveSessionStore()
        sessions.apply(value, now: now)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let map = AgentMapStore(clearedURL: directory.appendingPathComponent("cleared.json"), markDoneURL: directory.appendingPathComponent("done.json"))
        map.applyMissionSource(MissionBoard(), live: value, now: now)
        var sessionChanges = 0, mapChanges = 0
        let a = sessions.objectWillChange.sink { sessionChanges += 1 }
        let b = map.objectWillChange.sink { mapChanges += 1 }
        defer { a.cancel(); b.cancel() }
        for tick in 1...20 {
            value.eventObservedAt = now.addingTimeInterval(Double(tick))
            sessions.apply(value, now: now.addingTimeInterval(Double(tick)))
            map.applyMissionSource(MissionBoard(), live: value, now: now)
        }
        XCTAssertEqual(sessionChanges, 0, "Transport latency stamps must not invalidate presentation")
        XCTAssertEqual(mapChanges, 0, "Reconciliation of identical inputs must not publish")
        value.sessions[0].status = "A real status change"
        sessions.apply(value, now: now)
        XCTAssertEqual(sessionChanges, 1)
        XCTAssertEqual(sessions.snapshot.sessions[0].status, "A real status change")
        sessions.apply(value, now: now.addingTimeInterval(61))
        XCTAssertEqual(sessionChanges, 2, "Freshness changes once at the minute boundary")
        value.castWork = [.init(category: "nova", sessionID: "fixture", sentence: "A recent completed step", timestamp: now)]
        sessions.apply(value, now: now.addingTimeInterval(61))
        XCTAssertEqual(sessionChanges, 3, "A new cast fact must reach tap-to-talk even with unchanged session rows")
        sessions.apply(value, now: now.addingTimeInterval(61))
        XCTAssertEqual(sessionChanges, 3, "Repeated cast facts must remain equality-gated")
    }

    func testSSEBatchesSnapshotsAndPreservesSpeechAndHistoryOrder() async throws {
        var deliveries: [(Date, [SSEEvent])] = []
        let client = SSEClient(url: URL(string: "http://127.0.0.1:1/events")!) { events, _ in
            XCTAssertTrue(Thread.isMainThread)
            deliveries.append((Date(), events))
        }
        defer { client.disconnect() }
        func packet(_ name: String, _ json: String) -> Data { Data("event: \(name)\ndata: \(json)\n\n".utf8) }
        for tick in 0..<50 {
            client.receive(packet("drones_in_flight", "{\"drones\":{\"fixture\":\"nova-\(tick)\"}}"))
        }
        // Framing must retain a UTF-8 scalar split across network chunks.
        let speech = packet("voice_active", "{\"id\":\"speech-1\",\"type\":\"speak\",\"text\":\"Café\"}")
        let split = try XCTUnwrap(speech.firstIndex(of: 0xc3)) + 1
        client.receive(Data(speech[..<split])); client.receive(Data(speech[split...]))
        client.receive(packet("voice_active", "{\"id\":\"speech-1\",\"type\":\"idle\"}"))
        client.receive(packet("history_update", "{\"id\":\"speech-1\",\"voice\":\"fixture\",\"text\":\"Café\",\"timestamp\":1}"))
        client.receive(packet("state", "malformed"))
        try await SafeSleep.sleep(.milliseconds(400))
        XCTAssertEqual(deliveries.count, 1)
        let events = try XCTUnwrap(deliveries.first).1
        XCTAssertEqual(events.count, 4)
        guard case .drones(let drones) = events[0], case .voiceActive(let speak) = events[1],
              case .voiceActive(let idle) = events[2], case .history(let history, _) = events[3] else {
            return XCTFail("Snapshots coalesce; lossless events preserve their order")
        }
        XCTAssertEqual(drones, ["fixture": "nova-49"])
        XCTAssertEqual(speak.text, "Café"); XCTAssertEqual(speak.type, "speak")
        XCTAssertEqual(idle.type, "idle"); XCTAssertEqual(history.id, "speech-1")
        client.receive(packet("drones_in_flight", "{\"drones\":{}}"))
        try await SafeSleep.sleep(.milliseconds(400))
        XCTAssertEqual(deliveries.count, 2)
        if deliveries.count == 2 { XCTAssertGreaterThanOrEqual(deliveries[1].0.timeIntervalSince(deliveries[0].0), 0.25) }
    }

    func testRepeatedDronePayloadDoesNotRefreshMap() throws {
        let vm = DashboardViewModel()
        var refreshes = 0
        vm.onDronesChanged = { refreshes += 1 }
        for _ in 0..<30 { vm.applySSEUpdate([.drones([:])]) }
        XCTAssertEqual(refreshes, 0)
        vm.applySSEUpdate([.drones(["fixture": "nova"])])
        vm.applySSEUpdate([.drones(["fixture": "nova"])])
        XCTAssertEqual(refreshes, 1)
        vm.applySSEUpdate([.drones([:])])
        XCTAssertEqual(refreshes, 2)
    }

    func testOcclusionHidesContentAndReopenRetainsHosts() async throws {
        _ = NSApplication.shared
        let name = "Pulsar.WindowVisibility.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let sessions = LiveSessionStore()
        let workspace = ModuleWorkspaceView(store: store) { _, _ in
            NSHostingView.frameSized(rootView: SessionStatus(sessions: sessions))
        }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        window.contentView = workspace; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await SafeSleep.sleep(.milliseconds(100))
        workspace.layoutSubtreeIfNeeded()
        let hosts = workspace.modules.mapValues { ObjectIdentifier($0.content) }
        let chat = try XCTUnwrap(workspace.modules[.chat])
        XCTAssertFalse(chat.content.isHidden)
        window.simulatedOcclusion = []
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertTrue(chat.content.isHidden)
        XCTAssertTrue(chat.visibility.visible, "Window occlusion never rewrites the module layout")
        let now = Date()
        sessions.apply(LiveSessionsSnapshot(sessions: [LiveSession(id: "fixture", title: "Fixture",
            status: "Hidden update received", startedAt: now, lastActivityAt: now)]))
        window.simulatedOcclusion = .visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        try await SafeSleep.sleep(.milliseconds(100))
        workspace.layoutSubtreeIfNeeded()
        XCTAssertTrue(UISnapshotHarness.visibleText(in: window).contains("hidden update received"))
        XCTAssertFalse(chat.content.isHidden)
        XCTAssertEqual(workspace.modules.mapValues { ObjectIdentifier($0.content) }, hosts)
        XCTAssertFalse(window.isOnAnyScreen)
    }

    func testMinuteAndFiniteActivitySchedulesStopWithoutPolling() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let minutes = Array(VisibilityTimelineSchedule(active: true, interval: 60).entries(from: now, mode: .normal).prefix(3))
        XCTAssertEqual(minutes.map { $0.timeIntervalSince(now) }, [0, 60, 120])
        let expiry = now.addingTimeInterval(0.2)
        let frames = Array(VisibilityTimelineSchedule(active: true, interval: 1.0 / 12, until: expiry).entries(from: now, mode: .normal))
        XCTAssertEqual(frames.last, expiry)
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(Array(VisibilityTimelineSchedule(active: false, interval: 1.0 / 12).entries(from: now, mode: .normal)), [now])
    }
}
