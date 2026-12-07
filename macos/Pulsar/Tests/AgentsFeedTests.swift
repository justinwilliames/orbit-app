import XCTest
import SwiftUI
@testable import Pulsar

/// The Agents feed as the workspace hosts it: it scrolls, and each line names its speaker.
@MainActor
final class AgentsFeedTests: XCTestCase {
    private func mount(height: CGFloat) async throws -> (OffscreenTestWindow, NSView) {
        let vm = DashboardViewModel()
        let now = Date()
        let others = ["nova", "pulsar", "nebula"]
        var lines: [PlaybackState.SpokenLine] = []
        for i in 0..<60 {
            let when: Date = now.addingTimeInterval(Double(-i) * 3 * 3600)
            let category: String = i == 0 ? "voyager" : others[i % 3]
            let text: String = i == 0 ? "Voyager here. The sample numbers are in." : "Line \(i) about the sample work, long enough to wrap onto a second row in the feed."
            lines.append(PlaybackState.SpokenLine(id: "line-\(i)", timestamp: when, category: category, text: text, sessionRef: nil, sessionTitle: "Orchestrator", status: nil))
        }
        vm.playback.recentLines = lines
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 340, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView.frameSized(rootView: CastTranscriptModule(viewModel: vm).frame(width: 340, height: height))
        host.frame = CGRect(x: 0, y: 0, width: 340, height: height)
        window.contentView = host; window.orderBack(nil)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil }
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await SafeSleep.sleep(.milliseconds(80)) }
        return (window, host)
    }
    private func scrollViews(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews) }

    func testTheFeedTakesTheScrollAtEveryHeight() async throws {
        for height in [500.0, 800, 1200] {
            let (window, host) = try await mount(height: height)
            let feed = try XCTUnwrap(scrollViews(host).filter { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 400 }.last, "A feed longer than its frame")
            let middle = feed.convert(CGPoint(x: feed.bounds.midX, y: feed.bounds.midY), to: nil)
            let hit = try XCTUnwrap(window.contentView?.hitTest(middle))
            XCTAssertTrue(hit.isDescendant(of: feed), "Height \(height): the feed's middle belongs to \(type(of: hit)), so it cannot scroll")
            // A synthetic wheel event does not move a SwiftUI scroll view offscreen, so this checks
            // what blocked it: the view that receives the wheel is inside the feed.
            XCTAssertGreaterThan(feed.documentView?.frame.height ?? 0, feed.contentView.bounds.height)
        }
    }

    func testEachLineNamesItsSpeakerAndNothingCoversTheNewest() throws {
        let code = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CommandCentre/AgentBar.swift"), encoding: .utf8)
        let row = try XCTUnwrap(code.range(of: "ForEach(Array(viewModel.playback.recentLines.enumerated())"))
        let body = String(code[row.lowerBound...].prefix(2600))
        let speaker = try XCTUnwrap(body.range(of: "Text(DroneRegistry.speaker(for: line.category).name)"), "Each line is headed by its speaker")
        let session = try XCTUnwrap(body.range(of: "sessions.title(sessionRef: line.sessionRef"))
        XCTAssertLessThan(speaker.lowerBound, session.lowerBound, "The speaker comes before the session it spoke for")
        XCTAssertTrue(body.contains("SpokenHistory.dayLabel(line.timestamp)"))
        XCTAssertFalse(code.contains("New lines above"))
        let now = Date()
        XCTAssertEqual(SpokenHistory.dayLabel(now, now: now), "Today")
        XCTAssertEqual(SpokenHistory.dayLabel(now.addingTimeInterval(-86_400), now: now), "Yesterday")
        let older = now.addingTimeInterval(-86_400 * 4)
        XCTAssertEqual(SpokenHistory.dayLabel(older, now: now), older.formatted(date: .abbreviated, time: .omitted))
    }
    /// The map draws every session as its cast drone, in the drone's cast colour, as the popover does.
    func testTheMapDrawsEverySessionAsItsDroneInItsCastColour() throws {
        var build = LiveSession(id: "local_build", title: "Command Centre build", startedAt: Date(), lastActivityAt: Date())
        build.droneCategory = "nova"
        XCTAssertNil(build.castSeat)
        XCTAssertEqual(StackedMapView.drone(build), build.castCategory, "Not a seat, still drawn as the drone the popover shows")
        build.castSeat = "voyager"
        XCTAssertEqual(StackedMapView.drone(build), "voyager")
        let code = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LiveMap/StackedMap.swift"), encoding: .utf8)
        XCTAssertFalse(code.contains("macwindow"), "No session is drawn as a window icon")
        XCTAssertTrue(code.contains("private func ring(_ row: LiveSession) -> Color { droneColor(for: Self.drone(row)) }"), "The ring is the cast colour, whatever the state")
    }
    /// A map label names its drone once, never "Nebula · Nebula · …".
    func testTheMapLabelNamesTheDroneOnce() {
        var build = LiveSession(id: "local_build", title: "Command Centre build", startedAt: Date(), lastActivityAt: Date())
        build.droneCategory = "nova"
        // A top-level session reads as its Agents row does; the face already shows the drone.
        XCTAssertEqual(StackedMapView.label(build), "Command Centre build")
        let agent = LiveSession(id: "child", parentId: "local_build", title: "Review sample layout", droneCategory: "nebula",
            state: .thinking, status: "Checking spacing", startedAt: Date(), lastActivityAt: Date(), isRunning: true, live: true)
        XCTAssertEqual(StackedMapView.label(agent), "Nebula · Review sample layout")
        let bare = LiveSession(id: "child2", parentId: "local_build", title: "Agent", droneCategory: "sentinel",
            state: .tool, status: "", startedAt: Date(), lastActivityAt: Date(), isRunning: true, live: true)
        XCTAssertEqual(StackedMapView.label(bare), "Sentinel")
    }
}
