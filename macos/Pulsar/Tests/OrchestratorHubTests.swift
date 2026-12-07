import AppKit
import XCTest
@testable import Pulsar

/// The Orchestrator seat is Pulsar: drawn as the hub, its agents fanned round him, never named beside them.
final class OrchestratorHubTests: XCTestCase {
    private typealias Job = StackedMapLayout.Job
    private let now = Date()
    private func row(_ id: String, parent: String? = nil, title: String? = nil, seat: Bool = false) -> LiveSession {
        var row = LiveSession(id: id, title: title ?? id, startedAt: now, lastActivityAt: now)
        row.parentId = parent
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
        // What the bundled pulsar-workspace skill merges into command-centre.json at setup.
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
        XCTAssertEqual(AgentBreakdown(rows: LiveMapGraph.counted(rows, flow: RoutingFlowSnapshot())).countLabel, CountLabel.work(sessions: 1, agents: 3))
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
        XCTAssertEqual(AgentBreakdown(rows: LiveMapGraph.counted(rows, flow: RoutingFlowSnapshot())).countLabel, CountLabel.work(sessions: 2, agents: 1))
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
}
