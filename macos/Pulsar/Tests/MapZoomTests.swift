import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

private final class ZoomEvent: NSEvent {
    var kind: NSEvent.EventType = .scrollWheel
    var owner: NSWindow?
    var point = CGPoint.zero
    var modifiers: NSEvent.ModifierFlags = []
    var delta = CGSize.zero
    var precise = true
    var inverted = false
    var pinch: CGFloat = 0
    var gesture: NSEvent.Phase = []
    var momentum: NSEvent.Phase = []
    override var type: NSEvent.EventType { kind }
    override var window: NSWindow? { owner }
    override var locationInWindow: CGPoint { point }
    override var modifierFlags: NSEvent.ModifierFlags { modifiers }
    override var scrollingDeltaX: CGFloat { delta.width }
    override var scrollingDeltaY: CGFloat { delta.height }
    override var hasPreciseScrollingDeltas: Bool { precise }
    override var isDirectionInvertedFromDevice: Bool { inverted }
    override var magnification: CGFloat { pinch }
    override var phase: NSEvent.Phase { gesture }
    override var momentumPhase: NSEvent.Phase { momentum }
}

@MainActor
private final class Clicks: ObservableObject { var nodes: [String] = []; var focused: [String] = []; var keys = 0 }

private struct ZoomFixture: View {
    let model: MapZoomModel
    let geometry: MapGeometry
    let clicks: Clicks
    var body: some View {
        MapZoomStage(model: model, geometry: geometry, focused: { clicks.focused.append($0) }, key: { _ in clicks.keys += 1; return false }) {
            ZStack(alignment: .topLeading) {
                ForEach(geometry.nodes) { node in
                    EventButton(id: "MapZoomTests.node", surface: "test", node.id) { clicks.nodes.append(node.id) }
                        .buttonStyle(FillStyle())
                        .frame(width: node.frame.width, height: node.frame.height)
                        .offset(x: node.frame.minX, y: node.frame.minY)
                }
            }
        }
    }
    struct FillStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        }
    }
}

@MainActor
final class MapZoomTests: XCTestCase {
    private let size = CGSize(width: 400, height: 300)

    private func node(_ id: String, _ x: CGFloat, _ y: CGFloat, kind: MapGeometry.Node.Kind = .job) -> MapGeometry.Node {
        MapGeometry.Node(id: id, parent: kind == .pulsar ? nil : MapGeometry.pulsarID, kind: kind, centre: CGPoint(x: x, y: y), radius: 10,
                         frame: CGRect(x: x - 50, y: y - 20, width: 100, height: 40))
    }
    private func map(height: CGFloat = 300, jobs: [MapGeometry.Node]? = nil) -> MapGeometry {
        MapGeometry(size: CGSize(width: 400, height: height),
            nodes: [node(MapGeometry.pulsarID, 200, height / 2, kind: .pulsar)] + (jobs ?? [node("a", 100, 60), node("b", 300, 250)]))
    }
    private func state(height: CGFloat = 300) -> MapZoomState { MapZoomState().updated(geometry: map(height: height), size: size) }
    private func assertClose(_ a: CGPoint, _ b: CGPoint, _ note: String = "", line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 0.001, note, line: line); XCTAssertEqual(a.y, b.y, accuracy: 0.001, note, line: line)
    }
    private func centre(_ s: MapZoomState) -> CGPoint { MapZoom.content(CGPoint(x: 200, y: 150), in: s.viewport) }

    // MARK: Pure functions

    func testZoomKeepsThePointUnderThePointer() {
        for point in [CGPoint(x: 0, y: 0), CGPoint(x: 37, y: 211), CGPoint(x: 200, y: 150), CGPoint(x: 400, y: 300)] {
            var s = state()
            for factor: CGFloat in [1.3, 1.5, 1.2] {
                let anchor = MapZoom.content(point, in: s.viewport)
                s = s.zoomed(by: factor, at: point)
                assertClose(MapZoom.content(point, in: s.viewport), anchor, "\(point) \(factor)")
                assertClose(anchor.applying(s.viewport.transform), point)
            }
        }
    }

    func testScaleLimitsAndBadInput() {
        XCTAssertEqual(MapZoom.minimum, 1); XCTAssertEqual(MapZoom.maximum, 3)
        let s = state(), p = CGPoint(x: 90, y: 90)
        XCTAssertEqual(s.zoomed(by: 100, at: p).viewport.scale, 3)
        XCTAssertEqual(s.zoomed(by: 100, at: p).zoomed(by: 0.001, at: p).viewport, s.viewport)
        XCTAssertEqual(s.zoomed(by: 0.5, at: p), s, "Never below fit")
        let most = s.zoomed(by: 3, at: p)
        XCTAssertEqual(most.zoomed(by: 1.1, at: CGPoint(x: 13, y: 7)), most, "No drift at the limit")
        for bad: CGFloat in [0, -1, .nan, .infinity] { XCTAssertEqual(s.zoomed(by: bad, at: p), s) }
        XCTAssertEqual(MapZoom.clampScale(.nan), 1)
        XCTAssertEqual(s.zoomed(by: 2, at: p).zoomed(by: 0.1, at: p).choice, .fit, "Zooming all the way out is fit again")
    }

    func testClampAtEveryEdge() {
        let zoomed = state().zoomed(by: 2, at: .zero)
        // Content bigger than the view stops at its own edges: no slack, no momentum past them.
        for (delta, expected) in [(CGSize(width: 9999, height: 0), CGSize(width: 0, height: 0)), (CGSize(width: -9999, height: 0), CGSize(width: -400, height: 0)),
                                  (CGSize(width: 0, height: 9999), CGSize(width: 0, height: 0)), (CGSize(width: 0, height: -9999), CGSize(width: 0, height: -300)),
                                  (CGSize(width: -9999, height: -9999), CGSize(width: -400, height: -300))] {
            XCTAssertEqual(zoomed.panned(by: delta).viewport.offset, expected)
        }
        XCTAssertEqual(zoomed.panned(by: CGSize(width: -30, height: -20)).viewport.offset, CGSize(width: -30, height: -20))
        // Content smaller than the viewport is centred, and moves at most half a viewport from there.
        let small = MapZoom.pan(MapViewport(), by: CGSize(width: 500, height: -500), content: CGSize(width: 100, height: 50), size: size)
        XCTAssertEqual(small.offset, CGSize(width: 350, height: -25))
        XCTAssertEqual(MapZoom.clamp(MapViewport(offset: CGSize(width: 500, height: -500)), content: CGSize(width: 100, height: 50), size: size).offset,
                       CGSize(width: 150, height: 125), "A clamp without slack still centres")
        let moved = state().panned(by: CGSize(width: 50, height: 50))
        XCTAssertEqual(moved.viewport, MapViewport(scale: 1, offset: CGSize(width: 50, height: 50)), "Fit moves")
        XCTAssertEqual(moved.choice, .free)
        XCTAssertEqual(state().panned(by: CGSize(width: 9999, height: -9999)).viewport.offset, CGSize(width: 200, height: -150))
        XCTAssertEqual(MapZoom.clamp(MapViewport(scale: 2, offset: CGSize(width: CGFloat.nan, height: 0)), content: size, size: size).offset, .zero)
    }

    func testTallMapFitsWholeAndScrollsOnceZoomedIn() {
        // Fit shows the whole map: a map three panels tall is drawn at a third, centred.
        let s = state(height: 900)
        XCTAssertEqual(s.viewport.scale, 1.0 / 3, accuracy: 0.0001)
        XCTAssertEqual(s.viewport.offset.width, 400.0 / 3, accuracy: 0.001); XCTAssertEqual(s.viewport.offset.height, 0, accuracy: 0.001)
        XCTAssertFalse(s.isZoomed); XCTAssertFalse(s.hasMoreBelow); XCTAssertFalse(state().canPan)
        // Zoomed in to natural size, it scrolls up and down to its own edges.
        let near = s.zoomed(by: 3, at: CGPoint(x: 200, y: 150))
        XCTAssertTrue(near.isZoomed); XCTAssertTrue(near.canPan); XCTAssertFalse(near.canPanAcross && near.viewport.scale < 1)
        XCTAssertEqual(near.panned(by: CGSize(width: 0, height: 9999)).viewport.offset.height, 0, accuracy: 0.001)
        XCTAssertEqual(near.panned(by: CGSize(width: 0, height: -9999)).viewport.offset.height, -600, accuracy: 0.01)
        XCTAssertEqual(s.panned(by: CGSize(width: 0, height: 40)).choice, .free)
    }

    func testFocusCentresFillsAndClamps() {
        let big = MapGeometry(size: CGSize(width: 400, height: 900), nodes: [node("a", 200, 450), node("edge", 50, 20)])
        let s = MapZoomState().updated(geometry: big, size: size).focused(on: "a")
        XCTAssertEqual(s.choice, .focused("a")); XCTAssertEqual(s.viewport.scale, 2.8, accuracy: 0.001)
        assertClose(centre(s), CGPoint(x: 200, y: 450))
        let edge = s.focused(on: "edge")
        XCTAssertEqual(edge.viewport.offset, .zero, "Clamped, so the edge never shows past itself")
        let frame = big.nodes[1].frame.applying(edge.viewport.transform)
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(frame))
        XCTAssertEqual(s.focused(on: "missing"), s)
        XCTAssertEqual(MapZoom.focus(CGRect(x: 0, y: 0, width: 399, height: 899), content: big.size, size: size).scale, 1.0 / 3, accuracy: 0.0001, "Never further out than the whole map")
        XCTAssertEqual(MapZoom.focus(.zero, content: big.size, size: size).scale, 3)
    }

    func testHoldWhileNodesComeAndGo() {
        // Free: the content point at the viewport's centre stays there.
        let free = state().zoomed(by: 2, at: CGPoint(x: 210, y: 140))
        let before = centre(free)
        let grown = free.updated(geometry: map(height: 500, jobs: [node("c", 90, 400), node("d", 310, 420)]), size: size)
        XCTAssertEqual(grown.choice, .free); XCTAssertEqual(grown.viewport.scale, 2); assertClose(centre(grown), before)
        assertClose(centre(grown.updated(geometry: map(), size: size)), before)
        let shrunk = free.panned(by: CGSize(width: -9999, height: -9999)).updated(geometry: MapGeometry(size: CGSize(width: 400, height: 160)), size: size)
        XCTAssertEqual(shrunk.viewport.offset.height, -20, "Held, but never past the content's own edge")
        // Focused: follows its node; when it goes, the view stays put and is free.
        let focused = state(height: 900).focused(on: "a").stepped(by: 0.8)
        XCTAssertEqual(focused.choice, .focused("a"), "Buttons keep the focus")
        let moved = focused.updated(geometry: map(height: 900, jobs: [node("a", 200, 500)]), size: size)
        XCTAssertEqual(moved.choice, .focused("a")); XCTAssertEqual(moved.viewport.scale, focused.viewport.scale)
        assertClose(centre(moved), CGPoint(x: 200, y: 500))
        let gone = moved.updated(geometry: map(height: 900, jobs: []), size: size)
        XCTAssertEqual(gone.choice, .free); assertClose(centre(gone), CGPoint(x: 200, y: 500))
        XCTAssertEqual(gone.updated(geometry: map(height: 900, jobs: [node("a", 100, 60)]), size: size).choice, .free, "Coming back does not snatch the view")
        XCTAssertEqual(moved.panned(by: CGSize(width: 5, height: 5)).choice, .free, "Panning lets go of the node")
        // Fit stays fit.
        let fit = state().updated(geometry: map(height: 700), size: size)
        XCTAssertEqual(fit.choice, .fit); XCTAssertEqual(fit.viewport.scale, 300.0 / 700, accuracy: 0.0001); XCTAssertEqual(fit.viewport.offset.height, 0, accuracy: 0.001)
    }

    func testResizeFitsAndNothingPublishesWhenNothingChanges() {
        for s in [state().zoomed(by: 2, at: .zero), state().focused(on: "a"), state(height: 900).panned(by: CGSize(width: 0, height: 90))] {
            let next = s.updated(geometry: s.geometry, size: CGSize(width: 420, height: 310))
            XCTAssertEqual(next.choice, .fit); XCTAssertEqual(next.viewport.scale, next.fitScale, accuracy: 0.0001)
        }
        let model = MapZoomModel()
        model.update(geometry: map(), size: size)
        var published = 0
        let watch = model.objectWillChange.sink { published += 1 }
        model.update(geometry: map(), size: size); model.fit(); model.zoomOut(); model.pan(by: .zero); model.focus("missing")
        XCTAssertEqual(published, 0)
        model.zoomIn(); XCTAssertEqual(published, 1); XCTAssertEqual(model.state.percent, 125)
        model.fit(); model.pan(by: CGSize(width: 9, height: 9)); XCTAssertEqual(published, 3, "A pan at Fit moves the map")
        watch.cancel()
    }

    func testJobHitTestFollowsTheViewport() {
        let s = state()
        XCTAssertEqual(s.job(at: CGPoint(x: 100, y: 60))?.id, "a")
        XCTAssertNil(s.job(at: CGPoint(x: 200, y: 150)), "Pulsar is not a job"); XCTAssertNil(s.job(at: CGPoint(x: 5, y: 290)))
        let z = s.zoomed(by: 2, at: .zero)
        XCTAssertEqual(z.job(at: CGPoint(x: 200, y: 120))?.id, "a")
    }

    // MARK: Events

    private struct Rig { let window: OffscreenTestWindow, surface: MapZoomSurface.SurfaceView, model: MapZoomModel, clicks: Clicks, host: NSView }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func settle(_ window: NSWindow) async throws {
        try await SafeSleep.sleep(.milliseconds(80))
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
    }
    private func rig(height: CGFloat = 300) async throws -> Rig {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let model = MapZoomModel(), clicks = Clicks()
        let host = NSHostingView.frameSized(rootView: ZoomFixture(model: model, geometry: map(height: height), clicks: clicks))
        window.contentView = host; window.orderFront(nil)
        try await settle(window)
        addTeardownBlock { @MainActor in window.orderOut(nil); window.contentView = nil; window.close() }
        let surface = try XCTUnwrap(descendants(host).compactMap { $0 as? MapZoomSurface.SurfaceView }.first)
        XCTAssertEqual(surface.bounds.size, size); XCTAssertEqual(model.state.size, size)
        return Rig(window: window, surface: surface, model: model, clicks: clicks, host: host)
    }
    private func event(_ rig: Rig, _ kind: NSEvent.EventType, at point: CGPoint, _ change: (ZoomEvent) -> Void = { _ in }) -> ZoomEvent {
        let event = ZoomEvent()
        event.kind = kind; event.owner = rig.window; event.point = rig.surface.convert(point, to: nil); change(event)
        return event
    }
    private func mouse(_ rig: Rig, _ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: rig.surface.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: rig.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseUp ? 0 : 1))
    }
    /// What the window's monitor does: the surface first, then whatever it leaves to the window.
    @discardableResult
    private func send(_ rig: Rig, _ event: NSEvent) -> Bool {
        guard let rest = rig.surface.handle(event) else { return false }
        rig.window.sendEvent(rest); return true
    }
    private func click(_ rig: Rig, _ point: CGPoint) async throws {
        send(rig, try mouse(rig, .leftMouseDown, point)); send(rig, try mouse(rig, .leftMouseUp, point))
        try await settle(rig.window)
    }
    private func key(_ rig: Rig, _ code: UInt16, _ chars: String = "", _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: rig.window.windowNumber, context: nil,
            characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }

    func testPinchZoomsAtThePointer() async throws {
        let rig = try await rig(), point = CGPoint(x: 80, y: 70)
        let anchor = MapZoom.content(point, in: rig.model.viewport)
        XCTAssertNil(rig.surface.handle(event(rig, .magnify, at: point) { $0.pinch = 0.5 }))
        XCTAssertEqual(rig.model.viewport.scale, 1.5); assertClose(MapZoom.content(point, in: rig.model.viewport), anchor)
        let outside = event(rig, .magnify, at: CGPoint(x: -20, y: 70)) { $0.pinch = 0.5 }
        XCTAssertTrue(rig.surface.handle(outside) === outside, "Off the map is not ours")
        let other = event(rig, .magnify, at: point) { $0.pinch = 0.5; $0.owner = nil }
        XCTAssertTrue(rig.surface.handle(other) === other)
        rig.surface.surface?.enabled = false
        let off = event(rig, .magnify, at: point) { $0.pinch = 0.5 }
        XCTAssertTrue(rig.surface.handle(off) === off)
        XCTAssertEqual(rig.model.viewport.scale, 1.5)
    }

    func testCommandScrollZoomsAtThePointerForBothPreferences() async throws {
        let rig = try await rig(), point = CGPoint(x: 330, y: 40)
        for inverted in [false, true] {
            for precise in [false, true] {
                rig.model.fit()
                let anchor = MapZoom.content(point, in: rig.model.viewport)
                XCTAssertNil(rig.surface.handle(event(rig, .scrollWheel, at: point) {
                    $0.modifiers = .command; $0.inverted = inverted; $0.precise = precise; $0.delta.height = inverted ? -10 : 10 }))
                XCTAssertGreaterThan(rig.model.viewport.scale, 1); assertClose(MapZoom.content(point, in: rig.model.viewport), anchor)
            }
        }
    }

    func testPlainScrollFollowsDeliveredDeltas() async throws {
        let tall = try await rig(height: 900), point = CGPoint(x: 200, y: 150)
        // At fit the whole map shows; at natural size it is three panels tall and scrolls.
        for inverted in [false, true] {
            tall.model.fit(); tall.model.zoom(by: 3, at: point)
            XCTAssertNil(tall.surface.handle(event(tall, .scrollWheel, at: point) { $0.delta = CGSize(width: 25, height: 30); $0.inverted = inverted }))
            XCTAssertEqual(tall.model.viewport.offset.width, 25, accuracy: 0.01, "Zoomed in, it scrolls sideways too")
            XCTAssertEqual(tall.model.viewport.offset.height, -270, accuracy: 0.01, "The preference is never applied twice")
        }
        tall.model.fit(); tall.model.zoom(by: 3, at: point)
        tall.surface.handle(event(tall, .scrollWheel, at: point) { $0.delta.height = -3; $0.precise = false })
        XCTAssertEqual(tall.model.viewport.offset.height, -330, accuracy: 0.01, "A line wheel moves by lines")
        let short = try await rig()
        let pass = event(short, .scrollWheel, at: point) { $0.delta.height = 30 }
        XCTAssertTrue(short.surface.handle(pass) === pass, "Nothing to scroll: the page behind gets it")
        short.model.zoom(by: 2, at: point)
        let offset = short.model.viewport.offset
        XCTAssertNil(short.surface.handle(event(short, .scrollWheel, at: point) { $0.delta = CGSize(width: 12, height: -14) }))
        XCTAssertEqual(short.model.viewport.offset, CGSize(width: offset.width + 12, height: offset.height - 14))
    }

    func testOneScrollGestureKeepsOneMeaning() async throws {
        let rig = try await rig(height: 900), point = CGPoint(x: 200, y: 150)
        rig.surface.handle(event(rig, .scrollWheel, at: point) { $0.gesture = .began; $0.modifiers = .command; $0.delta.height = 10 })
        let zoomed = rig.model.viewport
        XCTAssertNil(rig.surface.handle(event(rig, .scrollWheel, at: point) { $0.momentum = .changed; $0.delta.height = 40 }))
        XCTAssertEqual(rig.model.viewport, zoomed, "Momentum after a zoom neither zooms nor pans")
        rig.surface.handle(event(rig, .scrollWheel, at: CGPoint(x: -5, y: 0)) { $0.gesture = .began })
        let drifted = event(rig, .scrollWheel, at: point) { $0.gesture = .changed; $0.delta.height = 40 }
        XCTAssertTrue(rig.surface.handle(drifted) === drifted, "A scroll that began elsewhere stays there")
        XCTAssertEqual(rig.model.viewport, zoomed)
    }

    func testSingleClickReachesTheButtonBeneathAtFitAndZoomed() async throws {
        let rig = try await rig()
        XCTAssertNil(rig.surface.hitTest(CGPoint(x: 100, y: 60)), "Never hit")
        try await click(rig, CGPoint(x: 100, y: 60))
        XCTAssertEqual(rig.clicks.nodes, ["a"])
        rig.model.zoom(by: 2, at: .zero); try await settle(rig.window)
        try await click(rig, CGPoint(x: 290, y: 95))
        XCTAssertEqual(rig.clicks.nodes, ["a", "a"], "The button is hit where it is drawn")
        try await click(rig, CGPoint(x: 100, y: 60))
        XCTAssertEqual(rig.clicks.nodes, ["a", "a"], "and not where it was")
    }

    func testDragPansWhenZoomedAndNeverClicks() async throws {
        let rig = try await rig()
        rig.model.zoom(by: 2, at: CGPoint(x: 60, y: 40)); try await settle(rig.window)
        let at = CGPoint(x: 100, y: 60).applying(rig.model.viewport.transform), start = rig.model.viewport.offset
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(at))
        send(rig, try mouse(rig, .leftMouseDown, at))
        for step in 1...6 {
            send(rig, try mouse(rig, .leftMouseDragged, CGPoint(x: at.x + CGFloat(step * 6), y: at.y + CGFloat(step * 4))))
            try await settle(rig.window)
        }
        XCTAssertEqual(rig.model.viewport.offset.width, start.width + 36, accuracy: 0.001)
        XCTAssertEqual(rig.model.viewport.offset.height, start.height + 24, accuracy: 0.001)
        let end = CGPoint(x: at.x + 36, y: at.y + 24)
        XCTAssertEqual(rig.model.state.job(at: end)?.id, "a", "Still over the button it was pressed on")
        send(rig, try mouse(rig, .leftMouseUp, end)); try await settle(rig.window)
        XCTAssertEqual(rig.clicks.nodes, [])
        try await click(rig, end)
        XCTAssertEqual(rig.clicks.nodes, ["a"], "and the next click works")
    }

    func testDragPansAtFitFromFirstOpenAndNeverClicks() async throws {
        let rig = try await rig()
        XCTAssertEqual(rig.model.state.choice, .fit); XCTAssertFalse(rig.model.state.isZoomed)
        // On empty map and on a node alike, at the zoom the map opens at.
        for (start, moved) in [(CGPoint(x: 20, y: 280), CGSize(width: 40, height: -30)), (CGPoint(x: 100, y: 60), CGSize(width: 30, height: 20))] {
            rig.model.fit(); try await settle(rig.window)
            let before = rig.model.viewport.offset
            send(rig, try mouse(rig, .leftMouseDown, start))
            for step in 1...5 {
                let at = CGPoint(x: start.x + moved.width * CGFloat(step) / 5, y: start.y + moved.height * CGFloat(step) / 5)
                send(rig, try mouse(rig, .leftMouseDragged, at)); try await settle(rig.window)
            }
            send(rig, try mouse(rig, .leftMouseUp, CGPoint(x: start.x + moved.width, y: start.y + moved.height))); try await settle(rig.window)
            XCTAssertEqual(rig.model.viewport.offset.width, before.width + moved.width, accuracy: 0.001)
            XCTAssertEqual(rig.model.viewport.offset.height, before.height + moved.height, accuracy: 0.001)
            XCTAssertEqual(rig.model.state.choice, .free)
        }
        XCTAssertEqual(rig.clicks.nodes, [], "A drag that started on a node did not click it")
        try await click(rig, CGPoint(x: 100, y: 60).applying(rig.model.viewport.transform))
        XCTAssertEqual(rig.clicks.nodes, ["a"], "A click at the panned position selects the node drawn there")
        // A pinch zooms straight from Fit.
        rig.model.fit(); try await settle(rig.window)
        XCTAssertNil(rig.surface.handle(event(rig, .magnify, at: CGPoint(x: 200, y: 150)) { $0.pinch = 0.25 }))
        XCTAssertEqual(rig.model.viewport.scale, 1.25, accuracy: 0.001)
    }

    func testDoubleClickFocusesAJobOnly() async throws {
        let rig = try await rig(), job = CGPoint(x: 100, y: 60)
        try await click(rig, job)
        XCTAssertFalse(send(rig, try mouse(rig, .leftMouseDown, job, clicks: 2)))
        XCTAssertFalse(send(rig, try mouse(rig, .leftMouseUp, job, clicks: 2)))
        XCTAssertEqual(rig.model.state.choice, .focused("a")); XCTAssertEqual(rig.clicks.focused, ["a"])
        XCTAssertEqual(rig.clicks.nodes, ["a"], "The second click is the focus, not another click")
        rig.model.fit()
        XCTAssertTrue(send(rig, try mouse(rig, .leftMouseDown, CGPoint(x: 200, y: 150), clicks: 2)))
        send(rig, try mouse(rig, .leftMouseUp, CGPoint(x: 200, y: 150), clicks: 2))
        XCTAssertEqual(rig.model.state.choice, .fit)
    }

    func testKeysWorkOnlyWhenTheMapHasFocus() async throws {
        let rig = try await rig()
        rig.window.makeFirstResponder(nil)
        XCTAssertNotNil(rig.surface.handle(try key(rig, 24, "=", .command)), "Not while focus is elsewhere")
        XCTAssertEqual(rig.model.viewport.scale, 1)
        send(rig, try mouse(rig, .leftMouseDown, CGPoint(x: 20, y: 280))); send(rig, try mouse(rig, .leftMouseUp, CGPoint(x: 20, y: 280)))
        XCTAssertTrue(rig.window.firstResponder === rig.surface, "\(String(describing: rig.window.firstResponder))")
        XCTAssertNotNil(rig.surface.handle(try key(rig, 124)), "Arrows are not ours at fit"); XCTAssertEqual(rig.clicks.keys, 1)
        XCTAssertNotNil(rig.surface.handle(try key(rig, 53)), "Nor is Esc at fit")
        XCTAssertNil(rig.surface.handle(try key(rig, 24, "=", .command))); XCTAssertEqual(rig.model.viewport.scale, 1.25)
        XCTAssertNil(rig.surface.handle(try key(rig, 24, "+", [.command, .shift]))); XCTAssertEqual(rig.model.viewport.scale, 1.5625)
        XCTAssertNil(rig.surface.handle(try key(rig, 27, "-", .command))); XCTAssertEqual(rig.model.viewport.scale, 1.25)
        rig.model.zoomIn()
        let start = rig.model.viewport.offset
        for (code, dx, dy) in [(UInt16(123), 60, 0), (124, -60, 0), (126, 0, 60), (125, 0, -60)] as [(UInt16, CGFloat, CGFloat)] {
            let from = rig.model.viewport.offset
            XCTAssertNil(rig.surface.handle(try key(rig, code, "", [.numericPad, .function])))
            XCTAssertEqual(rig.model.viewport.offset.width, from.width + dx, accuracy: 0.001); XCTAssertEqual(rig.model.viewport.offset.height, from.height + dy, accuracy: 0.001)
        }
        XCTAssertEqual(rig.model.viewport.offset.width, start.width, accuracy: 0.001)
        XCTAssertNil(rig.surface.handle(try key(rig, 53))); XCTAssertEqual(rig.model.state.choice, .fit)
        rig.model.zoomIn(); XCTAssertNil(rig.surface.handle(try key(rig, 29, "0", .command))); XCTAssertEqual(rig.model.state.choice, .fit)
        XCTAssertNotNil(rig.surface.handle(try key(rig, 8, "c", .command)), "Other shortcuts pass")
        // Typing inside the map's own bounds is still typing.
        let text = NSTextView(frame: CGRect(x: 20, y: 20, width: 100, height: 30)); rig.host.addSubview(text)
        XCTAssertTrue(rig.window.makeFirstResponder(text))
        XCTAssertNotNil(rig.surface.handle(try key(rig, 24, "=", .command))); XCTAssertEqual(rig.model.viewport.scale, 1)
    }

    func testMonitorIsInstalledForTheWindowsLifeOnly() async throws {
        let rig = try await rig()
        let event = try key(rig, 24, "=", .command)
        rig.window.makeFirstResponder(rig.surface)
        NSApp.sendEvent(event)
        XCTAssertEqual(rig.model.viewport.scale, 1.25, "The real monitor delivers")
        rig.window.contentView = nil
        NSApp.sendEvent(event)
        XCTAssertEqual(rig.model.viewport.scale, 1.25)
    }

    func testControlsAreLabelledSpeakTheZoomAndKeepTheirClicks() async throws {
        let rig = try await rig()
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func walk(_ object: AnyObject, _ depth: Int = 0) -> [AnyObject] {
            depth > 40 ? [] : [object] + (object.accessibilityChildren?() ?? []).flatMap { walk($0 as AnyObject, depth + 1) }
        }
        func control(_ label: String) throws -> AnyObject { try XCTUnwrap(walk(rig.host).first { $0.accessibilityLabel?() == label }, label) }
        func value(_ label: String) throws -> String? { try control(label).perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String }
        for label in ["Zoom out", "Fit", "Zoom in"] { XCTAssertEqual(try value(label), "100 percent", label) }
        _ = try control("Map zoom")
        XCTAssertTrue(try control("Zoom in").accessibilityPerformPress?() == true); try await settle(rig.window)
        XCTAssertEqual(rig.model.viewport.scale, 1.25); XCTAssertEqual(try value("Zoom in"), "125 percent")
        XCTAssertTrue(try control("Zoom out").accessibilityPerformPress?() == true); try await settle(rig.window)
        XCTAssertEqual(rig.model.viewport.scale, 1)
        rig.model.zoomIn(); try await settle(rig.window)
        XCTAssertTrue(try control("Fit").accessibilityPerformPress?() == true); XCTAssertEqual(rig.model.state.choice, .fit)
        try await settle(rig.window)
        let marker = try XCTUnwrap(rig.model.controls)
        let box = rig.surface.convert(marker.bounds, from: marker)
        XCTAssertTrue(CGRect(x: 250, y: 0, width: 150, height: 50).contains(box), "\(box)"); XCTAssertGreaterThanOrEqual(box.width, 84)
        // Real clicks, twice quickly, with a job underneath the plus.
        let plus = CGPoint(x: box.maxX - 14, y: box.midY)
        rig.model.update(geometry: map(jobs: [node("under", 350, 22)]), size: size)
        for count in 1...2 { send(rig, try mouse(rig, .leftMouseDown, plus, clicks: count)); send(rig, try mouse(rig, .leftMouseUp, plus, clicks: count)); try await settle(rig.window) }
        XCTAssertEqual(rig.model.viewport.scale, 1.5625, accuracy: 0.0001); XCTAssertEqual(rig.clicks.focused, [])
    }

    func testStageFollowsResizeAndGeometry() async throws {
        let rig = try await rig()
        rig.model.zoom(by: 2, at: .zero); try await settle(rig.window)
        rig.window.setContentSize(CGSize(width: 500, height: 320)); try await settle(rig.window)
        XCTAssertEqual(rig.model.state.size, CGSize(width: 500, height: 320)); XCTAssertEqual(rig.model.state.choice, .fit)
        XCTAssertEqual(rig.model.viewport, MapViewport(scale: 1, offset: CGSize(width: 50, height: 10)))
    }
}
