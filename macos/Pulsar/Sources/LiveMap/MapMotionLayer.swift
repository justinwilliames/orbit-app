import AppKit
import QuartzCore
import SwiftUI

/// What is happening on the map, drawn over it by Core Animation. Every animation is finite and
/// starts from a real event: no timer, display link, repeat or idle movement. Takes no clicks.
struct MapMotionLayer: NSViewRepresentable {
    let geometry: MapGeometry
    var categories: [String: String] = [:]
    let viewport: MapViewport
    /// Recent events. Each id plays once; ones already present at mount or while hidden never play.
    let events: [MapEvent]
    /// Node id of whoever is speaking.
    let speaker: String?
    let visible: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> MapMotionSurface { MapMotionSurface() }
    func updateNSView(_ view: MapMotionSurface, context: Context) {
        view.categories = categories
        view.update(geometry: geometry, viewport: viewport, events: events, speaker: speaker, visible: visible, reduceMotion: reduceMotion)
    }
    static func dismantleNSView(_ view: MapMotionSurface, coordinator: ()) { view.clear() }
}

final class MapMotionSurface: NSView {
    /// The concept's pulse is 1.0 to 1.5 s. One that waited its turn hurries.
    static let travel = 1.0, hurried = 0.7, flare = 0.4, fade = 0.4
    private static let rate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)

    private enum Direction { case down, up }
    private struct Pulse {
        let root: CALayer, lit: CAShapeLayer, arrival: CAShapeLayer?
        /// Comet parts with their delay behind the head.
        let parts: [(layer: CALayer, delay: Double)]
        let direction: Direction, begin: CFTimeInterval, duration: Double, target: String
        var edge: MapGeometry.Edge
    }
    private struct Waiting { var direction: Direction; var count: Int }
    private struct Effect { let layer: CALayer; let node: String }
    private final class Ending: NSObject, CAAnimationDelegate {
        private let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        func animationDidStop(_ anim: CAAnimation, finished flag: Bool) { action() }
    }

    private let canvas = CALayer()
    private let content = CALayer()
    private var geometry = MapGeometry()
    private var edges: [String: MapGeometry.Edge] = [:]
    private var nodes: [String: MapGeometry.Node] = [:]
    /// What just left, so a result from something already gone still has a line to travel.
    private var departed: [String: (node: MapGeometry.Node, edge: MapGeometry.Edge?, at: CFTimeInterval)] = [:]
    private var handled: [String: CFTimeInterval] = [:]
    private var pulses: [UUID: Pulse] = [:]
    private var busy: [String: UUID] = [:]
    private var waiting: [String: [Waiting]] = [:]
    private var effects: [UUID: Effect] = [:]
    private var recentCategories: [String: String] = [:]
    var categories: [String: String] = [:] {
        didSet {
            if categories != oldValue { speakerNode = nil }
            recentCategories.merge(oldValue) { _, latest in latest }
        }
    }
    private var speakerRing: CALayer?
    private var speaker: String?
    private var speakerNode: MapGeometry.Node?
    private var running = false
    private var theme: ColourTheme?
    private var last: (geometry: MapGeometry, viewport: MapViewport, events: [MapEvent], speaker: String?, visible: Bool, reduceMotion: Bool)?
    private var reduceMotion = false
    private(set) var pulsesStarted = 0

    /// The layers in use beyond the fixed pair. Zero when nothing happens and nobody speaks.
    var transientLayerCount: Int { func all(_ layer: CALayer) -> Int { (layer.sublayers ?? []).reduce(0) { $0 + 1 + all($1) } }; return all(content) }
    var animationKeys: [String] {
        func keys(_ layer: CALayer) -> [String] { (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap(keys) }
        return layer.map(keys) ?? []
    }
    var animationCount: Int {
        func count(_ layer: CALayer) -> Int { (layer.animationKeys()?.count ?? 0) + (layer.sublayers ?? []).reduce(0) { $0 + count($1) } }
        return layer.map(count) ?? 0
    }
    var travellingEdges: [String] { pulses.filter { busy[$0.value.edge.id] == $0.key }.map(\.value.edge.id) }
    /// Where each travelling pulse lands: the receiver of the message.
    var travellingTargets: [String] { pulses.filter { busy[$0.value.edge.id] == $0.key }.map(\.value.target) }
    var hasTravel: Bool { pulses.values.contains { !$0.parts.isEmpty } }
    var hasSpeakerRing: Bool { speakerRing != nil }
    func tint(onEdge edge: String) -> CGColor? { busy[edge].flatMap { pulses[$0]?.lit.strokeColor } }
    func start(onEdge edge: String) -> CGPoint? { travelPoints(edge).first }
    func end(onEdge edge: String) -> CGPoint? { travelPoints(edge).last }
    private func travelPoints(_ edge: String) -> [CGPoint] {
        guard let pulse = busy[edge].flatMap({ pulses[$0] }), let head = pulse.parts.first,
              let values = (head.layer.animation(forKey: "travel") as? CAKeyframeAnimation)?.values as? [NSValue] else { return [] }
        return values.map(\.pointValue)
    }
    /// Where a content point lands, in this view's coordinates.
    func viewPoint(_ point: CGPoint) -> CGPoint {
        guard let layer else { return point }
        return convertFromLayer(layer.convert(point, from: content))
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Adding and removing sublayers outside an update would otherwise animate by itself.
        let still: [String: CAAction] = ["sublayers": NSNull(), "position": NSNull(), "bounds": NSNull(), "transform": NSNull(),
                                         "onOrderIn": NSNull(), "onOrderOut": NSNull(), "geometryFlipped": NSNull()]
        for layer in [canvas, content] { layer.anchorPoint = .zero; layer.actions = still }
        canvas.masksToBounds = true
        canvas.addSublayer(content)
        layer?.addSublayer(canvas)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); place() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { clear() }
        // SwiftUI can hand over the drawing before there is a window to play it in.
        else if let last { update(geometry: last.geometry, viewport: last.viewport, events: last.events, speaker: last.speaker, visible: last.visible, reduceMotion: last.reduceMotion) }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard running else { return }
        stopMotion(); dropSpeaker(); showSpeaker(fading: false)
    }

    /// Back to nothing on screen and nothing running.
    func clear() {
        stopMotion(); dropSpeaker()
        departed.removeAll(); recentCategories.removeAll(); running = false
        geometry = MapGeometry(); edges = [:]; nodes = [:]
    }

    func update(geometry next: MapGeometry, viewport: MapViewport, events: [MapEvent], speaker: String?, visible: Bool, reduceMotion: Bool) {
        let now = CACurrentMediaTime()
        last = (geometry: next, viewport: viewport, events: events, speaker: speaker, visible: visible, reduceMotion: reduceMotion)
        let resuming = !running
        let fresh = events.filter { handled[$0.id] == nil }
        for event in events { handled[event.id] = now }
        handled = handled.filter { now - $0.value < 300 }
        guard visible, window != nil else { if running { clear() }; return }
        running = true
        if theme != ThemeStore.shared.selected { theme = ThemeStore.shared.selected; speakerNode = nil }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if reduceMotion != self.reduceMotion { self.reduceMotion = reduceMotion; stopMotion() }
        place()
        content.setAffineTransform(viewport.transform)
        var gone: [MapGeometry.Node] = []
        if next != geometry { gone = adopt(next, quiet: resuming, now: now) }
        if !resuming {
            let finished = Set(fresh.filter { $0.kind == .finished }.compactMap { edge($0.edge, now: now)?.to })
            for node in gone where !finished.contains(node.id) { leave(node) }
            for event in fresh { play(event, now: now) }
        }
        if speaker != self.speaker || speaker.flatMap({ nodes[$0] }) != speakerNode {
            let moved = speaker != nil && speaker == self.speaker && speakerRing != nil
            dropSpeaker(); self.speaker = speaker
            showSpeaker(fading: !moved)
        }
    }

    // MARK: Geometry

    /// SwiftUI's host and AppKit each decide whether layers run top down. Ours always does.
    private func place() {
        guard let layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        canvas.bounds = CGRect(origin: .zero, size: bounds.size)
        canvas.position = .zero
        let flip = !layer.contentsAreFlipped()
        if canvas.isGeometryFlipped != flip { canvas.isGeometryFlipped = flip }
    }

    /// Takes the new drawing, moves what is playing onto it and returns what left.
    private func adopt(_ next: MapGeometry, quiet: Bool, now: CFTimeInterval) -> [MapGeometry.Node] {
        let nextNodes = Dictionary(next.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nextEdges = Dictionary(next.edges.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        departed = departed.filter { now - $0.value.at < 5 && nextNodes[$0.key] == nil }
        var gone: [MapGeometry.Node] = []
        for node in geometry.nodes where nextNodes[node.id] == nil && !quiet {
            departed[node.id] = (node, edges.values.first { $0.to == node.id }, now)
            // Counted rather than drawn is not gone.
            let before = node.parent.flatMap { nodes[$0]?.hiddenAgents } ?? 0
            let after = node.parent.flatMap { nextNodes[$0]?.hiddenAgents } ?? 0
            if after <= before { gone.append(node) }
        }
        for (id, pulse) in pulses {
            guard let edge = nextEdges[pulse.edge.id], edge != pulse.edge else { continue }
            pulses[id]?.edge = edge
            pulse.lit.path = edge.path
            for part in pulse.parts { travel(part.layer, pulse: pulse, edge: edge, delay: part.delay) }
            if let node = nextNodes[pulse.target] { pulse.arrival?.position = node.centre }
        }
        for effect in effects.values { if let node = nextNodes[effect.node] { effect.layer.position = node.centre } }
        recentCategories = recentCategories.filter { nextNodes[$0.key] != nil || departed[$0.key] != nil }
        geometry = next; nodes = nextNodes; edges = nextEdges
        return gone
    }
    private func edge(_ id: String, now: CFTimeInterval) -> MapGeometry.Edge? {
        edges[id] ?? departed.values.first { $0.edge?.id == id && now - $0.at < 5 }?.edge
    }
    private func node(_ id: String) -> MapGeometry.Node? { nodes[id] ?? departed[id]?.node }

    // MARK: Events

    private func play(_ event: MapEvent, now: CFTimeInterval) {
        guard let edge = edge(event.edge, now: now) else { return }
        switch event.kind {
        case .started, .brief: send(edge, .down)
        case .result: send(edge, .up)
        case .finished: if let node = node(edge.to) { finish(node) }
        }
    }
    /// One pulse on a line at a time; what arrives meanwhile merges into one brighter pulse each way.
    private func send(_ edge: MapGeometry.Edge, _ direction: Direction) {
        guard busy[edge.id] != nil else { return launch(edge, direction, count: 1, duration: Self.travel) }
        var queue = waiting[edge.id] ?? []
        if let index = queue.firstIndex(where: { $0.direction == direction }) { queue[index].count += 1 }
        else { queue.append(Waiting(direction: direction, count: 1)) }
        waiting[edge.id] = queue
    }
    private func released(_ edgeID: String, by id: UUID) {
        guard busy[edgeID] == id else { return }
        busy[edgeID] = nil
        guard var queue = waiting[edgeID], !queue.isEmpty else { waiting[edgeID] = nil; return }
        let next = queue.removeFirst()
        waiting[edgeID] = queue.isEmpty ? nil : queue
        guard running, let edge = edge(edgeID, now: CACurrentMediaTime()) else { waiting[edgeID] = nil; return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        launch(edge, next.direction, count: next.count, duration: Self.hurried)
        CATransaction.commit()
    }

    private func launch(_ edge: MapGeometry.Edge, _ direction: Direction, count: Int, duration full: Double) {
        let id = UUID(), still = reduceMotion
        let duration = still ? Self.fade : full
        let colour = self.colour(direction == .down ? .done : .waiting)
        let strength = CGFloat(min(3, count))
        let begin = content.convertTime(CACurrentMediaTime(), from: nil)
        let root = CALayer()
        content.addSublayer(root)
        let lit = CAShapeLayer()
        lit.path = edge.path; lit.fillColor = nil; lit.strokeColor = colour; lit.lineWidth = 1.4; lit.lineCap = .round; lit.opacity = 0
        lit.contentsScale = scale
        root.addSublayer(lit)
        let target = direction == .down ? edge.to : edge.from
        var parts: [(layer: CALayer, delay: Double)] = [], arrival: CAShapeLayer?
        if !still {
            let head = CALayer()
            let reach = 9 + 4 * (strength - 1)
            let glow = CAGradientLayer()
            glow.type = .radial
            glow.colors = [colour.copy(alpha: 0.75)!, colour.copy(alpha: 0.28)!, colour.copy(alpha: 0)!]
            glow.locations = [0, 0.35, 1]
            glow.startPoint = CGPoint(x: 0.5, y: 0.5); glow.endPoint = CGPoint(x: 1, y: 1)
            glow.frame = CGRect(x: -reach, y: -reach, width: reach * 2, height: reach * 2)
            head.addSublayer(glow)
            head.addSublayer(dot(2 + 0.7 * (strength - 1), colour))
            for index in 0..<4 {
                let tail = dot(1.7 - CGFloat(index) * 0.28 + 0.3 * (strength - 1), colour.copy(alpha: 0.55 - CGFloat(index) * 0.12)!)
                parts.append((tail, Double(index + 1) * 0.035 * duration))
            }
            parts.insert((head, 0), at: 0)
            for part in parts.reversed() { part.layer.opacity = 0; root.addSublayer(part.layer) }
            if let node = node(target) {
                let flash = ring(node.radius + 13, identityColour(node.id), width: 1.4)
                flash.position = node.centre; flash.opacity = 0
                root.addSublayer(flash); arrival = flash
                let grow = CABasicAnimation(keyPath: "transform.scale")
                grow.fromValue = (node.radius + 4) / (node.radius + 13); grow.toValue = 1
                let dim = CABasicAnimation(keyPath: "opacity")
                dim.fromValue = 0.8; dim.toValue = 0
                let flare = CAAnimationGroup()
                flare.animations = [grow, dim]
                flare.timingFunction = CAMediaTimingFunction(name: .easeOut)
                flare.beginTime = begin + duration; flare.duration = Self.flare
                flare.preferredFrameRateRange = Self.rate
                flash.add(flare, forKey: "flare")
            }
        }
        let pulse = Pulse(root: root, lit: lit, arrival: arrival, parts: parts, direction: direction, begin: begin,
                          duration: duration, target: target, edge: edge)
        pulses[id] = pulse; busy[edge.id] = id; pulsesStarted += 1
        for part in parts {
            travel(part.layer, pulse: pulse, edge: edge, delay: part.delay)
            let envelope = CAKeyframeAnimation(keyPath: "opacity")
            envelope.values = [0, 1, 1, 0]; envelope.keyTimes = [0, 0.16, 0.84, 1]
            envelope.beginTime = begin + part.delay; envelope.duration = duration; envelope.fillMode = .backwards
            envelope.preferredFrameRateRange = Self.rate
            part.layer.add(envelope, forKey: "envelope")
        }
        let edgeID = edge.id
        // The line warms with the pulse and cools after it. Its end also clears the whole pulse.
        let warm = CAKeyframeAnimation(keyPath: "opacity")
        let total = still ? duration : duration + Self.flare
        warm.values = still ? [0, 0.7, 0.7, 0] : [0, 0.5, 0.9, 0.5, 0]
        warm.keyTimes = still ? [0, 0.25, 0.6, 1] : [0, 0.08, 0.36, 0.72, 1]
        warm.beginTime = begin; warm.duration = total
        warm.preferredFrameRateRange = Self.rate
        warm.delegate = Ending { [weak self] in
            self?.released(edgeID, by: id)
            self?.pulses.removeValue(forKey: id)?.root.removeFromSuperlayer()
        }
        lit.add(warm, forKey: "warm")
        guard !still else { return }
        // The line is free once the head has arrived; the glow may still be fading.
        let arrived = CABasicAnimation(keyPath: "zPosition")
        arrived.fromValue = 0; arrived.toValue = 0
        arrived.beginTime = begin; arrived.duration = duration
        arrived.delegate = Ending { [weak self] in self?.released(edgeID, by: id) }
        root.add(arrived, forKey: "arrived")
    }

    private func travel(_ layer: CALayer, pulse: Pulse, edge: MapGeometry.Edge, delay: Double) {
        let points = Self.points(edge.path)
        guard points.count > 1 else { return }
        let move = CAKeyframeAnimation(keyPath: "position")
        move.values = (pulse.direction == .down ? points : points.reversed()).map { NSValue(point: $0) }
        move.calculationMode = .paced
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.37, 0, 0.63, 1)   // cosine ease
        move.beginTime = pulse.begin + delay; move.duration = pulse.duration; move.fillMode = .both
        move.preferredFrameRateRange = Self.rate
        layer.position = (pulse.direction == .down ? points.last : points.first) ?? .zero
        layer.add(move, forKey: "travel")
    }

    private func finish(_ node: MapGeometry.Node) {
        let mark = ring(node.radius + 8, identityColour(node.id), width: 1.6)
        show(mark, at: node, from: 0.7, grow: reduceMotion ? nil : ((node.radius + 3) / (node.radius + 8), 1), duration: reduceMotion ? Self.fade : 0.7)
    }
    private func leave(_ node: MapGeometry.Node) {
        let ghost = dot(node.radius, identityColour(node.id))
        show(ghost, at: node, from: 0.5, grow: reduceMotion ? nil : (1, 0.82), duration: Self.fade)
    }
    private func show(_ layer: CALayer, at node: MapGeometry.Node, from: Float, grow: (from: CGFloat, to: CGFloat)?, duration: Double) {
        let id = UUID()
        layer.position = node.centre; layer.opacity = 0
        content.addSublayer(layer)
        effects[id] = Effect(layer: layer, node: node.id)
        let dim = CABasicAnimation(keyPath: "opacity")
        dim.fromValue = from; dim.toValue = 0
        var parts: [CAAnimation] = [dim]
        if let grow {
            let size = CABasicAnimation(keyPath: "transform.scale")
            size.fromValue = grow.from; size.toValue = grow.to
            parts.append(size)
        }
        let group = CAAnimationGroup()
        group.animations = parts; group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.preferredFrameRateRange = Self.rate
        group.delegate = Ending { [weak self] in self?.effects.removeValue(forKey: id)?.layer.removeFromSuperlayer() }
        layer.add(group, forKey: "effect")
    }

    private func stopMotion() {
        // Emptied first: ending an animation calls back.
        let roots = pulses.values.map(\.root) + effects.values.map(\.layer)
        pulses.removeAll(); effects.removeAll(); busy.removeAll(); waiting.removeAll()
        func strip(_ layer: CALayer) { layer.removeAllAnimations(); (layer.sublayers ?? []).forEach(strip) }
        for root in roots { strip(root); root.removeFromSuperlayer() }
    }

    // MARK: Speaker

    private func dropSpeaker() {
        speakerRing?.removeAllAnimations(); speakerRing?.removeFromSuperlayer()
        speakerRing = nil; speakerNode = nil
    }
    /// Two still rings, faded in once.
    private func showSpeaker(fading: Bool) {
        guard running, let speaker, let node = nodes[speaker] else { return }
        let root = CALayer()
        root.position = node.centre
        for (reach, alpha) in [(CGFloat(7), CGFloat(0.5)), (13, 0.22)] {
            root.addSublayer(ring(node.radius + reach, identityColour(node.id).copy(alpha: alpha)!, width: 1.2))
        }
        content.insertSublayer(root, at: 0)
        speakerRing = root; speakerNode = node
        guard fading else { return }
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0; appear.toValue = 1; appear.duration = 0.25
        // Core Animation drops a finished animation from the layer only at the next commit; make one.
        appear.delegate = Ending { [weak root] in root?.removeAnimation(forKey: "appear") }
        root.add(appear, forKey: "appear")
    }

    // MARK: Shapes

    private var scale: CGFloat { (window?.backingScaleFactor ?? 2) * max(1, content.affineTransform().a) }
    private func circle(_ radius: CGFloat) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2), transform: nil)
        shape.contentsScale = scale
        return shape
    }
    private func dot(_ radius: CGFloat, _ colour: CGColor) -> CAShapeLayer { let shape = circle(radius); shape.fillColor = colour; return shape }
    private func ring(_ radius: CGFloat, _ colour: CGColor, width: CGFloat) -> CAShapeLayer {
        let shape = circle(radius); shape.fillColor = nil; shape.strokeColor = colour; shape.lineWidth = width; return shape
    }
    /// The path as points, so a pulse can run it either way at an even pace.
    static func points(_ path: CGPath) -> [CGPoint] {
        var points: [CGPoint] = []
        path.flattened(threshold: 0.4).applyWithBlock { element in
            switch element.pointee.type {
            // A gap in the path is crossed, not restarted: one line, one pulse.
            case .moveToPoint, .addLineToPoint:
                let point = element.pointee.points[0]
                if points.last != point { points.append(point) }
            default: break
            }
        }
        return points
    }

    private func identityColour(_ id: String) -> CGColor {
        let category = id == MapGeometry.pulsarID ? "pulsar" : categories[id] ?? recentCategories[id] ?? DroneRegistry.assignedCategory(id: id)
        var resolved = NSColor(droneColor(for: category)).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = NSColor(droneColor(for: category)).cgColor }
        return resolved
    }

    /// The theme's tokens for this appearance: success (done) goes out, warning (waiting) comes back.
    func colour(_ token: ThemePalette.Token) -> CGColor {
        var resolved = DesignTokens.nativeColour(token).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { resolved = DesignTokens.nativeColour(token).cgColor }
        return resolved
    }
}
