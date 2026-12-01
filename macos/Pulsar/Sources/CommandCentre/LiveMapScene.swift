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
            if today ? row.lastActivityAt >= calendar.startOfDay(for: now) && row.startedAt <= now : row.isLive(at: now) {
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
        // 8% linear margin per edge: graph occupies 84% of available dimension.
        let scale = min(viewport.width * 0.84 / max(1, graph.width), viewport.height * 0.84 / max(1, graph.height))
        return Self(scale: max(0.0001, scale), offset: CGPoint(x: viewport.midX - graph.midX * scale, y: viewport.midY - graph.midY * scale))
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
            let minimum: CGFloat = core ? (scale < 0.12 ? 24 : 48) : (scale < 0.12 ? 6 : 16)
            if result.width * scale < minimum {
                let diameter = minimum / scale
                result = CGRect(x: result.midX - diameter / 2, y: result.midY - diameter / 2, width: diameter, height: diameter)
            }
            return result
        }
    }
    struct Edge { let child: String; let path: Path }
    struct Sector { let id: String; let title: String; let start: Double; let sweep: Double; let count: Int; let label: CGPoint }
    let nodes: [Node]
    let edges: [Edge]
    let sectors: [Sector]
    let bounds: CGRect
    let signature: [String]
    static let cardWidth: CGFloat = 300
    static let satelliteSize: CGFloat = 30
    static func signature(_ rows: [LiveSession], missions: MissionBoard) -> [String] {
        rows.map { [$0.id, $0.parentId ?? "", LiveMapGraph.title($0), $0.castCategory, $0.mission ?? ""].joined(separator: "\u{1f}") }
            + missions.missions.map { $0.id + $0.title }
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
        var result: [Node] = [], routes: [Edge] = []
        let coreFrame = CGRect(x: -88, y: -64, width: 176, height: 152)
        result.append(Node(id: LiveMapGraph.centreID, parent: nil, frame: coreFrame,
            face: CGRect(x: -28, y: -28, width: 56, height: 56), title: "Pulsar Orchestrator", category: "pulsar"))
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
                let angle = -Double.pi / 2 + Double(index) * 2 * .pi / Double(kids.count)
                place(child, at: CGPoint(x: p.x + cos(angle) * orbit, y: p.y + sin(angle) * orbit))
            }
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
                let radius = extent(root)
                var distance: CGFloat = 224 + radius
                var p = CGPoint(x: cos(angle) * distance, y: sin(angle) * distance)
                func disk(_ p: CGPoint) -> CGRect { CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius).insetBy(dx: -24, dy: -24) }
                while occupied.contains(where: { $0.intersects(disk(p)) }) {
                    distance += 64; p = CGPoint(x: cos(angle) * distance, y: sin(angle) * distance)
                }
                occupied.append(disk(p)); place(root, at: p)
                used += weight
            }
            let title = missions.missions.first { $0.id == key || $0.history.contains { $0.id == key || $0.mission == key } }?.title ?? (key == "unassigned" ? "Live work" : key)
            let groupBounds = result.dropFirst(groupStart).map(\.frame).reduce(CGRect.null) { $0.union($1) }
            sectorList.append(Sector(id: key, title: SessionTitle.plain(title), start: start, sweep: sweep, count: count,
                label: CGPoint(x: groupBounds.midX, y: groupBounds.minY - 40)))
            start += sweep
        }
        let positions = Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0.centre) })
        for node in result where node.id != LiveMapGraph.centreID {
            let from = positions[node.parent ?? LiveMapGraph.centreID] ?? .zero
            let to = node.centre
            let dx = to.x - from.x, dy = to.y - from.y
            var path = Path(); path.move(to: from)
            path.addCurve(to: to, control1: CGPoint(x: from.x + dx * 0.25 - dy * 0.08, y: from.y + dy * 0.25 + dx * 0.08),
                          control2: CGPoint(x: from.x + dx * 0.75 - dy * 0.08, y: from.y + dy * 0.75 + dx * 0.08))
            routes.append(Edge(child: node.id, path: path))
        }
        nodes = result; edges = routes; sectors = sectorList
        bounds = (result.map(\.frame) + sectorList.map { CGRect(x: $0.label.x - 144, y: $0.label.y - 16, width: 288, height: 32) })
            .reduce(coreFrame) { $0.union($1) }.insetBy(dx: -8, dy: -8)
    }
    func hit(_ point: CGPoint, scale: CGFloat = 1) -> Node? { nodes.reversed().first { $0.frame.union($0.displayedFace(scale: scale)).contains(point) } }
    func visible(in world: CGRect) -> [Node] { nodes.filter { $0.frame.intersects(world) } }
}
