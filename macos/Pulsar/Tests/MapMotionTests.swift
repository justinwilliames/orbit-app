import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// What happened between two readings, and how it is drawn.
@MainActor
final class MapMotionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let pulsar = MapGeometry.pulsarID

    // MARK: Events

    private func row(_ id: String, parent: String? = nil, started: TimeInterval = -1000, state: LiveSession.State = .thinking, status: String = "Thinking") -> LiveSession {
        var row = LiveSession(id: id, title: id, startedAt: t0.addingTimeInterval(started), lastActivityAt: t0)
        row.parentId = parent; row.state = state; row.status = status
        return row
    }
    private func geometry(_ pairs: [(String, String)]) -> MapGeometry {
        var map = MapGeometry(size: CGSize(width: 600, height: 400))
        map.nodes.append(.init(id: pulsar, parent: nil, kind: .pulsar, centre: CGPoint(x: 300, y: 40), radius: 26, frame: CGRect(x: 270, y: 10, width: 60, height: 60)))
        for (index, pair) in pairs.enumerated() {
            let from = map.nodes.first { $0.id == pair.0 }!.centre
            let at = CGPoint(x: 30 + CGFloat(index % 12) * 48, y: from.y + 90)
            map.nodes.append(.init(id: pair.1, parent: pair.0, kind: pair.0 == pulsar ? .job : .agent, centre: at, radius: 14, frame: CGRect(x: at.x - 20, y: at.y - 20, width: 40, height: 40)))
            let path = CGMutablePath(); path.move(to: from)
            path.addQuadCurve(to: at, control: CGPoint(x: at.x, y: from.y))
            map.edges.append(.init(id: MapGeometry.edgeID(pair.0, pair.1), from: pair.0, to: pair.1, path: path))
        }
        return map
    }
    private func hop(_ id: String, _ kind: RoutingHop.Kind, _ party: String?, at: TimeInterval) -> RoutingHop {
        RoutingHop(id: id, timestamp: t0.addingTimeInterval(at), kind: kind, partyID: party, summary: "")
    }
    private let agent = "job/agent-1"
    private var small: MapGeometry { geometry([(pulsar, "job"), ("job", "job/agent-1")]) }

    func testNothingOnFirstLoad() {
        var events = MapEvents()
        let rows = [row("job"), row(agent, parent: "job", started: -1), row("gone", state: .ended, status: "Done")]
        XCTAssertEqual(events.reduce(rows: rows, hops: [hop("a", .out, "job", at: -1)], geometry: small, now: t0), [])
        // Each reader has its own first load.
        var late = MapEvents()
        XCTAssertEqual(late.reduce(rows: nil, hops: nil, geometry: small, now: t0), [])
        XCTAssertEqual(late.reduce(rows: rows, hops: nil, geometry: small, now: t0.addingTimeInterval(3)), [])
        XCTAssertEqual(late.reduce(rows: rows, hops: [hop("a", .out, "job", at: 1)], geometry: small, now: t0.addingTimeInterval(6)), [])
    }

    func testAgentStarted() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: geometry([(pulsar, "job")]), now: t0)
        let rows = [row("job"), row(agent, parent: "job", started: 1)]
        let got = events.reduce(rows: rows, hops: [], geometry: small, now: t0.addingTimeInterval(3))
        XCTAssertEqual(got, [MapEvent(id: "start:" + agent, edge: "job>" + agent, kind: .started, at: t0.addingTimeInterval(1))])
        XCTAssertEqual(events.reduce(rows: rows, hops: [], geometry: small, now: t0.addingTimeInterval(6)), [])
        // Gone for one reading and back is the same agent.
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0.addingTimeInterval(9))
        XCTAssertEqual(events.reduce(rows: rows, hops: [], geometry: small, now: t0.addingTimeInterval(12)), [])
    }

    func testOldRowComingIntoViewIsNotAStart() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        XCTAssertEqual(events.reduce(rows: [row("job"), row(agent, parent: "job", started: -5)], hops: [], geometry: small, now: t0.addingTimeInterval(3)), [])
    }

    func testJobStartNeedsEvidenceOfWhoStartedIt() {
        let map = geometry([(pulsar, "job"), (pulsar, "spawned")])
        var events = MapEvents()
        _ = events.reduce(rows: [], hops: [], geometry: map, seats: ["seat"], now: t0)
        // The user's own new session: no line from Pulsar lights up.
        XCTAssertEqual(events.reduce(rows: [row("job", started: 1)], hops: [], geometry: map, seats: ["seat"], now: t0.addingTimeInterval(3)), [])
        let rows = [row("job", started: 1), row("spawned", parent: "seat", started: 4)]
        let got = events.reduce(rows: rows, hops: [hop("s", .start, "spawned", at: 4)], geometry: map, seats: ["seat"], now: t0.addingTimeInterval(6))
        XCTAssertEqual(got.map(\.kind), [.started], "The hop and the row are one start")
        XCTAssertEqual(got.map(\.edge), [pulsar + ">spawned"])
    }

    func testMessagesDownAndUpOnceEach() {
        var events = MapEvents()
        let old = hop("old", .out, "job", at: -2)
        _ = events.reduce(rows: [row("job")], hops: [old], geometry: small, now: t0)
        let hops = [old, hop("down", .out, "job", at: 1), hop("up", .incoming, "job", at: 2)]
        let got = events.reduce(rows: [row("job")], hops: hops, geometry: small, now: t0.addingTimeInterval(3))
        XCTAssertEqual(got.map(\.id), ["hop:down", "hop:up"])
        XCTAssertEqual(got.map(\.kind), [.brief, .result])
        XCTAssertEqual(Set(got.map(\.edge)), [pulsar + ">job"])
        XCTAssertEqual(events.reduce(rows: [row("job")], hops: hops, geometry: small, now: t0.addingTimeInterval(6)), [])
        // Dropping out of the list for a while does not make it new.
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0.addingTimeInterval(9))
        XCTAssertEqual(events.reduce(rows: [row("job")], hops: hops, geometry: small, now: t0.addingTimeInterval(12)), [])
    }

    func testAgentHandsBackAndFinishesEvenWhenItLeavesTheMapAtOnce() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job"), row(agent, parent: "job")], hops: [], geometry: small, now: t0)
        let ended = [row("job"), row(agent, parent: "job", state: .ended, status: "Done")]
        let without = geometry([(pulsar, "job")])
        let got = events.reduce(rows: ended, hops: [], geometry: without, now: t0.addingTimeInterval(3))
        XCTAssertEqual(got.map(\.kind), [.result, .finished])
        XCTAssertEqual(Set(got.map(\.edge)), ["job>" + agent])
        XCTAssertEqual(events.reduce(rows: ended, hops: [], geometry: without, now: t0.addingTimeInterval(6)), [])
    }

    func testStoppedAgentsAndCodexFinishWithoutAResult() {
        var codex = row("codex-1", parent: "job"); codex.externalWorker = true
        let map = geometry([(pulsar, "job"), ("job", agent), ("job", "codex-1")])
        var events = MapEvents()
        _ = events.reduce(rows: [row("job"), row(agent, parent: "job"), codex], hops: [], geometry: map, now: t0)
        codex.state = .ended; codex.status = "Done"
        let got = events.reduce(rows: [row("job"), row(agent, parent: "job", state: .ended, status: "Stopped"), codex], hops: [], geometry: map, now: t0.addingTimeInterval(3))
        XCTAssertEqual(got.map(\.kind), [.finished, .finished])
    }

    func testJobTurnEndIsNotFinishedButExitIs() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        var job = row("job", state: .ended, status: "Done")
        XCTAssertEqual(events.reduce(rows: [job], hops: [], geometry: small, now: t0.addingTimeInterval(3)), [])
        job.recoveryEvidence = SessionRecoveryEvidence(); job.recoveryEvidence?.exited = true
        XCTAssertEqual(events.reduce(rows: [job], hops: [], geometry: small, now: t0.addingTimeInterval(6)).map(\.kind), [.finished])
    }

    func testAgentRunAgainStartsAgain() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job"), row(agent, parent: "job", state: .ended, status: "Done")], hops: [], geometry: small, now: t0)
        let got = events.reduce(rows: [row("job"), row(agent, parent: "job", started: 2)], hops: [], geometry: small, now: t0.addingTimeInterval(3))
        XCTAssertEqual(got.map(\.kind), [.started])
    }

    func testNothingAfterAReset() {
        let rows = [row("job"), row(agent, parent: "job", started: 115, state: .thinking)]
        let hops = [hop("late", .incoming, "job", at: 118)]
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        events.reset()
        XCTAssertEqual(events.reduce(rows: rows, hops: hops, geometry: small, now: t0.addingTimeInterval(120)), [])
        XCTAssertEqual(events.reduce(rows: rows, hops: hops, geometry: small, now: t0.addingTimeInterval(123)), [])
    }

    /// The reader speaks only when something changes, so an hour of silence is an hour of no news.
    func testARealStartAfterALongQuietStillPlays() {
        let quiet: TimeInterval = 3600
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        let fresh = [row("job"), row(agent, parent: "job", started: quiet - 2)]
        XCTAssertEqual(events.reduce(rows: fresh, hops: [hop("up", .incoming, "job", at: quiet - 1)], geometry: small, now: t0.addingTimeInterval(quiet)).map(\.id),
            ["hop:up", "start:" + agent])
        // And the hand-back after another, from an agent that leaves the map with it.
        let done = [row("job"), row(agent, parent: "job", started: quiet - 2, state: .ended, status: "Done")]
        XCTAssertEqual(events.reduce(rows: done, hops: [], geometry: geometry([(pulsar, "job")]), now: t0.addingTimeInterval(2 * quiet)).map(\.kind), [.result, .finished])
    }
    func testOldStartsReadLateAfterAQuietAreHistory() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        let rows = [row("job"), row(agent, parent: "job", started: 1000)]
        XCTAssertEqual(events.reduce(rows: rows, hops: [hop("old", .out, "job", at: 1000)], geometry: small, now: t0.addingTimeInterval(3600)), [])
    }

    func testUnknownEdgesAreDropped() {
        var events = MapEvents()
        _ = events.reduce(rows: [row("job")], hops: [], geometry: small, now: t0)
        let hops = [hop("x", .out, "stranger", at: 1), hop("y", .out, nil, at: 1), hop("z", .incoming, agent, at: 1)]
        XCTAssertEqual(events.reduce(rows: [row("job"), row("other/agent-9", parent: "other", started: 1)], hops: hops, geometry: small, now: t0.addingTimeInterval(3)), [])
        let late = geometry([(pulsar, "job"), (pulsar, "stranger")])
        XCTAssertEqual(events.reduce(rows: [row("job")], hops: hops, geometry: late, now: t0.addingTimeInterval(6)), [], "Not played late")
    }

    // MARK: Motion

    private func surface() -> (MapMotionSurface, OffscreenTestWindow) {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        let view = MapMotionSurface(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView = view
        window.orderBack(nil)
        return (view, window)
    }
    private func event(_ id: String, _ edge: String, _ kind: MapEvent.Kind) -> MapEvent { MapEvent(id: id, edge: edge, kind: kind, at: Date()) }
    private func draw(_ view: MapMotionSurface, _ map: MapGeometry, _ events: [MapEvent] = [], viewport: MapViewport = .init(), speaker: String? = nil, visible: Bool = true, reduce: Bool = false) {
        view.update(geometry: map, viewport: viewport, events: events, speaker: speaker, visible: visible, reduceMotion: reduce)
    }
    private func spin(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
    private func spin(upTo seconds: TimeInterval, until done: () -> Bool) -> TimeInterval {
        let start = Date()
        while !done(), Date().timeIntervalSince(start) < seconds { spin(0.02) }
        return Date().timeIntervalSince(start)
    }

    func testPulseGoesOutTealComesBackOrangeAndPlaysOnce() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        let map = small, edge = map.edges[0].id
        draw(view, map)
        let out = event("a", edge, .brief)
        draw(view, map, [out])
        XCTAssertEqual(view.tint(onEdge: edge), view.colour(.done))
        XCTAssertEqual(view.start(onEdge: edge), map.nodes[0].centre)
        XCTAssertEqual(view.end(onEdge: edge), map.nodes[1].centre)
        let back = event("b", map.edges[1].id, .result)
        draw(view, map, [out, back])
        XCTAssertEqual(view.tint(onEdge: back.edge), view.colour(.waiting))
        XCTAssertEqual(view.start(onEdge: back.edge), map.nodes[2].centre)
        draw(view, map, [out, back])
        XCTAssertEqual(view.pulsesStarted, 2)
        XCTAssertNil(view.hitTest(NSPoint(x: 300, y: 40)))
    }

    /// Justin, 8 Dec 2026: every message between agents animates. One message, one pulse, landing
    /// on the receiver: down to a child, up to its lead.
    func testOneMessageIsOnePulseTowardsItsReceiver() {
        for (kind, receiver) in [(MapEvent.Kind.brief, agent), (.result, "job")] {
            let (view, window) = surface(); defer { window.orderOut(nil) }
            let map = small, edge = "job>" + agent
            draw(view, map)
            draw(view, map, [event("m", edge, kind)])
            XCTAssertEqual(view.pulsesStarted, 1, "\(kind)")
            XCTAssertEqual(view.travellingTargets, [receiver], "\(kind)")
            draw(view, map, [event("m", edge, kind)])
            XCTAssertEqual(view.pulsesStarted, 1, "the same message never plays twice")
        }
    }

    func testOnePulsePerEdgeAndBaselineWithinThreeSeconds() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        let map = small
        draw(view, map)
        var all: [MapEvent] = []
        for round in 0..<6 {
            for edge in map.edges {
                all.append(event("d\(round)\(edge.id)", edge.id, .brief)); all.append(event("u\(round)\(edge.id)", edge.id, .result))
            }
            all.append(event("f\(round)", map.edges[1].id, .finished))
            draw(view, map, all)
            XCTAssertEqual(view.travellingEdges.count, Set(view.travellingEdges).count)
            spin(0.02)
        }
        XCTAssertGreaterThan(view.animationCount, 0)
        var overlapping = 0
        let settled = spin(upTo: 3.5) {
            if view.travellingEdges.count != Set(view.travellingEdges).count { overlapping += 1 }
            return view.animationCount == 0 && view.transientLayerCount == 0
        }
        print("MapMotion settled after \(settled) s, pulses \(view.pulsesStarted)")
        XCTAssertLessThan(settled, 3)
        XCTAssertEqual(overlapping, 0)
        XCTAssertEqual(view.pulsesStarted, 6, "24 messages merged into three pulses a line")
        XCTAssertEqual(view.animationKeys, [])
        XCTAssertEqual(view.transientLayerCount, 0)
    }

    func testHiddenAddsNothingAndNeverReplays() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        let map = small, one = event("a", map.edges[0].id, .brief)
        draw(view, map)
        draw(view, map, [one], speaker: "job", visible: false)
        XCTAssertEqual(view.animationKeys, [])
        XCTAssertEqual(view.transientLayerCount, 0)
        draw(view, map, [one])
        XCTAssertEqual(view.pulsesStarted, 0)
        let two = event("b", map.edges[0].id, .brief)
        draw(view, map, [one, two], speaker: "job")
        XCTAssertGreaterThan(view.animationCount, 0)
        draw(view, map, [one, two], speaker: "job", visible: false)
        XCTAssertEqual(view.animationKeys, [])
        XCTAssertEqual(view.transientLayerCount, 0)
        spin(0.1)
        XCTAssertEqual(view.animationKeys, [])
    }

    func testEventsPresentAtMountNeverPlay() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small, [event("a", small.edges[0].id, .brief)])
        XCTAssertEqual(view.pulsesStarted, 0)
        XCTAssertEqual(view.animationKeys, [])
    }

    func testReduceMotionFadesWithoutTravel() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        let map = small
        draw(view, map, reduce: true)
        draw(view, map, [event("a", map.edges[0].id, .brief), event("f", map.edges[1].id, .finished)], reduce: true)
        XCTAssertEqual(view.pulsesStarted, 1)
        XCTAssertFalse(view.hasTravel)
        XCTAssertGreaterThan(view.animationCount, 0)
        XCTAssertLessThan(spin(upTo: 2) { view.transientLayerCount == 0 }, 1)
        XCTAssertEqual(view.animationKeys, [])
    }

    func testUndrawnEdgeIsDropped() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small)
        draw(view, small, [event("a", "x>y", .brief), event("b", "x>y", .finished)])
        XCTAssertEqual(view.animationKeys, [])
        XCTAssertEqual(view.transientLayerCount, 0)
    }

    func testSpeakerRingIsStillAndGoes() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small, speaker: "job")
        XCTAssertTrue(view.hasSpeakerRing)
        XCTAssertLessThan(spin(upTo: 2) { view.animationCount == 0 }, 1, "\(view.animationKeys)")
        XCTAssertTrue(view.hasSpeakerRing)
        draw(view, small, speaker: "nobody")
        XCTAssertFalse(view.hasSpeakerRing)
        draw(view, small, speaker: "job"); draw(view, small)
        XCTAssertEqual(view.transientLayerCount, 0)
    }

    func testLeavingFadesOnceButBeingCountedInsteadDoesNot() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small)
        draw(view, geometry([(pulsar, "job")]))
        XCTAssertEqual(view.transientLayerCount, 1)
        XCTAssertLessThan(spin(upTo: 2) { view.transientLayerCount == 0 }, 1)
        draw(view, small)
        XCTAssertEqual(view.transientLayerCount, 0, "Coming into view is not an event")
        var counted = geometry([(pulsar, "job")]); counted.nodes[1].hiddenAgents = 1
        draw(view, counted)
        XCTAssertEqual(view.transientLayerCount, 0)
    }

    func testResultFromAnAgentThatLeftStillTravels() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small)
        draw(view, geometry([(pulsar, "job")]), [event("r", "job>" + agent, .result), event("f", "job>" + agent, .finished)])
        XCTAssertEqual(view.travellingEdges, ["job>" + agent])
        XCTAssertLessThan(spin(upTo: 3) { view.transientLayerCount == 0 }, 2)
    }

    func testPulseFollowsARedrawnLine() {
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small)
        let one = event("a", small.edges[0].id, .brief)
        draw(view, small, [one])
        var moved = small
        let path = CGMutablePath(); path.move(to: CGPoint(x: 10, y: 20)); path.addLine(to: CGPoint(x: 400, y: 300))
        moved.edges[0].path = path
        draw(view, moved, [one])
        XCTAssertEqual(view.end(onEdge: one.edge), CGPoint(x: 400, y: 300))
        XCTAssertEqual(view.pulsesStarted, 1)
    }

    /// The drawing lies on the map: top down, and moved by the viewport, inside SwiftUI too.
    func testContentLandsWhereTheMapIsDrawn() {
        func check(_ view: MapMotionSurface) {
            let at = view.viewPoint(CGPoint(x: 100, y: 50))
            XCTAssertEqual(at.x, 220, accuracy: 0.5); XCTAssertEqual(at.y, 105, accuracy: 0.5)
            // And on the window's own pixels, whose layers may run either way up.
            let layer = view.layer!, root = view.window!.contentView!.layer!
            let content = layer.sublayers![0].sublayers![0]
            let drawn = root.convert(CGPoint(x: 100, y: 50), from: content)
            let top = root.contentsAreFlipped() ? drawn.y : root.bounds.height - drawn.y
            XCTAssertEqual(drawn.x, 220, accuracy: 0.5); XCTAssertEqual(top, 105, accuracy: 0.5)
        }
        let port = MapViewport(scale: 2, offset: CGSize(width: 20, height: 5))
        let (view, window) = surface(); defer { window.orderOut(nil) }
        draw(view, small, viewport: port)
        check(view)
        let hosted = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MapMotionLayer(geometry: small, viewport: port, events: [], speaker: "job", visible: true, reduceMotion: false))
        hosted.contentView = host; hosted.orderBack(nil); defer { hosted.orderOut(nil) }
        spin(0.2)
        func find(_ view: NSView) -> MapMotionSurface? { view as? MapMotionSurface ?? view.subviews.lazy.compactMap(find).first }
        guard let inner = find(host) else { return XCTFail("not hosted") }
        XCTAssertTrue(inner.hasSpeakerRing)
        check(inner)
        XCTAssertNil(inner.hitTest(NSPoint(x: 100, y: 100)))
    }

    // MARK: Cost

    /// 25 nodes, an event a second for 20 s, then 10 s of nothing, through SwiftUI.
    func testCost() throws {
        guard ProcessInfo.processInfo.environment["PULSAR_MAP_COST"] == "1" else { throw XCTSkip("Set PULSAR_MAP_COST=1.") }
        let jobs = (0..<6).map { (pulsar, "job\($0)") }, agents = (0..<18).map { ("job\($0 % 6)", "job\($0 % 6)/agent-\($0)") }
        let map = geometry(jobs + agents)
        XCTAssertEqual(map.nodes.count, 25)
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
        func view(_ events: [MapEvent]) -> MapMotionLayer { MapMotionLayer(geometry: map, viewport: .init(), events: events, speaker: "job0", visible: true, reduceMotion: false) }
        let host = NSHostingView(rootView: view([]))
        window.contentView = host; window.orderBack(nil); defer { window.orderOut(nil) }
        spin(2)
        func find(_ view: NSView) -> MapMotionSurface? { view as? MapMotionSurface ?? view.subviews.lazy.compactMap(find).first }
        let surface = try XCTUnwrap(find(host))
        func cpu() -> Double {
            let thread = mach_thread_self(); defer { mach_port_deallocate(mach_task_self_, thread) }
            var info = thread_basic_info(), count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) } }
            XCTAssertEqual(result, KERN_SUCCESS)
            return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
        }
        let kinds: [MapEvent.Kind] = [.started, .brief, .result, .finished]
        var events: [MapEvent] = []
        var began = Date(), used = cpu()
        for second in 0..<20 {
            events.append(event("e\(second)", map.edges[(second * 7) % map.edges.count].id, kinds[second % 4]))
            host.rootView = view(events)
            spin(1)
        }
        let busy = (cpu() - used) / Date().timeIntervalSince(began) * 100
        spin(3)
        XCTAssertEqual(surface.animationKeys, [])
        XCTAssertEqual(surface.pulsesStarted, 15)
        began = Date(); used = cpu()
        spin(10)
        let idle = (cpu() - used) / Date().timeIntervalSince(began) * 100
        print(String(format: "MapMotion main thread CPU: active %.3f%%, idle %.3f%%", busy, idle))
        XCTAssertLessThan(busy, 5)
        XCTAssertLessThan(idle, 0.5)
    }
}
