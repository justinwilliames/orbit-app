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
            // Pulsar's words sit on a plate over his own lines.
            for item in words where !(item.id == MapGeometry.pulsarID && edge.from == MapGeometry.pulsarID) && points.contains(where: { item.words.insetBy(dx: 1, dy: 1).contains($0) }) { return fail("\(edge.id) through the words of \(item.id)") }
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
                        XCTAssertEqual(layout.geometry.nodes[0].centre.x, layout.geometry.size.width / 2, accuracy: 0.01)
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
    func testAgentsComingAndGoingKeepTheMapSound() {
        // The ring re-spaces evenly as work comes and goes; whatever the change, nothing touches,
        // nobody is lost, and Pulsar's own keep their order round him.
        for size in [CGSize(width: 360, height: 300), CGSize(width: 423, height: 478), CGSize(width: 1512, height: 818)] {
            for count in [1, 2, 3, 4] { for agents in [1, 4, 7] {
                let set = jobs(agents, count: count)
                for (j, _) in set.enumerated() {
                    var more = set; more[j].agents.append("new")
                    XCTAssertTrue(check(.make(jobs: more, size: size), more, "grown"))
                    var without = set; without.remove(at: j)
                    XCTAssertTrue(check(.make(jobs: without, size: size), without, "quiet"))
                }
                var deeper = set; if let first = deeper[0].agents.first { deeper[0].nested[first] = ["kid"] }
                deeper.insert(Job(id: MapGeometry.pulsarID, agents: ["own"], headless: true), at: 0)
                XCTAssertTrue(check(.make(jobs: deeper, size: size), deeper, "deeper"))
            } }
        }
    }
    func testFewAgentsFanOutFromTheirParent() {
        for size in [CGSize(width: 360, height: 438), CGSize(width: 423, height: 478), CGSize(width: 760, height: 738), CGSize(width: 1512, height: 818)] {
            for agents in [2, 4, 7] {
                let layout = StackedMapLayout.make(jobs: jobs(agents), size: size)
                for job in layout.geometry.nodes.filter({ $0.kind == .job }) {
                    // A fan: every face of a job at a like distance from it.
                    let reach = layout.items.filter { $0.node.parent == job.id && $0.style == .agent }.map { hypot($0.node.centre.x - job.centre.x, $0.node.centre.y - job.centre.y) }
                    if let least = reach.min(), let most = reach.max() { XCTAssertLessThan(most / least, 2, "\(size) \(job.id) \(reach)") }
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
            XCTAssertLessThan(each, 40, "milliseconds per layout, debug build: the radial search tries several spacings")
        }
        for _ in 0..<50 { _ = cache.layout(set, CGSize(width: 423, height: 486)) }
        XCTAssertEqual(cache.computations, 1)
        _ = cache.layout(set, CGSize(width: 424, height: 486)); XCTAssertEqual(cache.computations, 2)
    }
    func testSeatIsPulsarAndNestedAgentsStayWithTheirStarter() {
        let now = Date()
        func row(_ id: String, _ parent: String? = nil) -> LiveSession {
            var row = LiveSession(id: id, title: id, startedAt: now, lastActivityAt: now); row.parentId = parent; return row
        }
        let jobs = StackedMapLayout.jobs([row("seat"), row("seat/agent-1", "seat"), row("job"), row("job/agent-1", "job"), row("job/agent-2", "job/agent-1"), row("job/agent-3", "job/agent-2"),
                                          row("x/agent-1", "x/agent-2"), row("x/agent-2", "x/agent-1")]) { $0.id == "seat" }
        // The seat has no node: its agent hangs off Pulsar with the headless ones.
        XCTAssertEqual(jobs, [.init(id: LiveMapGraph.centreID, agents: ["seat/agent-1", "x/agent-1", "x/agent-2"], headless: true),
                              .init(id: "job", agents: ["job/agent-1"], nested: ["job/agent-1": ["job/agent-2"], "job/agent-2": ["job/agent-3"]])])
        XCTAssertEqual(jobs.reduce(0) { $0 + $1.total }, 6)
    }
    func testLabelsSitOnTheirOwnFace() {
        for width in [360.0, 423, 760, 1512] {
            for item in StackedMapLayout.make(jobs: jobs(7, nested: true), size: CGSize(width: width, height: 700)).items where !item.words.isEmpty && item.style != .job {
                // The words sit beside or under their own face, on the side away from Pulsar.
                let c = item.node.centre, w = item.words
                let gap = hypot(max(w.minX - c.x, 0, c.x - w.maxX), max(w.minY - c.y, 0, c.y - w.maxY))
                XCTAssertLessThan(gap - item.node.radius, 12, "\(item.id)")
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
        // Fit shows the whole map, so a tall one starts scaled down with nothing hidden below.
        XCTAssertGreaterThan(model.state.geometry.size.height, surface.bounds.height)
        XCTAssertLessThan(model.viewport.scale, 1); XCTAssertFalse(model.state.hasMoreBelow)
        // The controls are under the map and inside the panel, so they cover neither work nor header.
        let marker = try XCTUnwrap(model.controls), box = marker.convert(marker.bounds, to: surface)
        XCTAssertGreaterThanOrEqual(box.minY, surface.bounds.maxY); XCTAssertTrue(host.bounds.contains(marker.convert(marker.bounds, to: host)))
        model.zoom(by: 1 / model.viewport.scale, at: CGPoint(x: surface.bounds.midX, y: surface.bounds.midY))
        XCTAssertEqual(model.viewport.scale, 1, accuracy: 0.0001); XCTAssertTrue(model.state.canPan)
        let before = model.viewport.offset.height
        window.makeFirstResponder(surface)
        XCTAssertNil(surface.handle(try key(window, 125, "\u{F701}")), "Down scrolls a tall map at natural size")
        XCTAssertLessThan(model.viewport.offset.height, before)
        XCTAssertNil(surface.handle(try key(window, 24, "=", .command))); XCTAssertEqual(model.viewport.scale, 1.25, accuracy: 0.0001)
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
        // An empty first reading: the map shows its loader until a reading arrives.
        let store = LiveSessionStore(); store.apply(.init(sessions: []))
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
    @MainActor func testATallMapFitsWholeSoNothingHidesBelow() async throws {
        let size = CGSize(width: 423, height: 340)
        let layout = StackedMapLayout.make(jobs: (0..<9).map { .init(id: "j\($0)", agents: ["a\($0)"]) }, size: size)
        let state = MapZoomState().updated(geometry: layout.geometry, size: size)
        XCTAssertGreaterThan(layout.size.height, size.height)
        XCTAssertFalse(state.hasMoreBelow)
        let view = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5)
        XCTAssertTrue(layout.geometry.nodes.allSatisfy { view.contains($0.frame.applying(state.viewport.transform)) })
    }
}

/// Pictures of the live map with a fixture shaped like Justin's 10 Dec 2026 screenshot: the
/// Pulsar seat, many Nova agents across five missions, one lead with helpers, some waiting.
/// Opt-in (set PULSAR_LIVE_MAP_SHOTS to a folder); every window is an OffscreenTestWindow.
final class LiveMapShotsTests: XCTestCase {
    static let missions = ["m-bloods": "Bloods pricing", "m-renewal": "Renewal reminders", "m-tokens": "Token efficiency",
                           "m-landing": "Landing PRs", "m-tests": "Test cleanup"]

    @MainActor static func fixture(now: Date = Date()) -> [LiveSession] {
        var seat = LiveSession(id: "seat", title: "Orchestrator", startedAt: now.addingTimeInterval(-3600), lastActivityAt: now)
        seat.recoverySeat = "orchestrator"; seat.isRunning = true; seat.processBusy = true; seat.state = .tool
        seat.lastAction = "Reading the renewal canvas review"
        seat.waitingOn = "Waiting on 17 helpers: Nova, Nova +15"
        enum Wait { case working, ci, you, agents, command }
        func agent(_ n: Int, parent: String = "seat", _ brief: String, step: String, wait: Wait = .working, mission: String? = nil) -> LiveSession {
            var row = LiveSession(id: parent + "/agent-\(n)", title: brief, startedAt: now.addingTimeInterval(Double(n)), lastActivityAt: now)
            row.parentId = parent; row.droneCategory = "nova"; row.taskBrief = brief; row.mission = mission; row.isRunning = true
            switch wait {
            case .working:
                row.state = .tool; row.processBusy = true; row.presenceWorking = true; row.lastAction = step
            case .ci:
                row.state = .idle; row.processBusy = false; row.lastActivityAt = now.addingTimeInterval(-300); row.presenceReason = "Waiting on CI"; row.lastAction = step
            case .command:
                row.state = .idle; row.processBusy = false; row.lastActivityAt = now.addingTimeInterval(-300); row.presenceReason = "Waiting on tests"; row.lastAction = step
            case .agents:
                row.state = .idle; row.processBusy = false; row.lastActivityAt = now.addingTimeInterval(-300); row.presenceReason = "Waiting on 2 helpers: Nova, Nova"
            case .you:
                row.state = .waiting_on_user; row.permissionRequested = true; row.presenceReason = "Waiting on you: approve the push"
            }
            return row
        }
        return [seat,
                agent(1, "Build renewal canvas reminders for the 90 day window", step: "Rendering the renewal email previews", mission: "m-renewal"),
                agent(2, "Renewal reminders: wait for suite, list unit failures", step: "Running swift test", wait: .command),
                agent(3, "Bloods pricing: compare Advanced Bloods $399 and $299 pages", step: "Reading the AU pricing page", mission: "m-bloods"),
                agent(4, "Bloods pricing copy for the debrief email", step: "Waiting for checks on PR 412", wait: .ci),
                agent(5, "Token efficiency: trim the session start hooks", step: "Measuring hook output size"),
                agent(6, "Token efficiency audit of the skills index", step: "Counting tokens per skill", wait: .you),
                agent(7, "Landing PRs: rebase and merge the map fixes", step: "Waiting on CI for PR 7", wait: .ci, mission: "m-landing"),
                agent(8, "Landing PRs: release notes for 0.0.10", step: "Drafting the notes"),
                agent(9, "Test cleanup: remove flaky window tests", step: "Running the window tests", wait: .command, mission: "m-tests"),
                agent(10, "Test cleanup: lint rule for offscreen windows", step: "Writing the lint"),
                agent(11, "Renewal canvas QA lead", step: "", wait: .agents, mission: "m-renewal"),
                agent(12, parent: "seat/agent-11", "Check renewal canvas step delays", step: "Reading the canvas export"),
                agent(13, parent: "seat/agent-11", "Check renewal email links and UTMs", step: "Following each link"),
                agent(14, "Summarise the week's lifecycle changes", step: "Reading the asks log"),
                agent(15, "Bloods page screenshots for the gallery", step: "Capturing the NZ page"),
                agent(16, "Landing PRs: close stale branches", step: "Listing merged branches"),
                agent(17, "Token efficiency: cache the brand index", step: "Writing the cache", wait: .ci)]
    }

    @MainActor func testPicturesOfTheLiveMap() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PULSAR_LIVE_MAP_SHOTS"] else { throw XCTSkip("Set PULSAR_LIVE_MAP_SHOTS to a folder") }
        let prefix = ProcessInfo.processInfo.environment["PULSAR_LIVE_MAP_SHOTS_PREFIX"] ?? "map"
        _ = NSApplication.shared
        let rows = Self.fixture()
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) } })
        // The map's share of a 1900 x 1150 window, and a small window.
        for (name, size) in [("large", CGSize(width: 1240, height: 1000)), ("small", CGSize(width: 640, height: 480))] {
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: size.width, height: size.height + StackedMapView.controlsHeight)), styleMask: [.borderless], backing: .buffered, defer: false)
            window.simulatedOcclusion = .visible; window.appearance = NSAppearance(named: .aqua)
            var map = StackedMapView(rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), portraits: portraits, size: size, stale: false,
                                     isSeat: { $0.id == "seat" }, ask: { _ in })
            map.waiting = Set(rows.filter { $0.permissionRequested == true }.map(\.id))
            map.missionTitles = Self.missions
            let host = NSHostingView(rootView: map.background(DesignTokens.surfaceAlt))
            window.contentView = host; window.orderFront(nil)
            for _ in 0..<30 { try await SafeSleep.sleep(.milliseconds(40)); host.layoutSubtreeIfNeeded() }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(prefix)-\(name).png"))
            window.orderOut(nil); window.contentView = nil; window.close()
        }
    }
}

/// The 10 Dec 2026 layout changes: mission arcs, labels inside the canvas, helpers fanning out.
final class LiveMapSectorLayoutTests: XCTestCase {
    private typealias Job = StackedMapLayout.Job
    private typealias Sector = StackedMapLayout.Sector

    private func row(_ id: String, _ brief: String, parent: String? = "seat", mission: String? = nil) -> LiveSession {
        var row = LiveSession(id: id, title: brief, startedAt: Date(), lastActivityAt: Date())
        row.parentId = parent; row.taskBrief = brief; row.mission = mission
        return row
    }
    private let missions = ["m-renewal": "Renewal reminders", "m-bloods": "Bloods pricing", "m-tokens": "Token efficiency"]

    // MARK: Sector assignment

    func testSectorsComeFromTheMissionTagThenTitleWordsThenASharedWord() {
        let rows = [row("seat/agent-1", "Wire the canvas delays", mission: "m-renewal"),  // tagged
                    row("seat/agent-2", "Renewal reminders: list unit failures"),          // two shared words
                    row("seat/agent-3", "Bloods pricing copy for the debrief"),            // two shared words
                    row("seat/agent-4", "Fix gallery thumbnails"),                          // shares "gallery"
                    row("seat/agent-5", "Gallery captions in plain words"),
                    row("seat/agent-6", "Summarise the week")]                              // alone: Other work
        let jobs = [Job(id: MapGeometry.pulsarID, agents: rows.map(\.id), headless: true)]
        let sectors = MapSectors.make(jobs, rows: rows, missions: missions)
        let byMember = Dictionary(uniqueKeysWithValues: sectors.flatMap { s in s.members.map { ($0, s.title) } })
        XCTAssertEqual(byMember["seat/agent-1"], "Renewal reminders")
        XCTAssertEqual(byMember["seat/agent-2"], "Renewal reminders")
        XCTAssertEqual(byMember["seat/agent-3"], "Bloods pricing")
        XCTAssertEqual(byMember["seat/agent-4"], "gallery")
        XCTAssertEqual(byMember["seat/agent-5"], "gallery")
        XCTAssertEqual(byMember["seat/agent-6"], MapSectors.otherTitle)
        XCTAssertEqual(sectors.last?.key, MapSectors.otherKey, "Other work goes last")
    }

    func testALeadsHelpersStayInTheLeadsSectorAndNeedsYouGoesFirst() {
        let rows = [row("seat/agent-1", "Renewal canvas QA lead", mission: "m-renewal"),
                    row("seat/agent-1/agent-2", "Check step delays", parent: "seat/agent-1"),
                    row("seat/agent-3", "Bloods pricing compare pages"),
                    row("seat/agent-4", "Bloods pricing debrief email")]
        let jobs = [Job(id: MapGeometry.pulsarID, agents: ["seat/agent-1", "seat/agent-3", "seat/agent-4"],
                        nested: ["seat/agent-1": ["seat/agent-1/agent-2"]], headless: true)]
        let sectors = MapSectors.make(jobs, rows: rows, missions: missions, urgent: ["seat/agent-1/agent-2"])
        XCTAssertEqual(sectors.first?.title, "Renewal reminders", "A helper waiting on the person pulls its lead's arc to the top")
        XCTAssertEqual(sectors.first?.urgent, true)
        XCTAssertEqual(sectors.map(\.members.count).reduce(0, +), 3, "Only top-level branches are sector members")
    }

    func testWaitBadgesReadTheExistingPresenceReason() {
        var r = row("seat/agent-1", "x")
        XCTAssertNil(MapWaitBadge.of(r, waitingOnYou: false, working: true))
        XCTAssertEqual(MapWaitBadge.of(r, waitingOnYou: true, working: true), .you)
        for (reason, badge) in [("Waiting on CI", MapWaitBadge.ci), ("Waiting on tests", .tests), ("Waiting on a build", .build),
                                ("Waiting on a command", .command), ("Waiting on 2 helpers: Nova, Nova", .agents),
                                ("Waiting for your next message", .reply), ("Finished, clearing", .done), ("Waiting on you: approve", .you)] {
            r.presenceReason = reason
            XCTAssertEqual(MapWaitBadge.of(r, waitingOnYou: false, working: false), badge, reason)
        }
    }

    // MARK: Layout maths

    private func sample(_ n: Int) -> (jobs: [Job], sectors: [Sector]) {
        let ids = (0..<n).map { "a\($0)" }
        let nested = ["a0": ["a0/h1", "a0/h2"], "a3": ["a3/h1"]]
        let titles = ["Bloods pricing", "Renewal reminders", "Token efficiency", "Landing PRs", "Test cleanup"]
        let sectors = titles.enumerated().map { i, title in
            Sector(key: "k\(i)", title: title, members: ids.enumerated().filter { $0.offset % titles.count == i }.map(\.element))
        }.filter { !$0.members.isEmpty }
        return ([Job(id: MapGeometry.pulsarID, agents: ids, nested: nested, headless: true)], sectors)
    }
    private func angle(_ p: CGPoint, _ hub: CGPoint) -> Double { atan2(Double(p.y - hub.y), Double(p.x - hub.x)) }

    func testEachSectorHoldsOneUnbrokenArc() {
        for n in [5, 9, 17] {
            let (jobs, sectors) = sample(n)
            let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 1240, height: 1000), sectors: sectors)
            let hub = layout.geometry.nodes.first { $0.id == MapGeometry.pulsarID }!.centre
            let top = layout.items.filter { $0.node.parent == MapGeometry.pulsarID }
                .sorted { a, b in
                    // Clockwise from straight up.
                    func up(_ p: CGPoint) -> Double { var t = angle(p, hub) + Double.pi / 2; while t < 0 { t += 2 * .pi }; return t }
                    return up(a.node.centre) < up(b.node.centre)
                }.map(\.id)
            let sectorOf = Dictionary(uniqueKeysWithValues: sectors.flatMap { s in s.members.map { ($0, s.key) } })
            var runs: [String] = []
            for id in top where runs.last != sectorOf[id] { runs.append(sectorOf[id] ?? "") }
            // The first arc is centred straight up, so it may start just left of up: the circle wraps.
            if runs.count > 1, runs.first == runs.last { runs.removeLast() }
            XCTAssertEqual(runs.count, sectors.count, "n=\(n): every sector is one run around the circle: \(runs)")
            XCTAssertEqual(layout.labels.map(\.title).sorted(), sectors.map(\.title).sorted(), "n=\(n): every titled arc is named")
        }
    }

    func testNoLabelOrCardIsClippedByTheCanvas() {
        for size in [CGSize(width: 1240, height: 1000), CGSize(width: 640, height: 480), CGSize(width: 423, height: 478)] {
            for n in [3, 9, 17] {
                let (jobs, sectors) = sample(n)
                let layout = StackedMapLayout.make(jobs: jobs, size: size, sectors: sectors)
                let canvas = CGRect(origin: .zero, size: layout.size).insetBy(dx: 4, dy: 4)
                for item in layout.items {
                    XCTAssertTrue(canvas.contains(item.node.frame), "\(item.id) card clipped at \(size), n=\(n)")
                    if !item.words.isEmpty { XCTAssertTrue(canvas.contains(item.words), "\(item.id) words clipped at \(size), n=\(n)") }
                }
                for label in layout.labels {
                    XCTAssertTrue(canvas.contains(label.frame), "\(label.title) clipped at \(size), n=\(n)")
                    for item in layout.items { XCTAssertFalse(label.frame.intersects(item.node.frame), "\(label.title) over \(item.id)") }
                }
                // Fit shows the whole canvas, so nothing on it is cut by the viewport either.
                let fit = MapZoom.fit(layout.geometry, size: size)
                let shown = CGRect(x: fit.offset.width, y: fit.offset.height, width: layout.size.width * fit.scale, height: layout.size.height * fit.scale)
                XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: -1, dy: -1).contains(shown), "Fit cuts the map at \(size), n=\(n)")
            }
        }
    }

    func testHelpersFanOutwardOffTheirLeadsOwnLine() {
        for n in [5, 9, 17] {
            let (jobs, sectors) = sample(n)
            let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 1240, height: 1000), sectors: sectors)
            let nodes = Dictionary(uniqueKeysWithValues: layout.geometry.nodes.map { ($0.id, $0) })
            let hub = nodes[MapGeometry.pulsarID]!.centre
            for child in layout.geometry.nodes where child.parent != nil && child.parent != MapGeometry.pulsarID {
                let lead = nodes[child.parent!]!
                let dLead = hypot(lead.centre.x - hub.x, lead.centre.y - hub.y), dChild = hypot(child.centre.x - hub.x, child.centre.y - hub.y)
                XCTAssertGreaterThan(dChild, dLead + StackedMapLayout.face, "n=\(n): \(child.id) sits further out than its lead")
                // Off the lead's own ray from the centre: at least one face width to the side of it.
                let u = CGVector(dx: (lead.centre.x - hub.x) / dLead, dy: (lead.centre.y - hub.y) / dLead)
                let side = abs((child.centre.x - hub.x) * u.dy - (child.centre.y - hub.y) * u.dx)
                XCTAssertGreaterThan(side, StackedMapLayout.face, "n=\(n): \(child.id) sits on its lead's own line")
                // And never on the lead's line to the centre: that segment stays clear of the helper's card.
                XCTAssertFalse(StackedMapLayout.segment(hub, lead.centre, meets: child.frame), "n=\(n): \(child.id) on the lead's line")
            }
        }
    }

    func testHubLineSaysWhatPulsarDoesNotTheCount() {
        var seat = LiveSession(id: "seat", title: "Orchestrator", startedAt: Date(), lastActivityAt: Date())
        XCTAssertEqual(StackedMapView.hubLine(seat: seat, sectors: ["Bloods pricing", "Renewal reminders", "Landing PRs"]),
                       "Coordinating Bloods pricing, Renewal reminders and more")
        seat.lastAction = "Reading the renewal canvas review"
        XCTAssertEqual(StackedMapView.hubLine(seat: seat, sectors: []), "Reading the renewal canvas review")
        seat.lastAction = "Waiting on 17 helpers: Nova, Nova +15"
        XCTAssertFalse(StackedMapView.hubLine(seat: seat, sectors: ["Bloods pricing"])?.contains("17") ?? true)
    }
}
