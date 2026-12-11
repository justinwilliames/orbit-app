import AppKit
import XCTest
@testable import Pulsar

/// The Orchestrator seat is Pulsar: drawn as the hub, its agents fanned round him, never named beside them.
final class OrchestratorHubTests: XCTestCase {
    private typealias Job = StackedMapLayout.Job
    private let now = Date()
    private func row(_ id: String, parent: String? = nil, title: String? = nil, seat: Bool = false) -> LiveSession {
        // Live as the test runs, not as the class was built: quiet rows now leave the map.
        var row = LiveSession(id: id, title: title ?? id, startedAt: now, lastActivityAt: Date())
        row.parentId = parent; row.state = .tool
        if seat { row.recoverySeat = OrchestratorSeat.marker }
        return row
    }
    private func write(_ object: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    /// A new Mac: only what Pulsar's own setup writes. The seat's title is whatever the user
    /// typed, so it is never what identifies it.
    func testFreshInstallSeatIsRecognisedFromWhatSetupRegisters() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let seat = "local_" + UUID().uuidString.lowercased(), other = "local_" + UUID().uuidString.lowercased()
        // What the bundled orbit-workspace skill merges into command-centre.json at setup.
        try write(["chiefOfStaffSessionId": seat], to: home.appendingPathComponent(".claude/command-centre.json"))
        let sessions = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        for (id, title) in [(seat, "My first chat"), (other, "Fix the tests")] {
            try write(["sessionId": id, "title": title, "isRunning": true, "lastActivityAt": now.timeIntervalSince1970 * 1000],
                      to: sessions.appendingPathComponent(id + ".json"))
        }
        XCTAssertEqual(OrchestratorSeat.registeredID(home: home), seat)
        let engine = LiveSessions(home: home)
        await engine.refresh()
        let snapshot = await engine.snapshot()
        await engine.stop()
        let seatRow = try XCTUnwrap(snapshot.sessions.first { $0.id == seat })
        XCTAssertTrue(seatRow.isOrchestratorSeat)
        XCTAssertFalse(try XCTUnwrap(snapshot.sessions.first { $0.id == other }).isOrchestratorSeat)

        // Its agents hang off Pulsar; the other session keeps its own node.
        let rows = [seatRow, row(seat + "/agent-a", parent: seat), row(seat + "/agent-b", parent: seat),
                    try XCTUnwrap(snapshot.sessions.first { $0.id == other }), row(other + "/agent-c", parent: other)]
        let jobs = StackedMapLayout.jobs(rows) { LiveMapGraph.isOrchestratorSeat($0, flow: RoutingFlowSnapshot()) }
        XCTAssertEqual(jobs, [Job(id: LiveMapGraph.centreID, agents: [seat + "/agent-a", seat + "/agent-b"], headless: true),
                              Job(id: other, agents: [other + "/agent-c"])])
        let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 800, height: 600))
        XCTAssertNil(layout.geometry.nodes.first { $0.id == seat }, "The seat is never a node of its own")
        XCTAssertEqual(layout.geometry.nodes.first { $0.id == seat + "/agent-a" }?.parent, MapGeometry.pulsarID)
        // The other session is waiting on its working agent (8 Dec 2026: named waiting states).
        XCTAssertEqual(AgentBreakdown(rows: LiveMapGraph.counted(rows, flow: RoutingFlowSnapshot())).countLabel, "3 working · 1 waiting")
    }

    func testAHeadlessSeatMarkedByItsProcessIsTheHubToo() {
        let seat = row("cli-seat", seat: true)
        XCTAssertTrue(LiveMapGraph.isOrchestratorSeat(seat, flow: RoutingFlowSnapshot()))
        // An agent of the seat is never the seat, even if it carries the marker.
        XCTAssertFalse(LiveMapGraph.isOrchestratorSeat(row("cli-seat/agent-1", parent: "cli-seat", seat: true), flow: RoutingFlowSnapshot()))
        // The routing snapshot's registered seat counts, with or without the desktop prefix.
        XCTAssertTrue(LiveMapGraph.isOrchestratorSeat(row("local_abc"), flow: RoutingFlowSnapshot(team: SessionSource(id: "abc", title: nil))))
    }

    func testWithNoOrchestratorRunningTheMapIsAsBefore() {
        let rows = [row("s1"), row("s1/agent-1", parent: "s1"), row("s2")]
        let jobs = StackedMapLayout.jobs(rows) { LiveMapGraph.isOrchestratorSeat($0, flow: RoutingFlowSnapshot()) }
        XCTAssertEqual(jobs, [Job(id: "s1", agents: ["s1/agent-1"]), Job(id: "s2", agents: [])])
        XCTAssertEqual(AgentBreakdown(rows: LiveMapGraph.counted(rows, flow: RoutingFlowSnapshot())).countLabel, "3 working · 0 waiting")
    }

    @MainActor func testSpokenLinesFromTheSeatNameNoSession() {
        let store = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: [row("local_seat", title: "Orchestrator", seat: true), row("local_work", title: "Command Centre build")]))
        // Registered seat, as say.sh sends it (no prefix): no label, even with a fallback title.
        XCTAssertNil(store.lineSource(sessionRef: "seat", fallback: "Orchestrator", seat: "local_seat"))
        // Marked on the row though not registered (a headless seat).
        XCTAssertNil(store.lineSource(sessionRef: "seat", fallback: "Orchestrator", seat: nil))
        // Any other session keeps its title.
        XCTAssertEqual(store.lineSource(sessionRef: "work", fallback: nil, seat: "local_seat"), "Command Centre build")
    }

    // MARK: Layout

    private func agents(_ n: Int) -> [Job] {
        // Half the Orchestrator's own (some nested), half spread over two other sessions.
        var own = Job(id: MapGeometry.pulsarID, agents: [], headless: true)
        for i in 0..<(n / 2) {
            if i % 3 == 2 { own.nested["o\(i - 1)", default: []].append("o\(i)") } else { own.agents.append("o\(i)") }
        }
        let rest = n - n / 2
        return [own] + [Job(id: "s0", agents: (0..<(rest / 2)).map { "a\($0)" }), Job(id: "s1", agents: ((rest / 2)..<rest).map { "a\($0)" })]
    }
    private func problems(_ layout: StackedMapLayout, total: Int) -> [String] {
        var found: [String] = []
        let map = layout.geometry
        let drawn = map.nodes.filter { $0.kind == .agent }
        if drawn.count != total { found.append("draws \(drawn.count) of \(total)") }
        if drawn.contains(where: { $0.radius < 10 }) { found.append("an agent without a face") }
        let hub = map.nodes[0]
        if abs(hub.centre.x - map.size.width / 2) > 0.5 || abs(hub.centre.y - map.size.height / 2) > 0.5 { found.append("Pulsar off centre") }
        let canvas = CGRect(origin: .zero, size: map.size)
        for (i, a) in layout.items.enumerated() {
            if !canvas.contains(a.node.frame) { found.append("\(a.id) off the canvas") }
            if !a.words.isEmpty, !a.node.frame.insetBy(dx: -0.5, dy: -0.5).contains(a.words) { found.append("\(a.id) words outside its card") }
            for b in layout.items.dropFirst(i + 1) where a.node.frame.intersects(b.node.frame) { found.append("\(a.id) overlaps \(b.id)") }
        }
        let byID = Dictionary(uniqueKeysWithValues: map.nodes.map { ($0.id, $0) })
        let lines = map.edges.map { ($0, MapLayoutPath.points($0.path, 60)) }
        for (edge, points) in lines {
            guard let to = byID[edge.to], let last = points.last else { found.append("\(edge.id) dangles"); continue }
            if abs(hypot(last.x - to.centre.x, last.y - to.centre.y) - to.radius) > 1 { found.append("\(edge.id) misses its face") }
            for item in layout.items {
                let own = item.id == edge.from || item.id == edge.to
                // Pulsar's words sit on a plate over his own lines.
                if own, item.id == MapGeometry.pulsarID { continue }
                let box = own ? item.words.insetBy(dx: 1, dy: 1) : item.node.frame
                if points.dropFirst().dropLast().contains(where: { box.contains($0) }) { found.append("\(edge.id) through \(item.id)") }
            }
        }
        for (i, (a, pa)) in lines.enumerated() {
            for (b, pb) in lines.dropFirst(i + 1) where a.from != b.from && a.to != b.from && b.to != a.from {
                if StackedMapLayout.crosses(pa, pb) { found.append("\(a.id) crosses \(b.id)") }
            }
        }
        return found
    }

    func testNothingOverlapsOrCrossesAtAnyCount() {
        for n in [1, 2, 5, 8, 12, 16, 20, 30] {
            for size in [CGSize(width: 423, height: 478), CGSize(width: 1000, height: 700)] {
                let layout = StackedMapLayout.make(jobs: agents(n), size: size)
                XCTAssertEqual(problems(layout, total: n), [], "\(n) agents in \(size)")
            }
        }
    }

    func testTwelveAgentsUnderOneSessionAllGetTheirOwnRoom() {
        let jobs = [Job(id: "s", agents: (0..<12).map { "a\($0)" })]
        let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 423, height: 478))
        XCTAssertEqual(problems(layout, total: 12), [])
        // Spaced at their natural size, not squeezed into the panel.
        XCTAssertGreaterThan(layout.size.width, 423)
    }

    func testPulsarsOwnFanOutRoundTheWholeCircle() {
        let jobs = [Job(id: MapGeometry.pulsarID, agents: (0..<8).map { "o\($0)" }, headless: true)]
        let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 800, height: 600))
        let hub = layout.geometry.nodes[0].centre
        let quadrants = Set(layout.geometry.nodes.dropFirst().map { node -> Int in
            (node.centre.x >= hub.x ? 1 : 0) + (node.centre.y >= hub.y ? 2 : 0)
        })
        XCTAssertEqual(quadrants, [0, 1, 2, 3])
        XCTAssertEqual(layout.geometry.nodes.dropFirst().map(\.parent), Array(repeating: MapGeometry.pulsarID, count: 8))
    }

    // MARK: Fit, curves

    private let panel = CGSize(width: 1100, height: 850)
    private func fitted(_ layout: StackedMapLayout, _ size: CGSize) -> MapZoomState {
        MapZoomState().updated(geometry: layout.geometry, size: size)
    }
    private func everyoneInView(_ state: MapZoomState) -> Bool {
        let view = CGRect(origin: .zero, size: state.size).insetBy(dx: -0.5, dy: -0.5)
        return state.geometry.nodes.allSatisfy { view.contains($0.frame.applying(state.viewport.transform)) }
    }

    func testAutoFitZoomsOutAsAgentsArriveAndBackInAsTheyLeave() {
        for n in [1, 5, 12, 20, 30] {
            let state = fitted(.make(jobs: agents(n), size: panel), panel)
            XCTAssertEqual(state.choice, .fit)
            XCTAssertTrue(everyoneInView(state), "\(n) agents: someone is out of view at fit")
        }
        // Pulsar's own, one more at a time: the fit never zooms in as the ring fills.
        var scales: [CGFloat] = []
        for n in 1...24 {
            let jobs = [Job(id: MapGeometry.pulsarID, agents: (0..<n).map { "o\($0)" }, headless: true)]
            scales.append(fitted(.make(jobs: jobs, size: panel), panel).viewport.scale)
        }
        for (a, b) in zip(scales, scales.dropFirst()) { XCTAssertLessThanOrEqual(b, a + 0.03, "\(scales)") }
        XCTAssertLessThan(scales.last!, scales.first! - 0.2, "More agents, further out: \(scales)")
        // The same state, fed each new map in turn, keeps fitting both ways.
        var state = fitted(.make(jobs: agents(1), size: panel), panel)
        for n in [5, 12, 20, 30, 12, 5] {
            state = state.updated(geometry: StackedMapLayout.make(jobs: agents(n), size: panel).geometry, size: panel)
            XCTAssertEqual(state.choice, .fit); XCTAssertTrue(everyoneInView(state), "\(n) agents")
        }
    }

    func testAHandOnTheMapStopsAutoFitUntilRecentre() {
        let small = StackedMapLayout.make(jobs: agents(5), size: panel), big = StackedMapLayout.make(jobs: agents(30), size: panel)
        let moved = fitted(small, panel).zoomed(by: 1.5, at: CGPoint(x: 550, y: 425))
        XCTAssertEqual(moved.choice, .free)
        let later = moved.updated(geometry: big.geometry, size: panel)
        XCTAssertEqual(later.choice, .free)
        XCTAssertEqual(later.viewport.scale, moved.viewport.scale, accuracy: 0.0001, "Not refitted while the user holds the view")
        let recentred = later.fitted()
        XCTAssertEqual(recentred.choice, .fit); XCTAssertTrue(everyoneInView(recentred))
    }

    func testZoomOutKeepsWorkingUntilEverythingFits() {
        // Justin's case: the map is bigger than the panel and the view is at natural size.
        let layout = StackedMapLayout.make(jobs: agents(20), size: panel), size = CGSize(width: 600, height: 450)
        var state = fitted(layout, size)
        XCTAssertLessThan(state.fitScale, 1)
        state = state.zoomed(by: 1 / state.viewport.scale, at: CGPoint(x: 300, y: 225))
        XCTAssertEqual(state.viewport.scale, 1, accuracy: 0.0001)
        XCTAssertFalse(everyoneInView(state)); XCTAssertTrue(state.isZoomed, "The zoom-out button is live")
        var steps = 0
        while state.isZoomed, steps < 50 {
            let next = state.stepped(by: 1 / MapZoom.step)
            XCTAssertLessThan(next.viewport.scale, state.viewport.scale, "Zoom out did nothing at \(state.viewport.scale)")
            state = next; steps += 1
        }
        XCTAssertFalse(state.isZoomed)
        XCTAssertEqual(state.viewport.scale, state.fitScale, accuracy: 0.0001)
        XCTAssertTrue(everyoneInView(state), "Zoomed all the way out, everything fits")
        // And never further out than that.
        XCTAssertEqual(state.stepped(by: 1 / MapZoom.step).viewport.scale, state.fitScale, accuracy: 0.0001)
    }

    private func maxOff(_ path: CGPath) -> CGFloat {
        let points = MapLayoutPath.points(path, 60)
        guard let a = points.first, let b = points.last else { return 0 }
        let length = max(1, hypot(b.x - a.x, b.y - a.y))
        return points.map { p in abs((b.x - a.x) * (a.y - p.y) - (a.x - p.x) * (b.y - a.y)) / length }.max() ?? 0
    }

    /// 0, 90, 180 and 270 degrees draw straight, even when the ends leave at an angle.
    func testLinedUpEndsDrawAStraightLineAndDiagonalsKeepTheirCurve() {
        let start = CGPoint(x: 100, y: 100), slanted = CGVector(dx: 0.6, dy: 0.8)
        for end in [CGPoint(x: 100, y: 260), CGPoint(x: 260, y: 100), CGPoint(x: 100, y: -60), CGPoint(x: -60, y: 100), CGPoint(x: 101.2, y: 260)] {
            let curvature = MapEdgeCurve.curvature(from: start, to: end)
            XCTAssertEqual(curvature, 0, "\(end)")
            let path = MapEdgeCurve.path(from: start, to: end, leaving: slanted, arriving: slanted, reach: 56, bend: 14, curvature: curvature)
            XCTAssertLessThan(maxOff(path), 0.01, "\(end) is lined up")
        }
        let diagonal = CGPoint(x: 220, y: 230)
        let curvature = MapEdgeCurve.curvature(from: start, to: diagonal)
        XCTAssertEqual(curvature, 1)
        let path = MapEdgeCurve.path(from: start, to: diagonal, leaving: slanted, arriving: slanted, reach: 60, bend: 14, curvature: curvature)
        XCTAssertGreaterThan(maxOff(path), 3, "a diagonal keeps its bow")
    }

    /// The bow grows with the offset from the axis, with no jump where it starts.
    func testTheBowFadesInAsTheEndsMoveOffTheAxis() {
        let start = CGPoint.zero
        var last: CGFloat = 0
        for off in stride(from: CGFloat(0), through: 40, by: 2) {
            let end = CGPoint(x: off, y: 160), c = MapEdgeCurve.curvature(from: start, to: end)
            let bow = maxOff(MapEdgeCurve.path(from: start, to: end, leaving: CGVector(dx: 0, dy: 1), arriving: CGVector(dx: 0, dy: 1), reach: 56, bend: 14, curvature: c))
            XCTAssertGreaterThanOrEqual(bow + 0.01, last, "offset \(off)")
            XCTAssertLessThan(bow - last, 3, "no jump at offset \(off)")
            last = bow
        }
        XCTAssertGreaterThan(last, 3)
    }

    func testEveryLineIsACurveAndAFamilyNeverMeetsInOnePoint() {
        for n in [5, 12, 20] {
            let layout = StackedMapLayout.make(jobs: agents(n), size: panel)
            XCTAssertEqual(problems(layout, total: n), [], "\(n) agents")
            var starts: [String: [CGPoint]] = [:]
            for edge in layout.geometry.edges {
                let points = MapLayoutPath.points(edge.path, 60)
                guard let a = points.first, let b = points.last else { return XCTFail("\(edge.id) is empty") }
                let length = hypot(b.x - a.x, b.y - a.y)
                func off(_ p: CGPoint) -> CGFloat {
                    let cross: CGFloat = (b.x - a.x) * (a.y - p.y) - (a.x - p.x) * (b.y - a.y)
                    return abs(cross) / max(length, 1)
                }
                let bow = points.map(off).max() ?? 0
                // Lined-up ends draw straight; a line fully off the axis bows.
                switch MapEdgeCurve.curvature(from: a, to: b) {
                case 0: XCTAssertLessThan(bow, 0.5, "\(n): \(edge.id) is lined up but bows")
                case 1: XCTAssertGreaterThan(bow, max(3, length * 0.04), "\(n): \(edge.id) is straight")
                default: break
                }
                starts[edge.from, default: []].append(a)
            }
            for (parent, points) in starts where points.count > 1 {
                XCTAssertEqual(Set(points.map { "\(Int($0.x * 10)),\(Int($0.y * 10))" }).count, points.count, "\(n): \(parent)'s lines share a start")
            }
            // Pulsar's lines leave from his ring, not the edge of his block.
            let hub = layout.geometry.nodes[0].centre
            for edge in layout.geometry.edges where edge.from == MapGeometry.pulsarID {
                let first = MapLayoutPath.points(edge.path, 2)[0]
                XCTAssertEqual(hypot(first.x - hub.x, first.y - hub.y), StackedMapLayout.hubRing, accuracy: 0.5)
            }
        }
    }

    func testTighterThanBefore() {
        // Five of Pulsar's own round him: each sits close, not at the panel's edge.
        let layout = StackedMapLayout.make(jobs: [Job(id: MapGeometry.pulsarID, agents: (0..<5).map { "o\($0)" }, headless: true)], size: panel)
        let hub = layout.geometry.nodes[0].centre
        for node in layout.geometry.nodes.dropFirst() { XCTAssertLessThan(hypot(node.centre.x - hub.x, node.centre.y - hub.y), 240, node.id) }
    }
}
