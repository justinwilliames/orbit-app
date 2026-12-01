import AppKit
import SwiftUI

/// Map membership is the union of the active reader set and shared hook/transcript feed.
/// Routing hops, sidebar sections and lineage never gate membership.
enum LiveMapGraph {
    static let centreID = "pulsar-orchestrator"
    static func rows(flow: RoutingFlowSnapshot, live: LiveSessionsSnapshot, missions: MissionBoard,
                     today: Bool = false, at now: Date = Date(), calendar: Calendar = .current) -> [LiveSession] {
        let seats = Set([flow.seat?.id, flow.team?.id].compactMap { $0 })
        var rows: [String: LiveSession] = [:]
        for source in flow.sources.values where !source.excludedFromFlow && !seats.contains(source.id) {
            guard source.isActive(now: now), source.isReadable else { continue }
            rows[source.id] = LiveSession(id: source.id, parentId: source.parentID,
                title: SessionTitle.plain(source.title ?? source.label), droneCategory: source.droneCategory,
                state: source.activity == .waiting ? .waiting_on_user : source.isRunning ? .thinking : .idle,
                status: source.status ?? source.activity.rawValue,
                startedAt: source.lastActivityAt ?? now, lastActivityAt: source.lastActivityAt ?? now,
                isRunning: source.isRunning, live: true)
        }
        for row in live.sessions where !row.isExcluded && !row.isArchived && !seats.contains(row.id) {
            if today ? row.lastActivityAt >= calendar.startOfDay(for: now) && row.startedAt <= now : (row.isLive(at: now) || live.readerError != nil) {
                rows[row.id] = row
            }
        }
        let missionIDs = Dictionary(missions.missions.flatMap { mission in
            (Array(mission.sessionIDs) + mission.liveSessions.map(\.id)).map { ($0, mission.id) }
        }, uniquingKeysWith: { a, b in min(a, b) })
        for id in rows.keys.sorted() {
            guard var row = rows[id] else { continue }
            row.mission = row.mission ?? missionIDs[id] ?? row.cliSessionId.flatMap { missionIDs[$0] }
            rows[id] = row
        }
        // Child missions inherit exact parent links, including multiple generations.
        for _ in 0..<rows.count {
            var changed = false
            for id in rows.keys.sorted() where rows[id]?.mission == nil {
                if let parent = rows[id]?.parentId, let mission = rows[parent]?.mission {
                    rows[id]?.mission = mission; changed = true
                }
            }
            if !changed { break }
        }
        return rows.values.sorted { $0.id < $1.id }
    }
    static func title(_ row: LiveSession) -> String {
        let plain = SessionTitle.plain(row.displayTitle)
        return plain.isEmpty ? DroneRegistry.speaker(for: row.castCategory).name : plain
    }
}

struct LiveMapTransform: Equatable {
    var scale: CGFloat = 1
    var offset: CGPoint = .zero
    var userAdjusted = false
    static let zoomRange: ClosedRange<CGFloat> = 0.5...3
    func screen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * scale + offset.x, y: p.y * scale + offset.y) }
    func world(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - offset.x) / scale, y: (p.y - offset.y) / scale) }
    func screen(_ r: CGRect) -> CGRect { CGRect(origin: screen(r.origin), size: CGSize(width: r.width * scale, height: r.height * scale)) }
    mutating func pan(_ delta: CGSize) { offset.x += delta.width; offset.y += delta.height; userAdjusted = true }
    mutating func zoom(_ factor: CGFloat, at cursor: CGPoint, fitScale: CGFloat) {
        let anchor = world(cursor)
        let relative = min(3, max(0.5, scale * factor / max(0.0001, fitScale)))
        scale = fitScale * relative
        offset = CGPoint(x: cursor.x - anchor.x * scale, y: cursor.y - anchor.y * scale)
        userAdjusted = true
    }
    static func fit(_ graph: CGRect, in viewport: CGRect) -> Self {
        // Ten percent padding per edge in the limiting dimension.
        let scale = min(viewport.width * 0.8 / max(1, graph.width), viewport.height * 0.8 / max(1, graph.height))
        return Self(scale: max(0.0001, scale), offset: CGPoint(x: viewport.midX - graph.midX * scale, y: viewport.midY - graph.midY * scale))
    }
    static func fit(scene: LiveMapScene, in viewport: CGRect) -> Self {
        // Screen-sized heads and labels make simple fit/refit oscillate at LOD
        // boundaries. Solve occupancy at the exact scale we will draw instead.
        var low: CGFloat = 0.0001
        let upper = max(0.0002, fit(scene.bounds, in: viewport).scale * 4)
        let step = upper / 64
        var high = upper
        // Label collision avoidance can move a name to a nearer slot as scale
        // increases. Sample first so that local discontinuities cannot trap Fit
        // below an earlier LOD boundary, then refine the highest fitting interval.
        for index in stride(from: 64, through: 1, by: -1) {
            let scale = CGFloat(index) * step
            let bounds = scene.visibleBounds(scale: scale, zoom: 1)
            if max(bounds.width * scale / max(1, viewport.width), bounds.height * scale / max(1, viewport.height)) <= 0.8 {
                low = scale; high = scale + step; break
            }
        }
        for _ in 0..<24 {
            let scale = (low + high) / 2
            let bounds = scene.visibleBounds(scale: scale, zoom: 1)
            let occupancy = max(bounds.width * scale / max(1, viewport.width),
                                bounds.height * scale / max(1, viewport.height))
            if occupancy <= 0.8 { low = scale } else { high = scale }
        }
        let bounds = scene.visibleBounds(scale: low, zoom: 1)
        return Self(scale: low, offset: CGPoint(x: viewport.midX - bounds.midX * low,
                                               y: viewport.midY - bounds.midY * low))
    }

}

/// Prepared only when membership, titles or mission links change. The animation clock
/// traverses cached paths/frames and culls the viewport, never runs the layout engine.
struct LiveMapScene {
    struct Node: Identifiable {
        let id: String
        let parent: String?
        let frame: CGRect
        let face: CGRect
        let title: String
        let category: String
        var centre: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
        /// LOD geometry is shared by painting, hit testing and inline anchors.
        func displayedFace(scale: CGFloat) -> CGRect {
            let core = id == LiveMapGraph.centreID
            var result = face
            if parent == nil && !core && scale < 0.65 {
                result = CGRect(x: centre.x - 16, y: frame.minY, width: 32, height: 32)
            }
            let minimum: CGFloat = core ? 48 : 28
            if result.width * scale < minimum {
                let diameter = minimum / scale
                result = CGRect(x: result.midX - diameter / 2, y: result.midY - diameter / 2, width: diameter, height: diameter)
            }
            return result
        }
    }
    struct Edge {
        let child: String
        let points: [CGPoint]
        func visible(in rect: CGRect, stroke: CGFloat) -> Bool {
            // Horizontal/vertical paths have a zero-sized bounding dimension.
            path.boundingRect.insetBy(dx: -stroke / 2, dy: -stroke / 2).intersects(rect)
        }
        var path: Path {
            var path = Path()
            if let first = points.first {
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
            }
            return path
        }
    }
    struct DisplayNode {
        let node: Node
        let face: CGRect
        let card: CGRect?
        let stacked: Bool
        var opacity: Double = 1
        var nameFrame: CGRect? = nil
        var bounds: CGRect { card?.union(face) ?? face }
    }
    struct StackCount { let owner: String; let hidden: Int; let frame: CGRect }
    struct Presentation {
        let nodes: [DisplayNode]
        let edges: [Edge]
        let counts: [StackCount]
        let expansion: CGFloat
    }
    private final class PresentationCache {
        var scale: CGFloat = -1
        var zoom: CGFloat = -1
        var value: Presentation?
    }
    private let presentationCache = PresentationCache()
    private let geometryCache = PresentationCache()
    struct Sector { let id: String; let title: String; let start: Double; let sweep: Double; let count: Int; let label: CGPoint }
    let nodes: [Node]
    var edges: [Edge] { presentation(scale: 1, zoom: 3).edges }
    let sectors: [Sector]
    let bounds: CGRect
    let signature: [String]
    static let cardWidth: CGFloat = 300
    static let satelliteSize: CGFloat = 30
    static func signature(_ rows: [LiveSession], missions: MissionBoard) -> [String] {
        rows.map { [$0.id, $0.parentId ?? "", LiveMapGraph.title($0), $0.castCategory, $0.mission ?? ""].joined(separator: "\u{1f}") }
            + missions.missions.map { $0.id + $0.title }
            + [AgentPresentation.shared.personasEnabled ? "personas" : "roles"]
    }
    init(rows: [LiveSession], missions: MissionBoard = MissionBoard()) {
        signature = Self.signature(rows, missions: missions)
        let ids = Set(rows.map(\.id))
        var parent: [String: String] = [:]
        for row in rows {
            guard let owner = row.parentId, ids.contains(owner), owner != row.id else { continue }
            var cursor: String? = owner, seen: Set<String> = [row.id]
            while let id = cursor, seen.insert(id).inserted { cursor = parent[id] }
            if cursor == nil { parent[row.id] = owner }
        }
        let children = Dictionary(grouping: rows.filter { parent[$0.id] != nil }, by: { parent[$0.id]! })
        var result: [Node] = []
        let coreFrame = CGRect(x: -88, y: -64, width: 176, height: 152)
        result.append(Node(id: LiveMapGraph.centreID, parent: nil, frame: coreFrame,
            face: CGRect(x: -28, y: -28, width: 56, height: 56), title: AgentPresentation.shared.personasEnabled ? "Pulsar Orchestrator" : DroneRegistry.role(for: "pulsar"), category: "pulsar"))
        func textHeight(_ text: String, width: CGFloat, size: CGFloat) -> CGFloat {
            let rect = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)])
            return ceil(rect.height / 8) * 8
        }
        func size(_ row: LiveSession) -> CGSize {
            if parent[row.id] != nil { return CGSize(width: 128, height: 48 + textHeight(LiveMapGraph.title(row), width: 128, size: 12)) }
            return CGSize(width: Self.cardWidth, height: max(120, textHeight(LiveMapGraph.title(row), width: 220, size: 15) + 88))
        }
        var radii: [String: CGFloat] = [:]
        func extent(_ row: LiveSession) -> CGFloat {
            if let cached = radii[row.id] { return cached }
            let s = size(row), own = hypot(s.width / 2, s.height / 2)
            let kids = children[row.id] ?? []
            let childExtent = kids.map(extent).max() ?? 0
            let orbit = max(own + childExtent + 48, kids.count > 1 ? (childExtent + 24) / sin(.pi / CGFloat(kids.count)) : 0)
            let radius = kids.isEmpty ? own : orbit + childExtent
            radii[row.id] = radius
            return radius
        }
        func place(_ row: LiveSession, at p: CGPoint) {
            let s = size(row)
            let frame = CGRect(x: p.x - s.width / 2, y: p.y - s.height / 2, width: s.width, height: s.height)
            let satellite = parent[row.id] != nil
            let diameter: CGFloat = satellite ? Self.satelliteSize : 32
            let face = CGRect(x: satellite ? p.x - diameter / 2 : frame.minX + 16,
                y: satellite ? frame.minY : frame.minY + 16, width: diameter, height: diameter)
            result.append(Node(id: row.id, parent: parent[row.id], frame: frame, face: face,
                               title: LiveMapGraph.title(row), category: row.castCategory))
            let kids = children[row.id] ?? []
            let childExtent = kids.map(extent).max() ?? 0
            let own = hypot(s.width / 2, s.height / 2)
            let orbit = max(own + childExtent + 48, kids.count > 1 ? (childExtent + 24) / sin(.pi / CGFloat(kids.count)) : 0)
            for (index, child) in kids.enumerated() {
                let angle = kids.count == 1 ? -Double.pi / 4 : -Double.pi / 2 + Double(index) * 2 * .pi / Double(kids.count)
                place(child, at: CGPoint(x: p.x + cos(angle) * orbit, y: p.y + sin(angle) * orbit))
            }
        }
        // Pack actual family rectangles, rather than an enclosing orbit disk.
        // Deep, sparse families otherwise force their parent far from the centre.
        var footprints: [String: CGRect] = [:]
        func footprint(_ row: LiveSession) -> CGRect {
            if let cached = footprints[row.id] { return cached }
            let s = size(row), kids = children[row.id] ?? []
            var bounds = CGRect(x: -s.width / 2, y: -s.height / 2, width: s.width, height: s.height)
            let childExtent = kids.map(extent).max() ?? 0
            let own = hypot(s.width / 2, s.height / 2)
            let orbit = max(own + childExtent + 48, kids.count > 1 ? (childExtent + 24) / sin(.pi / CGFloat(kids.count)) : 0)
            for (index, child) in kids.enumerated() {
                let angle = kids.count == 1 ? -Double.pi / 4 : -Double.pi / 2 + Double(index) * 2 * .pi / Double(kids.count)
                bounds = bounds.union(footprint(child).offsetBy(dx: cos(angle) * orbit, dy: sin(angle) * orbit))
            }
            footprints[row.id] = bounds
            return bounds
        }
        let roots = rows.filter { parent[$0.id] == nil }
        let grouped = Dictionary(grouping: roots, by: { $0.mission ?? "unassigned" })
        var sectorList: [Sector] = [], occupied: [CGRect] = [coreFrame.insetBy(dx: -48, dy: -48)]
        let total = max(1, rows.count)
        func itemCount(_ row: LiveSession) -> Int { 1 + (children[row.id] ?? []).reduce(0) { $0 + itemCount($1) } }
        var start = -Double.pi / 2
        for key in grouped.keys.sorted() {
            let group = grouped[key]!.sorted { $0.id < $1.id }
            let count = group.reduce(0) { $0 + itemCount($1) }
            let sweep = 2 * .pi * Double(count) / Double(total)
            var used = 0
            let groupStart = result.count
            for root in group {
                let weight = itemCount(root)
                let angle = start + sweep * (Double(used) + Double(weight) / 2) / Double(count)
                let rootSize = size(root)
                var distance: CGFloat = 104 + hypot(rootSize.width / 2, rootSize.height / 2)
                var p = CGPoint(x: cos(angle) * distance, y: sin(angle) * distance)
                func disk(_ p: CGPoint) -> CGRect { footprint(root).offsetBy(dx: p.x, dy: p.y).insetBy(dx: -24, dy: -24) }
                while occupied.contains(where: { $0.intersects(disk(p)) }) {
                    distance += 64; p = CGPoint(x: cos(angle) * distance, y: sin(angle) * distance)
                }
                occupied.append(disk(p)); place(root, at: p)
                used += weight
            }
            let title = missions.missions.first { $0.id == key || $0.history.contains { $0.id == key || $0.mission == key } }?.title ?? (key == "unassigned" ? "Live work" : key)
            let groupBounds = result.dropFirst(groupStart).map(\.frame).reduce(CGRect.null) { $0.union($1) }
            sectorList.append(Sector(id: key, title: (key == "unassigned" ? "LIVE WORK" : (group.contains { LiveMapGraph.title($0) == SessionTitle.plain(title) } ? "MISSION GROUP" : SessionTitle.plain(title).uppercased())) + " · \(count) " + (count == 1 ? "NODE" : "NODES"), start: start, sweep: sweep, count: count,
                label: CGPoint(x: groupBounds.midX, y: groupBounds.minY - 40)))
            start += sweep
        }
        nodes = result; sectors = sectorList
        bounds = (result.map(\.frame) + sectorList.map { CGRect(x: $0.label.x - 144, y: $0.label.y - 16, width: 288, height: 32) })
            .reduce(coreFrame) { $0.union($1) }.insetBy(dx: -8, dy: -8)
    }
    /// The width is in world units; the minimum is one screen pixel at 1× backing.
    /// Use the short dimension for tiles, diameter for heads, and head size for links.
    static func keyline(size: CGFloat, scale: CGFloat) -> CGFloat {
        max(size * 0.08, 1 / max(scale, 0.0001))
    }

    /// All input methods share aggregation and geometry. At overview scale, complete
    /// families collapse into a count on their parent; visible children stay named.
    func presentation(scale: CGFloat, zoom: CGFloat, routing: Bool = true) -> Presentation {
        if !routing, presentationCache.scale == scale, presentationCache.zoom == zoom,
           let value = presentationCache.value { return value }
        let cache = routing ? presentationCache : geometryCache
        if cache.scale == scale, cache.zoom == zoom, let value = cache.value { return value }
        // Collapse whole families deliberately. Every individually painted agent has
        // its canonical position, readable name and parent route, even during zoom.
        let expansion: CGFloat = zoom <= 0.65 || (nodes.count > 12 && (zoom < 1.3 || scale < 0.12)) ? 0 : 1
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        func root(_ node: Node) -> String {
            var current = node
            while let parent = current.parent, let next = byID[parent] { current = next }
            return current.id
        }
        let families = Dictionary(grouping: nodes.filter { $0.parent != nil }, by: root)
        var displayed: [DisplayNode] = [], counts: [StackCount] = []
        let cards = nodes.filter { $0.parent == nil && $0.id != LiveMapGraph.centreID && LiveMapRenderer.detail(scale: scale) == .card }.map(\.frame)
        for node in nodes.filter({ $0.parent == nil }) + nodes.filter({ $0.parent != nil }) {
            let core = node.id == LiveMapGraph.centreID
            if node.parent != nil && expansion == 0 { continue }
            var face = node.displayedFace(scale: scale)
            let card = node.parent == nil && !core && LiveMapRenderer.detail(scale: scale) == .card ? node.frame : nil
            if card == nil {
                let initial = face, gap = 12 / scale
                func blocked(_ rect: CGRect) -> Bool {
                    displayed.contains { $0.bounds.insetBy(dx: -gap, dy: -gap).intersects(rect) }
                        || cards.contains { $0.insetBy(dx: -gap, dy: -gap).intersects(rect) }
                }
                var ring = 0
                while blocked(face) {
                    ring += 1
                    let step = initial.width + gap
                    let candidates = [(0, -1), (1, 0), (0, 1), (-1, 0), (1, -1), (1, 1), (-1, 1), (-1, -1)]
                        .map { initial.offsetBy(dx: CGFloat($0.0 * ring) * step, dy: CGFloat($0.1 * ring) * step) }
                    if let free = candidates.first(where: { !blocked($0) }) { face = free }
                }
            }
            displayed.append(DisplayNode(node: node, face: face, card: card, stacked: false))
        }
        if expansion == 0 {
            for item in displayed {
                guard let family = families[item.node.id] else { continue }
                let unit = 1 / scale, anchor = item.card ?? item.face
                var badge = CGRect(x: anchor.midX - 50 * unit, y: anchor.maxY + 8 * unit,
                                   width: 100 * unit, height: 22 * unit)
                while displayed.contains(where: { $0.bounds.insetBy(dx: -4 * unit, dy: -4 * unit).intersects(badge) }) || counts.contains(where: { $0.frame.intersects(badge) }) {
                    badge.origin.y += 26 * unit
                }
                counts.append(StackCount(owner: item.node.id, hidden: family.count, frame: badge))
            }
        }
        // Reserve readable name rectangles after all heads/cards are known. Keep
        // names near their head, choosing the first free slot if neighbouring labels
        // would collide. The renderer and tests use these exact rectangles.
        let unit = 1 / scale
        var labels: [CGRect] = displayed.filter { $0.node.id == LiveMapGraph.centreID }.map {
            CGRect(x: $0.face.midX - 112 * unit, y: $0.face.maxY + 8 * unit, width: 224 * unit, height: 44 * unit)
        } + counts.map(\.frame)
        for i in displayed.indices {
            let item = displayed[i]
            guard item.node.id != LiveMapGraph.centreID, item.card == nil else { continue }
            let font = NSFont.systemFont(ofSize: max(12, 12 / scale), weight: .medium)
            let naturalWidth = (item.node.title as NSString).size(withAttributes: [.font: font]).width
            let width = max(132 / scale, max(item.node.frame.width, min(224 / scale, naturalWidth + 8 / scale)))
            let measured = (item.node.title as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            let height = max(20 / scale, ceil(measured.height) + 24 / scale)
            var label = CGRect(x: item.face.midX - width / 2, y: item.face.maxY + 8 / scale, width: width, height: height)
            func blocked(_ frame: CGRect) -> Bool {
                labels.contains { $0.intersects(frame) } || displayed.contains { $0.bounds.insetBy(dx: -2 / scale, dy: -2 / scale).intersects(frame) }
            }
            let initial = label
            let gap = 8 / scale
            let near = [initial,
                CGRect(x: item.face.maxX + gap, y: item.face.midY - height / 2, width: width, height: height),
                CGRect(x: item.face.minX - gap - width, y: item.face.midY - height / 2, width: width, height: height),
                CGRect(x: item.face.midX - width / 2, y: item.face.minY - gap - height, width: width, height: height)]
            if let free = near.first(where: { !blocked($0) }) { label = free }
            else {
                var step = 0
                while blocked(label) {
                    step += 1
                    let candidates = [initial.offsetBy(dx: 0, dy: CGFloat(step) * (height + gap)),
                                      initial.offsetBy(dx: 0, dy: -CGFloat(step) * (height + gap)),
                                      initial.offsetBy(dx: CGFloat(step) * (width + gap), dy: 0),
                                      initial.offsetBy(dx: -CGFloat(step) * (width + gap), dy: 0)]
                    if let free = candidates.first(where: { !blocked($0) }) { label = free }
                }
            }
            displayed[i].nameFrame = label; labels.append(label)
        }
        let obstacles = displayed.map { item -> CGRect in
            let width = Self.keyline(size: item.face.width, scale: scale)
            return item.bounds.insetBy(dx: -width / 2, dy: -width / 2)
        } + labels
        let positions = Dictionary(uniqueKeysWithValues: displayed.map { ($0.node.id, $0) })
        var routes: [Edge] = []
        for item in displayed where routing && item.node.id != LiveMapGraph.centreID && !item.stacked {
            guard let owner = positions[item.node.parent ?? LiveMapGraph.centreID] else { continue }
            let source = obstacles[displayed.firstIndex { $0.node.id == owner.node.id }!]
            let target = obstacles[displayed.firstIndex { $0.node.id == item.node.id }!]
            routes.append(Edge(child: item.node.id, points: Self.route(from: source, to: target,
                avoiding: obstacles, clearance: Self.keyline(size: Self.satelliteSize, scale: scale) + 1 / scale)))
        }
        let value = Presentation(nodes: displayed, edges: routes, counts: counts, expansion: expansion)
        cache.scale = scale; cache.zoom = zoom; cache.value = value
        return value
    }

    func visibleBounds(scale: CGFloat, zoom: CGFloat) -> CGRect {
        let display = presentation(scale: scale, zoom: zoom, routing: false)
        var frames = display.nodes.flatMap { item in [item.bounds] + (item.nameFrame.map { [$0] } ?? []) }
        frames += display.counts.map(\.frame)
        let unit = 1 / scale
        frames += sectors.map { CGRect(x: $0.label.x - 144 * unit, y: $0.label.y - 24 * unit, width: 288 * unit, height: 20 * unit) }
        if let core = display.nodes.first(where: { $0.node.id == LiveMapGraph.centreID }) {
            frames.append(CGRect(x: core.face.midX - 112 * unit, y: core.face.maxY + 8 * unit, width: 224 * unit, height: 44 * unit))
        }
        return frames.reduce(CGRect.null) { $0.union($1) }
    }

    /// Closed-rectangle segment test, shared with acceptance tests (not just endpoints).
    static func segment(_ a: CGPoint, _ b: CGPoint, intersects rect: CGRect) -> Bool {
        let dx = b.x - a.x, dy = b.y - a.y
        var lo: CGFloat = 0, hi: CGFloat = 1
        for (p, q) in [(-dx, a.x - rect.minX), (dx, rect.maxX - a.x),
                       (-dy, a.y - rect.minY), (dy, rect.maxY - a.y)] {
            if abs(p) < 0.000001 { if q < 0 { return false }; continue }
            let t = q / p
            if p < 0 { lo = max(lo, t) } else { hi = min(hi, t) }
            if lo > hi { return false }
        }
        return true
    }

    /// Prefer a direct border-to-border link. If blocked, try shared orthogonal
    /// channels beside obstacle bounds. Every returned segment is obstacle-free.
    static func route(from source: CGRect, to target: CGRect, avoiding obstacles: [CGRect], clearance: CGFloat) -> [CGPoint] {
        let a = CGPoint(x: source.midX, y: source.midY), b = CGPoint(x: target.midX, y: target.midY)
        func port(_ rect: CGRect, toward p: CGPoint) -> CGPoint {
            let c = CGPoint(x: rect.midX, y: rect.midY), dx = p.x - c.x, dy = p.y - c.y
            let t = min(abs(dx) < 0.000001 ? .infinity : (rect.width / 2 + clearance) / abs(dx),
                        abs(dy) < 0.000001 ? .infinity : (rect.height / 2 + clearance) / abs(dy))
            return CGPoint(x: c.x + dx * t, y: c.y + dy * t)
        }
        func candidate(_ via: [CGPoint]) -> [CGPoint]? {
            let points = [port(source, toward: via.first ?? b)] + via + [port(target, toward: via.last ?? a)]
            for (p, q) in zip(points, points.dropFirst()) {
                if obstacles.contains(where: { segment(p, q, intersects: $0) }) { return nil }
            }
            return points
        }
        if let direct = candidate([]) { return direct }
        var best: [CGPoint]?, length = CGFloat.infinity
        func consider(_ via: [CGPoint]) {
            guard let points = candidate(via) else { return }
            let distance = zip(points, points.dropFirst()).reduce(CGFloat(0)) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
            if distance < length { best = points; length = distance }
        }
        consider([CGPoint(x: a.x, y: b.y)]); consider([CGPoint(x: b.x, y: a.y)])
        for rect in obstacles {
            for x in [rect.minX - clearance, rect.maxX + clearance] {
                consider([CGPoint(x: x, y: a.y), CGPoint(x: x, y: b.y)])
            }
            for y in [rect.minY - clearance, rect.maxY + clearance] {
                consider([CGPoint(x: a.x, y: y), CGPoint(x: b.x, y: y)])
            }
        }
        if let best { return best }
        // Rare dense cases: a visibility graph of obstacle corners finds a safe
        // multi-bend route instead of painting through a head or dropping a link.
        let corners = obstacles.flatMap { rect -> [CGPoint] in
            let r = rect.insetBy(dx: -clearance, dy: -clearance)
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
        }.filter { p in !obstacles.contains { $0.contains(p) } }
        let starts = [CGPoint(x: source.minX - clearance, y: a.y), CGPoint(x: source.maxX + clearance, y: a.y),
                      CGPoint(x: a.x, y: source.minY - clearance), CGPoint(x: a.x, y: source.maxY + clearance)]
        let ends = [CGPoint(x: target.minX - clearance, y: b.y), CGPoint(x: target.maxX + clearance, y: b.y),
                    CGPoint(x: b.x, y: target.minY - clearance), CGPoint(x: b.x, y: target.maxY + clearance)]
        let vertices = starts + ends + corners
        var distances = Array(repeating: CGFloat.infinity, count: vertices.count)
        var previous = Array(repeating: -1, count: vertices.count), visited = Set<Int>()
        for i in 0..<4 where !obstacles.contains(where: { $0.contains(vertices[i]) }) { distances[i] = 0 }
        while let u = vertices.indices.filter({ !visited.contains($0) && distances[$0].isFinite }).min(by: { distances[$0] < distances[$1] }) {
            if (4..<8).contains(u) {
                var path: [CGPoint] = [], cursor = u
                while cursor >= 0 { path.append(vertices[cursor]); cursor = previous[cursor] }
                return path.reversed()
            }
            visited.insert(u)
            for v in vertices.indices where !visited.contains(v) {
                let distance = distances[u] + hypot(vertices[v].x - vertices[u].x, vertices[v].y - vertices[u].y)
                if distance >= distances[v] { continue }
                if obstacles.contains(where: { segment(vertices[u], vertices[v], intersects: $0) }) { continue }
                distances[v] = distance; previous[v] = u
            }
        }
        return [] // No visible route exists (e.g. deliberately overlapping stack bounds).
    }

    func hit(_ point: CGPoint, scale: CGFloat = 1, zoom: CGFloat = 3) -> Node? {
        presentation(scale: scale, zoom: zoom, routing: false).nodes.reversed().first { $0.bounds.contains(point) }?.node
    }
    func visible(in world: CGRect) -> [Node] { nodes.filter { $0.frame.intersects(world) } }
}
