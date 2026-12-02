import Combine
import Foundation

/// Immutable numeric routing input. No SwiftUI, AppKit text layout or scene caches
/// cross the actor boundary. Equality verifies the layout as well as its hash.
struct LiveMapRouteLayout: Hashable, Sendable {
    struct Box: Hashable, Sendable {
        let x: Double, y: Double, width: Double, height: Double
        init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
        var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }
    struct Link: Hashable, Sendable { let child: String; let source: Box; let target: Box }
    let obstacles: [Box]
    let links: [Link]
    let clearance: Double
    let width: Double
    let height: Double
    let zoomBucket: Int
    init(display: LiveMapScene.Presentation, scale: CGFloat, zoom: CGFloat, size: CGSize) {
        var bounds = display.nodes.map { item in
            item.bounds.insetBy(dx: -LiveMapScene.keyline(size: item.face.width, scale: scale) / 2,
                                dy: -LiveMapScene.keyline(size: item.face.width, scale: scale) / 2)
        }
        let byID = Dictionary(uniqueKeysWithValues: zip(display.nodes.map { $0.node.id }, bounds))
        links = display.nodes.compactMap { item in
            guard item.node.id != LiveMapGraph.centreID,
                  let source = byID[item.node.parent ?? LiveMapGraph.centreID], let target = byID[item.node.id] else { return nil }
            return Link(child: item.node.id, source: Box(source), target: Box(target))
        }
        bounds += display.nodes.compactMap(\.nameFrame) + display.counts.map(\.frame)
        if let core = display.nodes.first(where: { $0.node.id == LiveMapGraph.centreID }) {
            bounds.append(CGRect(x: core.face.midX - 112 / scale, y: core.face.maxY + 8 / scale, width: 224 / scale, height: 44 / scale))
        }
        obstacles = bounds.map(Box.init)
        clearance = LiveMapScene.keyline(size: LiveMapScene.satelliteSize, scale: scale) + 1 / scale
        width = size.width; height = size.height; zoomBucket = Int((zoom * 20).rounded())
    }
}

/// One serial background worker, with bounded memory and a shared 4ms layout budget.
actor LiveMapRouteCache {
    typealias Solver = @Sendable (LiveMapRouteLayout) -> [LiveMapScene.Edge]
    private var cache: [LiveMapRouteLayout: [LiveMapScene.Edge]] = [:]
    private var order: [LiveMapRouteLayout] = []
    private let solve: Solver
    init(solve: @escaping Solver = { layout in
        let deadline = ProcessInfo.processInfo.systemUptime + 0.004
        let obstacles = layout.obstacles.map(\.rect)
        return layout.links.map { link in
            LiveMapScene.Edge(child: link.child, points: LiveMapScene.route(from: link.source.rect, to: link.target.rect,
                avoiding: obstacles, clearance: layout.clearance, deadline: deadline))
        }
    }) { self.solve = solve }
    func routes(for layout: LiveMapRouteLayout) -> [LiveMapScene.Edge] {
        guard !Task.isCancelled else { return [] }
        if let cached = cache[layout] { return cached }
        let result = solve(layout)
        guard !Task.isCancelled else { return [] }
        if order.count == 8 { cache.removeValue(forKey: order.removeFirst()) }
        cache[layout] = result; order.append(layout)
        return result
    }
}

struct LiveMapRouteKey: Hashable {
    let signature: [String]
    let scale: CGFloat
    let zoom: CGFloat
    let size: CGSize
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.signature == rhs.signature && lhs.scale == rhs.scale && lhs.zoom == rhs.zoom && lhs.size == rhs.size
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(signature); hasher.combine(scale); hasher.combine(Int((zoom * 20).rounded()))
        hasher.combine(size.width); hasher.combine(size.height)
    }
}

@MainActor
final class LiveMapRoutes: ObservableObject {
    @Published private var paths: [LiveMapScene.Edge]?
    private var resolved: LiveMapRouteKey?
    private let cache: LiveMapRouteCache
    init(cache: LiveMapRouteCache = LiveMapRouteCache()) { self.cache = cache }
    func edges(for key: LiveMapRouteKey) -> [LiveMapScene.Edge]? { resolved == key ? paths : nil }
    func update(scene: LiveMapScene, key: LiveMapRouteKey) async {
        let layout = LiveMapRouteLayout(display: scene.presentation(scale: key.scale, zoom: key.zoom), scale: key.scale, zoom: key.zoom, size: key.size)
        let result = await cache.routes(for: layout)
        guard !Task.isCancelled else { return }
        resolved = key; paths = result
    }
}
