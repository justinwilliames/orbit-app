import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class StackedMapTests: XCTestCase {
    private typealias Job = StackedMapLayout.Job
    private func jobs(_ agents: Int, own: Int = 0, nested: Bool = false, count: Int? = nil) -> [Job] {
        let count = count ?? max(1, min(5, agents / 4 + 1))
        let ids = (0..<agents).map { "a\($0)" }
        func tree(_ direct: [String]) -> [String: [String]] {
            guard nested, let first = direct.first else { return [:] }
            // Layer 2 and layer 3 together, and one starter with more than can be drawn.
            var map = [first: [first + ".1", first + ".2"], first + ".1": [first + ".1.1"]]
            if direct.count > 1 { map[direct[1]] = (0..<4).map { direct[1] + ".\($0)" }; map[direct[1] + ".0"] = (0..<3).map { direct[1] + ".0.\($0)" } }
            return map
        }
        func job(_ id: String, _ direct: [String], headless: Bool = false) -> Job { Job(id: id, agents: direct, nested: tree(direct), headless: headless) }
        return (own > 0 ? [job(MapGeometry.pulsarID, (0..<own).map { "o\($0)" }, headless: true)] : [])
            + (0..<count).map { j in job("j\(j)", ids.enumerated().filter { $0.offset % count == j }.map(\.element)) }
    }
    private func check(_ layout: StackedMapLayout, _ jobs: [Job], _ note: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        func fail(_ text: String) -> Bool { XCTFail(text + " at " + note, file: file, line: line); return false }
        let map = layout.geometry, solids = layout.solids, words = layout.items.filter { !$0.words.isEmpty }
        let bounds = CGRect(origin: .zero, size: map.size).insetBy(dx: 3.99, dy: -0.01)
        for (i, rect) in solids.enumerated() {
            if !bounds.contains(rect) { return fail("Outside: \(rect)") }
            for other in solids.dropFirst(i + 1) where rect.insetBy(dx: 0.5, dy: 0.5).intersects(other.insetBy(dx: 0.5, dy: 0.5)) { return fail("Overlap: \(rect) \(other)") }
        }
        // Every agent is drawn once. None is counted instead.
        let agents = map.nodes.filter { $0.kind == .agent }, total = jobs.reduce(0) { $0 + $1.total }
        if Set(map.nodes.map(\.id)).count != map.nodes.count { return fail("Drawn twice") }
        if agents.count != total || map.nodes.contains(where: { $0.hiddenAgents != 0 }) { return fail("Lost an agent") }
        if map.nodes != layout.items.map(\.node) { return fail("Drawn nodes differ from the geometry") }
        // Started by an agent: under that agent, never under the job.
        for job in jobs { for (starter, kids) in job.nested { for kid in kids { if let node = agents.first(where: { $0.id == kid }), node.parent != starter { return fail("Flattened \(kid)") } } } }
        let byID = Dictionary(uniqueKeysWithValues: map.nodes.map { ($0.id, $0) })
        if map.edges.count != map.nodes.count - 1 { return fail("A node without its line") }
        for edge in map.edges {
            if edge.id != MapGeometry.edgeID(edge.from, edge.to) || byID[edge.to]?.parent != edge.from { return fail("Edge \(edge.id)") }
            let points = MapLayoutPath.points(edge.path, 60)
            guard let first = points.first, let last = points.last, let from = byID[edge.from], let to = byID[edge.to] else { return fail("Edge \(edge.id) has no ends") }
            if abs(hypot(last.x - to.centre.x, last.y - to.centre.y) - to.radius) > 1 { return fail("Edge \(edge.id) misses its child") }
            if !from.frame.insetBy(dx: -9, dy: -9).contains(first) { return fail("Edge \(edge.id) starts away from its parent") }
            for (id, rect) in map.nodes.map({ ($0.id, $0.frame) }) where id != edge.from && id != edge.to {
                if points.contains(where: { rect.insetBy(dx: 0.5, dy: 0.5).contains($0) }) { return fail("\(edge.id) through \(id) \(rect)") }
            }
            for item in words where points.contains(where: { item.words.insetBy(dx: 1, dy: 1).contains($0) }) { return fail("\(edge.id) through the words of \(item.id)") }
        }
        return true
    }
    func testNothingOverlapsOrLeavesThePanelAtAnyWidthOrCount() {
        for width in stride(from: 360.0, through: 1512, by: 12) {
            for height in [300.0, 380, 438, 478, 600, 748, 900] {
                for agents in [0, 1, 4, 7, 15, 25] {
                    for (own, nested) in [(0, false), (0, true), (3, true), (9, false)] {
                        let set = jobs(agents, own: own, nested: nested)
                        let layout = StackedMapLayout.make(jobs: set, size: CGSize(width: width, height: height))
                        XCTAssertEqual(layout.geometry.nodes[0].centre.x, width / 2, accuracy: 0.01)
                        guard check(layout, set, "\(width)x\(height), \(agents)+\(own) nested \(nested)") else { return }
                    }
                }
            }
        }
    }
    func testManyJobsStillFitAroundPulsar() {
        for width in [360.0, 423, 599, 760, 999, 1000, 1512] {
            for height in [300.0, 478, 900] { for count in 1...20 {
                let set = jobs(25, own: 2, nested: true, count: count)
                guard check(.make(jobs: set, size: CGSize(width: width, height: height)), set, "\(width)x\(height), \(count) jobs") else { return }
            } }
        }
    }
    func testOneComingOrGoingMovesNobodyElse() {
        // Measured from Pulsar, which the view keeps centred.
        // A face promoted out of a stack, or put into one, is the one that comes or goes.
        func moves(_ a: StackedMapLayout, _ b: StackedMapLayout) -> [(String, CGFloat)] {
            let from = a.geometry.nodes[0].centre, to = b.geometry.nodes[0].centre, old = Dictionary(uniqueKeysWithValues: a.geometry.nodes.map { ($0.id, $0.centre) })
            return b.items.filter { item in (b.bare || item.style != .small) && a.items.contains { $0.id == item.id && $0.style == item.style } }.map(\.node).compactMap { n in old[n.id].map { (n.id, hypot(n.centre.x - to.x - $0.x + from.x, n.centre.y - to.y - $0.y + from.y)) } }
        }
        var worstAgent: CGFloat = 0, worstJob: CGFloat = 0, worstBystander: CGFloat = 0
        for size in [CGSize(width: 360, height: 300), CGSize(width: 1512, height: 380), CGSize(width: 360, height: 438), CGSize(width: 423, height: 478), CGSize(width: 599, height: 618), CGSize(width: 760, height: 738), CGSize(width: 1512, height: 818)] {
            for count in [1, 2, 3, 4] { for agents in [1, 4, 7] {
                let set = jobs(agents, count: count), base = StackedMapLayout.make(jobs: set, size: size)
                for (j, job) in set.enumerated() {
                    // An agent arrives. Its own job may stack its last seat; nobody else moves.
                    var more = set; more[j].agents.append("new")
                    let grown = StackedMapLayout.make(jobs: more, size: size, seats: base.seats)
                    XCTAssertTrue(check(grown, more, "grown"))
                    for (id, d) in moves(base, grown) {
                        if job.agents.contains(id) { worstAgent = max(worstAgent, d) } else { worstBystander = max(worstBystander, d) }
                    }
                    // Each agent leaves in turn.
                    for gone in job.agents {
                        var fewer = set; fewer[j].agents.removeAll { $0 == gone }
                        let left = StackedMapLayout.make(jobs: fewer, size: size, seats: base.seats)
                        XCTAssertTrue(check(left, fewer, "left"))
                        for (id, d) in moves(base, left) { if job.agents.contains(id) { worstAgent = max(worstAgent, d) } else { worstBystander = max(worstBystander, d) } }
                    }
                    // The job leaves.
                    var without = set; without.remove(at: j)
                    let quiet = StackedMapLayout.make(jobs: without, size: size, seats: base.seats)
                    XCTAssertTrue(check(quiet, without, "quiet"))
                    for (id, d) in moves(base, quiet) where id.hasPrefix("j") { worstJob = max(worstJob, d) }
                }
                // An agent starts one of its own, and Pulsar starts one himself.
                var deeper = set; if let first = deeper[0].agents.first { deeper[0].nested[first] = ["kid"] }
                deeper.insert(Job(id: MapGeometry.pulsarID, agents: ["own"], headless: true), at: 0)
                let deep = StackedMapLayout.make(jobs: deeper, size: size, seats: base.seats)
                XCTAssertTrue(check(deep, deeper, "deeper"))
                for (_, d) in moves(base, deep) { worstBystander = max(worstBystander, d) }
                // A job arrives while its neighbours have cells to spare.
                let more = set + [Job(id: "new", agents: [])]
                if more.count <= 4 {
                    let wider = StackedMapLayout.make(jobs: more, size: size, seats: base.seats)
                    XCTAssertTrue(check(wider, more, "wider"))
                    for (id, d) in moves(base, wider) where id.hasPrefix("j") { worstJob = max(worstJob, d) }
                }
            } }
        }
        // The one step that does re-space the map: a fifth job needs a second row in two columns.
        for size in [CGSize(width: 423, height: 478), CGSize(width: 760, height: 738)] {
            let four = jobs(4, count: 4), base = StackedMapLayout.make(jobs: four, size: size), five = four + [Job(id: "new", agents: [])]
            let next = StackedMapLayout.make(jobs: five, size: size, seats: base.seats)
            XCTAssertTrue(check(next, five, "fifth"))
            let step = moves(base, next).filter { $0.0.hasPrefix("j") }.map(\.1).max() ?? 0
            print("STACKED_STABILITY fifth_job_at_\(Int(size.width)) jobs=\(step)")
            XCTAssertLessThan(step, 90)
        }
        print("STACKED_STABILITY jobs=\(worstJob) bystanders=\(worstBystander) same_job_agents=\(worstAgent)")
        XCTAssertLessThan(worstJob, 0.01); XCTAssertLessThan(worstBystander, 0.01)
        XCTAssertLessThan(worstAgent, 0.01)
    }
    func testFewAgentsKeepNoStraightRows() {
        for size in [CGSize(width: 360, height: 438), CGSize(width: 423, height: 478), CGSize(width: 599, height: 618), CGSize(width: 760, height: 738), CGSize(width: 1512, height: 818)] {
            for agents in [2, 4, 7] {
                let layout = StackedMapLayout.make(jobs: jobs(agents), size: size)
                let dots = layout.geometry.nodes.filter { $0.kind == .job }.map(\.centre.y)
                XCTAssertEqual(Set(dots.map { ($0 * 10).rounded() }).count, dots.count)
                for job in Set(layout.geometry.nodes.filter { $0.kind == .job }.map(\.id)) {
                    let faces = layout.items.filter { $0.node.parent == job && $0.style == .agent }.map(\.node.centre.y)
                    XCTAssertEqual(Set(faces.map { ($0 * 10).rounded() }).count, faces.count, "\(size) \(job) \(faces)")
                    // A fan around the dot: beyond it, within 150 degrees, all at a like distance.
                    let dot = layout.geometry.nodes.first { $0.id == job }!.centre, centre = layout.geometry.nodes[0].centre, way: CGFloat = dot.y > centre.y ? 1 : -1
                    let fan = layout.items.filter { $0.node.parent == job && $0.style == .agent }.map { (x: $0.node.centre.x - dot.x, y: ($0.node.centre.y - dot.y) * way) }
                    for at in fan { XCTAssertLessThan(abs(atan2(at.x, at.y)) * 180 / .pi, 76, "\(size) \(job) \(fan)") }
                    let reach = fan.map { hypot($0.x, $0.y) }
                    if let least = reach.min(), let most = reach.max() { XCTAssertLessThan(most / least, 2, "\(size) \(job) \(reach)"); XCTAssertLessThan(most, 260) }
                }
            }
        }
    }
    func testFifteenAgentsAreAllNamedWhenThereIsRoom() {
        let set = jobs(15), layout = StackedMapLayout.make(jobs: set, size: CGSize(width: 1512, height: 818))
        XCTAssertEqual(layout.items.filter { $0.style == .agent }.count, 15)
    }
    func testLayoutIsCheapAndOnlyRecomputedOnChange() {
        let cache = StackedMapView.Cache(), set = jobs(25, own: 3, nested: true)
        for size in [CGSize(width: 423, height: 486), CGSize(width: 1512, height: 818)] {
            let start = ProcessInfo.processInfo.systemUptime
            for _ in 0..<1000 { _ = StackedMapLayout.make(jobs: set, size: size) }
            let each = (ProcessInfo.processInfo.systemUptime - start)
            print("STACKED_LAYOUT width=\(size.width) ms=\(each)")
            XCTAssertLessThan(each, 5, "milliseconds per layout, debug build")
        }
        for _ in 0..<50 { _ = cache.layout(set, CGSize(width: 423, height: 486)) }
        XCTAssertEqual(cache.computations, 1)
        _ = cache.layout(set, CGSize(width: 424, height: 486)); XCTAssertEqual(cache.computations, 2)
    }
    func testSeatHasItsOwnNodeAndNestedAgentsStayWithTheirStarter() {
        let now = Date()
        func row(_ id: String, _ parent: String? = nil) -> LiveSession {
            var row = LiveSession(id: id, title: id, startedAt: now, lastActivityAt: now); row.parentId = parent; return row
        }
        let jobs = StackedMapLayout.jobs([row("seat"), row("seat/agent-1", "seat"), row("job"), row("job/agent-1", "job"), row("job/agent-2", "job/agent-1"), row("job/agent-3", "job/agent-2"),
                                          row("x/agent-1", "x/agent-2"), row("x/agent-2", "x/agent-1")]) { $0.id == "seat" }
        XCTAssertEqual(jobs, [.init(id: LiveMapGraph.centreID, agents: ["x/agent-1", "x/agent-2"], headless: true),
                              .init(id: "job", agents: ["job/agent-1"], nested: ["job/agent-1": ["job/agent-2"], "job/agent-2": ["job/agent-3"]]),
                              .init(id: "seat", agents: ["seat/agent-1"])])
        XCTAssertEqual(jobs.reduce(0) { $0 + $1.total }, 6)
    }
    func testLabelsSitOnTheirOwnFace() {
        for width in [360.0, 423, 760, 1512] {
            for item in StackedMapLayout.make(jobs: jobs(7, nested: true), size: CGSize(width: width, height: 700)).items where !item.words.isEmpty && item.style != .job {
                XCTAssertEqual(item.node.centre.x, item.words.midX, accuracy: 0.01)
                XCTAssertLessThan(min(abs(item.words.minY - item.node.centre.y), abs(item.words.maxY - item.node.centre.y)) - item.node.radius, 12)
            }
        }
    }

    // MARK: Mounted

    private func row(_ id: String, _ parent: String? = nil) -> LiveSession {
        var row = LiveSession(id: id, title: "Work " + id, startedAt: Date(), lastActivityAt: Date()); row.parentId = parent
        row.live = true; row.state = .thinking
        if parent == nil { row.isRunning = true; row.processBusy = true }
        return row
    }
    @MainActor private func descendants<T: NSView>(_ view: NSView, _ type: T.Type) -> [T] { (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { descendants($0, type) } }
    @MainActor private func mount(_ store: LiveSessionStore, size: CGSize, visible: Bool = true, backingScale: CGFloat? = nil) async throws -> (OffscreenTestWindow, NSHostingView<LiveMapView>) {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        window.pinnedBackingScale = backingScale
        let host = NSHostingView(rootView: LiveMapView(flow: .init(), metadata: .init(), visible: visible, open: { _ in }, sessionStore: store))
        window.contentView = host; window.orderFront(nil)
        for _ in 0..<10 { try await SafeSleep.sleep(.milliseconds(30)); host.layoutSubtreeIfNeeded() }
        return (window, host)
    }
    @MainActor private func key(_ window: NSWindow, _ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    @MainActor func testMapZoomsScrollsWhenTallAndLeavesButtonKeysAlone() async throws {
        let rows = (0..<9).flatMap { [row("job\($0)"), row("job\($0)/agent-1", "job\($0)")] }
        let (window, host) = try await mount(LiveSessionStore(snapshot: .init(sessions: rows)), size: CGSize(width: 423, height: 420))
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        XCTAssertEqual(descendants(host, LiveMapInput.InputView.self).count, 1)
        let surface = try XCTUnwrap(descendants(host, MapZoomSurface.SurfaceView.self).first), zoom = try XCTUnwrap(surface.surface)
        let model = zoom.model
        XCTAssertTrue(zoom.enabled)
        XCTAssertEqual(model.viewport.scale, 1); XCTAssertTrue(model.state.canPan)
        XCTAssertGreaterThan(model.state.geometry.size.height, surface.bounds.height)
        // The controls are under the map and inside the panel, so they cover neither work nor header.
        let marker = try XCTUnwrap(model.controls), box = marker.convert(marker.bounds, to: surface)
        XCTAssertGreaterThanOrEqual(box.minY, surface.bounds.maxY); XCTAssertTrue(host.bounds.contains(marker.convert(marker.bounds, to: host)))
        let before = model.viewport.offset.height
        window.makeFirstResponder(surface)
        XCTAssertNil(surface.handle(try key(window, 125, "\u{F701}")), "Down scrolls a tall map at fit")
        XCTAssertLessThan(model.viewport.offset.height, before)
        XCTAssertNil(surface.handle(try key(window, 24, "=", .command))); XCTAssertEqual(model.viewport.scale, 1.25)
        XCTAssertNil(surface.handle(try key(window, 29, "0", .command))); XCTAssertEqual(model.state.choice, .fit)
        XCTAssertNotNil(surface.handle(try key(window, 48, "\t")), "Tab keeps moving between the buttons")
        XCTAssertNotNil(surface.handle(try key(window, 36, "\r")))
        XCTAssertNil(surface.handle(try key(window, 3, "f", .command)), "Search")
        try await SafeSleep.sleep(.milliseconds(100)); host.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.surface?.enabled, false, "Search lies over the map")
    }
    @MainActor func testHiddenMapTakesNoGestures() async throws {
        let (window, host) = try await mount(LiveSessionStore(snapshot: .init(sessions: [row("job")])), size: CGSize(width: 423, height: 420), visible: false)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        XCTAssertEqual(descendants(host, MapZoomSurface.SurfaceView.self).first?.surface?.enabled, false)
    }

    @MainActor func testARealStartPulsesOnceOnItsOwnLineAndAQuietMapHoldsNothing() async throws {
        let store = LiveSessionStore()
        let (window, host) = try await mount(store, size: CGSize(width: 423, height: 560))
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle(_ milliseconds: Int) async throws { for _ in 0..<(milliseconds / 30) { try await SafeSleep.sleep(.milliseconds(30)); host.layoutSubtreeIfNeeded() } }
        let motion = try XCTUnwrap(descendants(host, MapMotionSurface.self).first)
        var job = row("job"); job.startedAt = Date().addingTimeInterval(-30)
        store.apply(.init(sessions: [job])); try await settle(300)
        XCTAssertEqual(motion.pulsesStarted, 0, "What was there at first is not news")
        let agent = row("job/agent-1", "job")
        store.apply(.init(sessions: [job, agent])); try await settle(300)
        XCTAssertEqual(motion.pulsesStarted, 1)
        XCTAssertEqual(motion.travellingEdges, [MapGeometry.edgeID("job", "job/agent-1")])
        let model = try XCTUnwrap(descendants(host, MapZoomSurface.SurfaceView.self).first?.surface?.model), surface = try XCTUnwrap(model.controls?.window?.contentView)
        // The drawing lies on the map at fit and zoomed.
        for zoomed in [false, true] {
            if zoomed { model.zoom(by: 2, at: CGPoint(x: 150, y: 200)); try await settle(200) }
            let zoom = try XCTUnwrap(descendants(host, MapZoomSurface.SurfaceView.self).first)
            let point = try XCTUnwrap(model.state.geometry.nodes.first { $0.id == "job" }).centre
            let wanted = zoom.convert(point.applying(model.viewport.transform), to: nil)
            let content = try XCTUnwrap(motion.layer?.sublayers?.first?.sublayers?.first), root = try XCTUnwrap(surface.layer)
            let drawn = root.convert(point, from: content)
            let top = root.contentsAreFlipped() ? drawn.y : root.bounds.height - drawn.y
            XCTAssertEqual(drawn.x, wanted.x, accuracy: 0.6, "zoomed \(zoomed)")
            XCTAssertEqual(top, window.contentView!.bounds.height - wanted.y, accuracy: 0.6, "zoomed \(zoomed)")
        }
        try await settle(2400)
        XCTAssertEqual(motion.transientLayerCount, 0); XCTAssertEqual(motion.animationCount, 0)
        var done = agent; done.state = .ended; done.status = "Done"
        store.apply(.init(sessions: [job, done])); try await settle(300)
        XCTAssertEqual(motion.pulsesStarted, 2, "The hand-back runs up the line it left on")
        try await settle(2400)
        XCTAssertEqual(motion.transientLayerCount, 0)
        // A failing reader proves nothing: its next reading is a baseline.
        store.apply(.init(sessions: [job], readerError: "Late")); try await settle(200)
        store.apply(.init(sessions: [job, row("job/agent-2", "job")])); try await settle(300)
        XCTAssertEqual(motion.pulsesStarted, 2)
    }
    @MainActor func testAHiddenMapReadsNothing() {
        let feed = MapFeed(), now = Date()
        let layout = StackedMapLayout.make(jobs: [.init(id: "job", agents: ["job/agent-1"])], size: CGSize(width: 423, height: 486))
        var job = row("job"); job.startedAt = now.addingTimeInterval(-30)
        var agent = row("job/agent-1", "job"); agent.startedAt = now.addingTimeInterval(1)
        XCTAssertEqual(feed.read(MapReading(rows: [job], hops: [], visible: true), geometry: layout.geometry, now: now), [])
        XCTAssertEqual(feed.read(MapReading(rows: [job, agent], hops: [], visible: false), geometry: layout.geometry, now: now.addingTimeInterval(1)), [])
        XCTAssertEqual(feed.read(MapReading(rows: [job, agent], hops: [], visible: true), geometry: layout.geometry, now: now.addingTimeInterval(2)), [], "A baseline again")
    }

    /// The pixels words are drawn with, against the pixels they are shown at.
    @MainActor func testWordsAreDrawnAtTheSizeTheyAreShown() async throws {
        let store = LiveSessionStore(snapshot: .init(sessions: [row("job"), row("job/agent-1", "job")]))
        let (window, host) = try await mount(store, size: CGSize(width: 423, height: 560), backingScale: 2)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func settle() async throws { for _ in 0..<12 { try await SafeSleep.sleep(.milliseconds(30)); host.layoutSubtreeIfNeeded() } }
        func words() -> [(shown: CGFloat, drawn: CGFloat, pixels: CGFloat)] {
            var found: [(CGFloat, CGFloat, CGFloat)] = []
            func visit(_ layer: CALayer, _ outer: CGFloat) {
                let shown = outer * abs(layer.transform.m11)
                if let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) != CGImage.typeID, layer.bounds.width > 20, layer.bounds.height < 30 {
                    // The backing store names the buffer it was really drawn into: "buffer [145 28]".
                    let text = String(describing: contents), from = text.range(of: "buffer [")
                    let width = from.flatMap { Double(text[$0.upperBound...].prefix { $0.isNumber }) } ?? 0
                    found.append((shown, layer.contentsScale, CGFloat(width) / layer.bounds.width))
                }
                layer.sublayers?.forEach { visit($0, shown) }
            }
            if let layer = host.layer { visit(layer, 1) }
            return found.map { (shown: $0.0, drawn: $0.1, pixels: $0.2) }
        }
        let backing = window.backingScaleFactor
        let model = try XCTUnwrap(descendants(host, MapZoomSurface.SurfaceView.self).first?.surface?.model)
        XCTAssertTrue(words().allSatisfy { $0.drawn == backing })
        for scale: CGFloat in [2, 3] {
            model.zoom(by: scale / model.viewport.scale, at: CGPoint(x: 211, y: 239)); try await settle()
            let zoomed = words().filter { $0.shown > 1.01 }
            XCTAssertGreaterThan(zoomed.count, 4)
            for word in zoomed {
                XCTAssertEqual(word.drawn, backing * scale, "\(scale)")
                XCTAssertGreaterThanOrEqual(word.pixels, backing * scale - 0.01, "Really drawn with that many pixels at \(scale)")
            }
        }
        // New words while zoomed, and back at fit.
        var job = row("job"); job.title = "Something else entirely"
        store.apply(.init(sessions: [job, row("job/agent-1", "job")])); try await settle()
        for word in words() where word.shown > 1.01 { XCTAssertEqual(word.drawn, backing * 3) }
        model.fit(); try await settle()
        XCTAssertTrue(words().allSatisfy { $0.drawn == backing }, "\(words())")
    }
    @MainActor func testTallMapSaysThereIsMoreBelowUntilTheEnd() async throws {
        var state = MapZoomState()
        let layout = StackedMapLayout.make(jobs: (0..<9).map { .init(id: "j\($0)", agents: ["a\($0)"]) }, size: CGSize(width: 423, height: 340))
        state = state.updated(geometry: layout.geometry, size: CGSize(width: 423, height: 340))
        XCTAssertTrue(state.hasMoreBelow)
        XCTAssertFalse(state.panned(by: CGSize(width: 0, height: -10_000)).hasMoreBelow)
        XCTAssertFalse(state.zoomed(by: 2, at: .zero).hasMoreBelow)
        XCTAssertFalse(state.updated(geometry: layout.geometry, size: CGSize(width: 423, height: layout.size.height)).hasMoreBelow)
    }
}
