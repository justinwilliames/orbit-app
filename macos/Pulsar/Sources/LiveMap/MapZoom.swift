import AppKit
import SwiftUI

/// Every zoom and pan decision, as pure functions. Screen = content * scale + offset.
enum MapZoom {
    static let minimum: CGFloat = 1, maximum: CGFloat = 3, step: CGFloat = 1.25, arrowStep: CGFloat = 60
    /// How much of the viewport a focused node may fill.
    static let focusFill: CGFloat = 0.7
    /// A drag or pinch may carry the content this far past its edges, as a share of the viewport,
    /// so the map moves at Fit too. Fit, focus and resizes stay tight.
    static let slack: CGFloat = 0.5

    /// The smallest scale anything may reach: the whole map in view, never smaller than this.
    static let least: CGFloat = 0.05
    /// The scale that shows the whole map in the panel: 1 when it already fits, less when it does not.
    static func fitScale(content: CGSize, size: CGSize) -> CGFloat {
        guard content.width > 0, content.height > 0, size.width > 0, size.height > 0 else { return minimum }
        let scale = min(minimum, size.width / content.width, size.height / content.height)
        return scale.isFinite ? max(least, scale) : minimum
    }
    /// `floor` is where zooming out stops: at least as far out as the whole map needs.
    static func clampScale(_ scale: CGFloat, floor: CGFloat = minimum) -> CGFloat {
        let floor = min(minimum, max(least, floor))
        return scale.isFinite ? min(maximum, max(floor, scale)) : floor
    }
    static func content(_ point: CGPoint, in viewport: MapViewport) -> CGPoint {
        CGPoint(x: (point.x - viewport.offset.width) / viewport.scale, y: (point.y - viewport.offset.height) / viewport.scale)
    }
    /// Content larger than the viewport covers it edge to edge; smaller content sits centred.
    /// With slack, either may move that share of the viewport further each way.
    static func clamp(_ viewport: MapViewport, content: CGSize, size: CGSize, slack: CGFloat = 0) -> MapViewport {
        let scale = clampScale(viewport.scale, floor: fitScale(content: content, size: size))
        func axis(_ offset: CGFloat, _ length: CGFloat, _ room: CGFloat) -> CGFloat {
            // Content bigger than the view stops at its own edges; smaller content may still be nudged.
            let extent = length * scale, give = extent > room ? 0 : max(0, room * slack)
            let low = extent <= room ? (room - extent) / 2 : room - extent
            let high = extent <= room ? low : 0
            return min(high + give, max(low - give, offset.isFinite ? offset : 0))
        }
        return MapViewport(scale: scale, offset: CGSize(width: axis(viewport.offset.width, content.width, size.width),
                                                        height: axis(viewport.offset.height, content.height, size.height)))
    }
    static func centred(on point: CGPoint, scale: CGFloat, content: CGSize, size: CGSize, slack: CGFloat = 0) -> MapViewport {
        let scale = clampScale(scale, floor: fitScale(content: content, size: size))
        return clamp(MapViewport(scale: scale, offset: CGSize(width: size.width / 2 - point.x * scale, height: size.height / 2 - point.y * scale)),
                     content: content, size: size, slack: slack)
    }
    /// The content under `point` stays under it, except where that would show past an edge.
    static func zoom(_ viewport: MapViewport, by factor: CGFloat, at point: CGPoint, content: CGSize, size: CGSize) -> MapViewport {
        guard factor.isFinite, factor > 0 else { return viewport }
        let anchor = Self.content(point, in: viewport), scale = clampScale(viewport.scale * factor, floor: fitScale(content: content, size: size))
        guard scale != viewport.scale else { return viewport }
        return clamp(MapViewport(scale: scale, offset: CGSize(width: point.x - anchor.x * scale, height: point.y - anchor.y * scale)),
                     content: content, size: size, slack: slack)
    }
    static func pan(_ viewport: MapViewport, by delta: CGSize, content: CGSize, size: CGSize) -> MapViewport {
        clamp(MapViewport(scale: viewport.scale, offset: CGSize(width: viewport.offset.width + delta.width, height: viewport.offset.height + delta.height)),
              content: content, size: size, slack: slack)
    }
    /// Fit shows the whole map, scaled down when it is bigger than the panel, with Pulsar in the middle.
    static func fit(_ geometry: MapGeometry, size: CGSize) -> MapViewport {
        let middle = geometry.nodes.first { $0.id == MapGeometry.pulsarID }?.centre
            ?? CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2)
        return centred(on: middle, scale: fitScale(content: geometry.size, size: size), content: geometry.size, size: size)
    }
    static func focus(_ frame: CGRect, content: CGSize, size: CGSize) -> MapViewport {
        let scale = min(size.width * focusFill / max(1, frame.width), size.height * focusFill / max(1, frame.height))
        return centred(on: CGPoint(x: frame.midX, y: frame.midY), scale: scale, content: content, size: size)
    }
}

/// The viewport, why it is where it is, and what it was worked out against.
struct MapZoomState: Equatable {
    enum Choice: Equatable { case fit, free, focused(String) }
    var viewport = MapViewport()
    var choice = Choice.fit
    var geometry = MapGeometry()
    var size = CGSize.zero

    /// The scale at which the whole map is in view.
    var fitScale: CGFloat { MapZoom.fitScale(content: geometry.size, size: size) }
    /// Closer in than the whole map: zooming out still has somewhere to go.
    var isZoomed: Bool { viewport.scale > fitScale + 0.0005 }
    var canPan: Bool { isZoomed || canPanAcross || geometry.size.height * viewport.scale > size.height + 1 }
    /// The map as drawn is wider than the panel: it scrolls sideways as well.
    var canPanAcross: Bool { isZoomed || geometry.size.width * viewport.scale > size.width + 1 }
    /// At fit, a map taller than the panel with work under its lower edge.
    var hasMoreBelow: Bool { !isZoomed && viewport.offset.height + geometry.size.height * viewport.scale > size.height + 1 }
    var percent: Int { Int((viewport.scale * 100).rounded()) }
    private var middle: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }
    private var focusedNode: MapGeometry.Node? {
        guard case .focused(let id) = choice else { return nil }
        return geometry.nodes.first { $0.id == id }
    }

    func job(at point: CGPoint) -> MapGeometry.Node? {
        let at = MapZoom.content(point, in: viewport)
        return geometry.nodes.last { node in
            node.kind == .job && (node.frame.contains(at) || hypot(at.x - node.centre.x, at.y - node.centre.y) <= node.radius)
        }
    }
    func fitted() -> Self {
        var next = self
        next.choice = .fit; next.viewport = MapZoom.fit(geometry, size: size)
        return next
    }
    func focused(on id: String) -> Self {
        guard let node = geometry.nodes.first(where: { $0.id == id }) else { return self }
        var next = self
        next.choice = .focused(id); next.viewport = MapZoom.focus(node.frame, content: geometry.size, size: size)
        return next
    }
    func zoomed(by factor: CGFloat, at point: CGPoint) -> Self {
        moved(to: MapZoom.zoom(viewport, by: factor, at: point, content: geometry.size, size: size))
    }
    /// Buttons and keys zoom about the middle, or about the focused node, which stays focused.
    func stepped(by factor: CGFloat) -> Self {
        guard let node = focusedNode else { return zoomed(by: factor, at: middle) }
        var next = self
        next.viewport = MapZoom.centred(on: CGPoint(x: node.frame.midX, y: node.frame.midY),
            scale: viewport.scale * factor, content: geometry.size, size: size)
        return next.isZoomed ? next : moved(to: next.viewport)
    }
    func panned(by delta: CGSize) -> Self {
        moved(to: MapZoom.pan(viewport, by: delta, content: geometry.size, size: size))
    }
    private func moved(to viewport: MapViewport) -> Self {
        guard viewport != self.viewport else { return self }
        var next = self
        next.viewport = viewport
        next.choice = viewport == MapZoom.fit(geometry, size: size) ? .fit : .free
        return next
    }
    /// A resize fits. New geometry keeps fit fitted, a focused node focused, and otherwise
    /// keeps the content point at the viewport's centre where it was.
    func updated(geometry: MapGeometry, size: CGSize) -> Self {
        guard geometry != self.geometry || size != self.size else { return self }
        var next = self
        next.geometry = geometry; next.size = size
        if size != self.size { return next.fitted() }
        switch choice {
        case .fit: return next.fitted()
        case .focused:
            if let node = next.focusedNode {
                next.viewport = MapZoom.centred(on: CGPoint(x: node.frame.midX, y: node.frame.midY),
                    scale: viewport.scale, content: geometry.size, size: size)
                return next
            }
            next.choice = .free
            fallthrough
        case .free:
            // Where the user moved it stays reachable: the same give as the drag that put it there.
            next.viewport = MapZoom.centred(on: MapZoom.content(middle, in: viewport), scale: viewport.scale, content: geometry.size, size: size, slack: MapZoom.slack)
            return next
        }
    }
}

@MainActor
final class MapZoomModel: ObservableObject {
    @Published private(set) var state = MapZoomState()
    /// Marks where the controls are, so the surface leaves clicks on them alone.
    fileprivate(set) weak var controls: NSView?
    var viewport: MapViewport { state.viewport }

    func update(geometry: MapGeometry, size: CGSize) { set(state.updated(geometry: geometry, size: size)) }
    func zoom(by factor: CGFloat, at point: CGPoint) { set(state.zoomed(by: factor, at: point)) }
    func pan(by delta: CGSize) { set(state.panned(by: delta)) }
    func zoomIn() { set(state.stepped(by: MapZoom.step)) }
    func zoomOut() { set(state.stepped(by: 1 / MapZoom.step)) }
    func fit() { set(state.fitted()) }
    func focus(_ id: String) { set(state.focused(on: id)) }
    /// Nothing is published when nothing changed, so a still map stays still.
    private func set(_ next: MapZoomState) { if next != state { state = next } }
}

/// The event surface. It lies over the map but is never hit, so clicks, hover and focus reach
/// the buttons underneath; a window monitor reads only the gestures it owns.
struct MapZoomSurface: NSViewRepresentable {
    @ObservedObject var model: MapZoomModel
    var enabled = true
    /// After a double-click focuses a job, e.g. to close details its first click opened.
    var focused: (String) -> Void = { _ in }
    /// Keys the zoom does not use.
    var key: (NSEvent) -> Bool = { _ in false }

    func makeNSView(context: Context) -> SurfaceView { let view = SurfaceView(); updateNSView(view, context: context); return view }
    func updateNSView(_ view: SurfaceView, context: Context) { view.surface = self }
    static func dismantleNSView(_ view: SurfaceView, coordinator: ()) { view.stop() }

    final class SurfaceView: NSView {
        var surface: MapZoomSurface?
        private var monitor: Any?
        private enum Press { case none, pending, dragging, swallowed }
        private var press = Press.none
        private var last = CGPoint.zero
        private var scroll: (owned: Bool, zooms: Bool) = (false, false)
        private var focusByPointer = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { surface?.enabled == true }
        override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 3, dy: 3) }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 8, yRadius: 8).fill() }
        override func becomeFirstResponder() -> Bool {
            // Tabbing in shows where the keys go; a click already knows.
            focusRingType = focusByPointer ? .none : .exterior
            return super.becomeFirstResponder()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                MainActor.assumeIsolated { self.map { $0.handle(event) } ?? event }
            }
        }
        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil; press = .none; scroll = (false, false)
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
        override func keyDown(with event: NSEvent) { if handleKey(event) != nil { super.keyDown(with: event) } }

        /// The event to deliver onwards; nil when the map used it.
        @discardableResult
        func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, surface?.enabled == true, !isHiddenOrHasHiddenAncestor else { press = .none; return event }
            switch event.type {
            case .magnify: return handleMagnify(event)
            case .scrollWheel: return handleScroll(event)
            case .leftMouseDown: return handleDown(event)
            case .leftMouseDragged: return handleDrag(event)
            case .leftMouseUp: return handleUp(event)
            case .keyDown: return ownsKeys(window.firstResponder) ? handleKey(event) : event
            default: return event
            }
        }
        /// The pointer in viewport points, or nil off the map or on the controls.
        private func pointer(_ event: NSEvent) -> CGPoint? {
            let point = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(point) else { return nil }
            if let controls = surface?.model.controls, controls.window === window,
               controls.convert(controls.bounds, to: nil).contains(event.locationInWindow) { return nil }
            return point
        }
        private func handleMagnify(_ event: NSEvent) -> NSEvent? {
            guard let model = surface?.model, let point = pointer(event) else { return event }
            model.zoom(by: 1 + event.magnification, at: point)
            return nil
        }
        private func handleScroll(_ event: NSEvent) -> NSEvent? {
            guard let model = surface?.model else { return event }
            let point = pointer(event)
            // One gesture keeps one meaning, even if Command is released or the pointer leaves during momentum.
            if event.phase.contains(.began) || event.phase.contains(.mayBegin) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
                let zooms = event.modifierFlags.contains(.command)
                scroll = (point != nil && (zooms || model.state.canPan), zooms)
            }
            guard scroll.owned else { return event }
            if scroll.zooms {
                guard event.momentumPhase.isEmpty, let point else { return nil }
                // Zoom follows the physical wheel, whatever the scrolling preference.
                let up = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
                model.zoom(by: exp(up * (event.hasPreciseScrollingDeltas ? 0.006 : 0.035)), at: point)
            } else {
                // AppKit has already applied the natural-scrolling preference; in a flipped view
                // the delivered deltas are the content's displacement. Line wheels count lines.
                let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
                model.pan(by: CGSize(width: model.state.canPanAcross ? event.scrollingDeltaX * unit : 0, height: event.scrollingDeltaY * unit))
            }
            return nil
        }
        private func handleDown(_ event: NSEvent) -> NSEvent? {
            press = .none
            guard let model = surface?.model, let point = pointer(event) else { return event }
            focusByPointer = true; window?.makeFirstResponder(self); focusByPointer = false
            if event.clickCount == 2, let job = model.state.job(at: point) {
                press = .swallowed
                model.focus(job.id); surface?.focused(job.id)
                return nil
            }
            // A drag pans at any zoom, Fit included; a press that never moves stays a click.
            press = .pending; last = point
            return event
        }
        private func handleDrag(_ event: NSEvent) -> NSEvent? {
            guard let model = surface?.model else { return event }
            let point = convert(event.locationInWindow, from: nil)
            switch press {
            case .none: return event
            case .swallowed: return nil
            case .pending:
                guard hypot(point.x - last.x, point.y - last.y) >= 4 else { return event }
                press = .dragging
                model.pan(by: CGSize(width: point.x - last.x, height: point.y - last.y)); last = point
                // A button that was pressed must see the pointer leave, or the drag would click it.
                return away(event)
            case .dragging:
                model.pan(by: CGSize(width: point.x - last.x, height: point.y - last.y)); last = point
                return nil
            }
        }
        private func handleUp(_ event: NSEvent) -> NSEvent? {
            defer { press = .none }
            switch press {
            case .none, .pending: return event
            case .swallowed: return nil
            case .dragging: return away(event)
            }
        }
        private func away(_ event: NSEvent) -> NSEvent? {
            NSEvent.mouseEvent(with: event.type, location: CGPoint(x: -100_000, y: -100_000), modifierFlags: event.modifierFlags,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber,
                clickCount: event.clickCount, pressure: event.pressure)
        }
        /// Keys work while the focus is on the map or something inside it, never from elsewhere
        /// in the window and never while typing.
        private func ownsKeys(_ responder: NSResponder?) -> Bool {
            if responder === self { return true }
            guard let view = responder as? NSView, !(view is NSText) else { return false }
            return bounds.insetBy(dx: -1, dy: -1).contains(convert(view.bounds, from: view))
        }
        private func handleKey(_ event: NSEvent) -> NSEvent? {
            guard let surface, surface.enabled else { return event }
            let model = surface.model, flags = event.modifierFlags.intersection([.command, .option, .control])
            if flags == .command {
                switch event.charactersIgnoringModifiers {
                case "+", "=": model.zoomIn(); return nil
                case "-", "_": model.zoomOut(); return nil
                case "0": model.fit(); return nil
                default: break
                }
            } else if flags.isEmpty {
                let step = MapZoom.arrowStep
                switch event.keyCode {
                case 53 where model.state.choice != .fit: model.fit(); return nil
                case 123 where model.state.canPanAcross: model.pan(by: CGSize(width: step, height: 0)); return nil
                case 124 where model.state.canPanAcross: model.pan(by: CGSize(width: -step, height: 0)); return nil
                case 125 where model.state.canPan: model.pan(by: CGSize(width: 0, height: -step)); return nil
                case 126 where model.state.canPan: model.pan(by: CGSize(width: 0, height: step)); return nil
                default: break
                }
            }
            return surface.key(event) ? nil : event
        }
    }
}

/// Minus, fit, plus.
struct MapZoomControls: View {
    @ObservedObject var model: MapZoomModel
    var body: some View {
        HStack(spacing: 0) {
            EventButton(id: "MapZoom.out", surface: "map", action: model.zoomOut) { icon("minus") }
                .help("Zoom out").accessibilityLabel("Zoom out").disabled(!model.state.isZoomed)
            EventButton(id: "MapZoom.fit", surface: "map", action: model.fit) { icon("scope") }
                .help("Fit").accessibilityLabel("Fit").disabled(model.state.choice == .fit)
            EventButton(id: "MapZoom.in", surface: "map", action: model.zoomIn) { icon("plus") }
                .help("Zoom in").accessibilityLabel("Zoom in").disabled(model.state.viewport.scale >= MapZoom.maximum)
        }
        .buttonStyle(GhostButtonStyle())
        .accessibilityValue("\(model.state.percent) percent")
        .background(DesignTokens.raised.opacity(0.8), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .background(MapZoomControlsMarker(model: model).accessibilityHidden(true))
        .accessibilityElement(children: .contain).accessibilityLabel("Map zoom")
    }
    private func icon(_ name: String) -> some View { Image(systemName: name).font(DesignTokens.Typography.system(11, weight: .medium)) }
}

private struct MapZoomControlsMarker: NSViewRepresentable {
    let model: MapZoomModel
    func makeNSView(context: Context) -> Marker { let view = Marker(); model.controls = view; return view }
    func updateNSView(_ view: Marker, context: Context) { model.controls = view }
    final class Marker: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
}

/// The whole assembly: content drawn at `geometry.size` in content points, transformed,
/// with the surface and controls over it.
struct MapZoomStage<Content: View>: View {
    @ObservedObject var model: MapZoomModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let geometry: MapGeometry
    var enabled = true
    /// False when the owner places the controls itself, off the content.
    var controls = true
    var focused: (String) -> Void = { _ in }
    var key: (NSEvent) -> Bool = { _ in false }
    @ViewBuilder var content: Content
    var body: some View {
        GeometryReader { proxy in
            // Drawn from this pass's geometry, so a change never shows one frame of the old view.
            let viewport = model.state.updated(geometry: geometry, size: proxy.size).viewport
            content
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .scaleEffect(viewport.scale, anchor: .topLeading)
                .offset(viewport.offset)
                // While it fits by itself, the map eases out as agents arrive and back in as they leave.
                // A hand on the map stops that, so a drag or pinch is never chased.
                .animation(model.state.choice == .fit && !reduceMotion ? .easeInOut(duration: 0.35) : nil, value: viewport)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                .clipped().contentShape(Rectangle())
                .background { MapZoomSharpener(scale: viewport.scale).accessibilityHidden(true) }
                .overlay { MapZoomSurface(model: model, enabled: enabled, focused: focused, key: key).accessibilityHidden(true) }
                .overlay(alignment: .topTrailing) { if controls { MapZoomControls(model: model).padding(DesignTokens.Space.sm) } }
                .onChange(of: geometry, initial: true) { _, next in model.update(geometry: next, size: proxy.size) }
                .onChange(of: proxy.size) { _, next in model.update(geometry: geometry, size: next) }
        }
    }
}

/// SwiftUI rasterises words at the window's scale and stretches that picture when it is scaled up.
/// While the map is zoomed this asks those layers for the pixels they are shown at. It watches the
/// main run loop only while zoomed, looks only after a pass that did something, and touches only
/// layers that are scaled and drawn (never images, which carry their own pixels, or shapes).
struct MapZoomSharpener: NSViewRepresentable {
    let scale: CGFloat
    func makeNSView(context: Context) -> SharpenerView { SharpenerView() }
    func updateNSView(_ view: SharpenerView, context: Context) { view.scale = scale }
    static func dismantleNSView(_ view: SharpenerView, coordinator: ()) { view.stop() }

    final class SharpenerView: NSView {
        var scale: CGFloat = 1 { didSet { if scale != oldValue { follow() } } }
        private var observer: CFRunLoopObserver?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); follow() }
        override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); if observer != nil { sharpen() } }
        deinit { if let observer { CFRunLoopObserverInvalidate(observer) } }
        func stop() {
            if let observer { CFRunLoopObserverInvalidate(observer) }
            observer = nil
        }
        private func follow() {
            guard window != nil else { stop(); return }
            guard observer == nil, scale > 1.0005 else { return }
            // Just after Core Animation's own commit, where SwiftUI's new layers first exist.
            let next = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.sharpen() }
            }
            observer = next
            CFRunLoopAddObserver(CFRunLoopGetMain(), next, .commonModes)
        }
        /// SwiftUI's view around the map: the nearest hosting view.
        private var host: NSView? {
            var view = superview
            while let here = view {
                var kind: AnyClass? = type(of: here)
                while let k = kind { if NSStringFromClass(k).contains("NSHostingView") { return here }; kind = class_getSuperclass(k) }
                view = here.superview
            }
            return nil
        }
        private func sharpen() {
            guard let window, let root = host?.layer else { return }
            let backing = window.backingScaleFactor, wanted = backing * scale.rounded(.up)
            var changed = false
            func visit(_ layer: CALayer, _ outer: CGFloat) {
                let shown = outer * abs(layer.transform.m11)
                if let contents = layer.contents, !(layer is CAShapeLayer), CFGetTypeID(contents as CFTypeRef) != CGImage.typeID {
                    let pixels = shown > 1.0005 ? wanted : backing
                    // Raised for a scaled layer, put back for one that no longer is. Never below the window's own.
                    if layer.contentsScale >= backing, layer.contentsScale != pixels {
                        layer.contentsScale = pixels; layer.setNeedsDisplay(); changed = true
                    }
                }
                layer.sublayers?.forEach { visit($0, shown) }
            }
            visit(root, 1)
            if changed { CATransaction.flush() }
            if scale <= 1.0005, !changed { stop() }
        }
    }
}
