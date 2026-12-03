import AppKit
import SwiftUI

/// Live process evidence plus current work, children and a bounded turn grace.
enum LiveMapGraph {
    static let grace: TimeInterval = 300
    static let centreID = "pulsar-orchestrator"
    static func rows(flow: RoutingFlowSnapshot, live: LiveSessionsSnapshot, missions: MissionBoard,
                     waiting: Set<String> = [], at now: Date = Date()) -> [LiveSession] {
        let seats = Set([flow.seat?.id, flow.team?.id].compactMap { $0 })
        let all = Dictionary(live.sessions.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        func seat(_ row: LiveSession) -> Bool {
            let refs = [row.id, row.cliSessionId].compactMap { $0 }
            return refs.contains { ref in seats.contains(ref) || seats.contains("local_" + ref) || (ref.hasPrefix("local_") && seats.contains(String(ref.dropFirst(6)))) }
                || row.recoverySeat?.lowercased() == "orchestrator"
        }
        func eligible(_ row: LiveSession) -> Bool {
            if seat(row) && row.isRunning { return true }
            // A routine or tucked session that is mid-turn is running work like any other.
            if row.processBusy == true || row.runsCommand == true { return !row.isArchived }
            // A running process with a background job is working even while a reply waits.
            let background = row.isRunning && row.processBusy == nil && row.recoveryEvidence?.backgroundJobs.isEmpty == false
            return !row.isExcluded && !row.isArchived && !row.isRetired
                && row.recoveryEvidence?.exited != true && row.recoveryEvidence?.intentionallyStopped != true
                && (background || ((row.waitingOn != nil || !row.hasPendingAttention && row.state != .waiting_on_user) && !waiting.contains(row.id)))
                && flow.sources[row.id].map { !$0.excludedFromFlow && !$0.isRetired && !$0.isTucked && !$0.isSuperseded } != false
        }
        func hasProcess(_ row: LiveSession) -> Bool {
            var current = row, seen = Set<String>()
            while seen.insert(current.id).inserted {
                if current.isRunning { return true }
                guard let parent = current.parentId, let owner = all[parent], eligible(owner) else { return false }
                current = owner
            }
            return false
        }
        func working(_ row: LiveSession) -> Bool {
            guard eligible(row), hasProcess(row) else { return false }
            // Pulsar is already the centre; its own session is a node only while it works.
            if seat(row) && row.isRunning { return row.processBusy != false || row.runsCommand == true }
            if row.parentId != nil {
                // Open tool calls stay until they end; a silent thought leaves at its limit.
                if row.isAgent, row.externalWorker != true, row.state == .thinking, now.timeIntervalSince(row.lastActivityAt) >= LiveSession.quietLimit { return false }
                return row.state != .ended && (row.state == .thinking || row.state == .tool || row.isRunning) }
            // The process says whether a turn is running; transcripts only guess.
            if let busy = row.processBusy { return busy || row.runsCommand == true }
            let evidence = row.recoveryEvidence
            let background = evidence.map { !$0.backgroundJobs.isEmpty || $0.toolNames.values.contains { ["Agent", "Task", "Monitor"].contains($0) } } == true
            let midTurn = row.state == .thinking || row.state == .tool || evidence?.midTurn == true
            let age = now.timeIntervalSince(row.lastTurnEndedAt ?? row.lastActivityAt)
            let turnFinished = row.lastTurnEndedAt != nil || evidence?.turnEnded == true
            let completedTurn = row.state != .ended || row.lastTurnEndedAt != nil
            let recent = completedTurn && turnFinished && age >= -0.001 && age < grace
            return background || midTurn || recent
        }
        var rows = all.filter { working($0.value) }
        // A live child keeps its owning session visible between turns.
        for child in Array(rows.values) {
            var parent = child.parentId, seen = Set<String>()
            while let id = parent, seen.insert(id).inserted, let owner = all[id], eligible(owner), hasProcess(owner) {
                rows[id] = owner; parent = owner.parentId
            }
        }
        var counts: [String: Int] = [:]
        for (id, row) in all {
            let reason: String
            if rows[id] != nil { reason = "included" }
            else if row.isExcluded { reason = "excluded" }
            else if row.isArchived { reason = "archived" }
            else if row.isRetired { reason = "retired" }
            else if row.hasPendingAttention || row.state == .waiting_on_user || waiting.contains(id) { reason = "waiting" }
            else if row.recoveryEvidence?.exited == true || row.recoveryEvidence?.intentionallyStopped == true { reason = "stopped" }
            else if flow.sources[id].map({ $0.excludedFromFlow || $0.isRetired || $0.isTucked || $0.isSuperseded }) == true { reason = "source_excluded" }
            else if !hasProcess(row) { reason = "no_process" }
            else { reason = "inactive" }
            counts[reason, default: 0] += 1
        }
        LocalEvents.shared.record("map.filter", surface: "map", props: ["counts": counts, "included": rows.count, "excluded": all.count - rows.count, "ids": Array(rows.keys.sorted().prefix(24))])
        let missionIDs = Dictionary(missions.missions.flatMap { mission in
            (Array(mission.sessionIDs) + mission.liveSessions.map(\.id)).map { ($0, mission.id) }
        }, uniquingKeysWith: { a, b in min(a, b) })
        for id in rows.keys.sorted() {
            guard var row = rows[id] else { continue }
            row.mission = row.mission ?? missionIDs[id] ?? row.cliSessionId.flatMap { missionIDs[$0] }
            rows[id] = row
        }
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
        let raw = row.taskBrief ?? row.title, task = SessionTitle.plain(row.id.contains("/fan-") ? raw : UserFacingText.task(raw))
        if row.id.contains("/fan-") { return task }
        if row.parentId != nil {
            let name = DroneRegistry.speaker(for: row.castCategory).name
            return task.isEmpty || task == name || task == "Agent" ? name : name + " · " + task
        }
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
        let step = upper / 128
        var high = upper, bestScale = low, bestOccupancy: CGFloat = 0
        func occupancy(_ scale: CGFloat) -> CGFloat {
            let bounds = scene.centredBounds(scale: scale, zoom: 1)
            return max(bounds.width * scale / max(1, viewport.width), bounds.height * scale / max(1, viewport.height))
        }
        // Name placement has discrete slots. Search for the fullest fitting
        // composition, rather than stopping at the first (possibly sparse) slot.
        for index in stride(from: 128, through: 1, by: -1) {
            let scale = CGFloat(index) * step, fill = occupancy(scale)
            if fill <= 0.8 && fill > bestOccupancy {
                bestScale = scale; bestOccupancy = fill
                low = scale; high = scale + step
            }
        }
        for _ in 0..<24 {
            let scale = (low + high) / 2, fill = occupancy(scale)
            if fill <= 0.8 {
                low = scale
                if fill > bestOccupancy { bestScale = scale; bestOccupancy = fill }
            } else { high = scale }
        }
        // Alone, Pulsar keeps its ordinary size instead of filling the map.
        low = scene.nodes.count == 1 ? min(1, bestScale) : bestScale
        let bounds = scene.centredBounds(scale: low, zoom: 1)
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
    struct Edge: Sendable {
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
        var face: CGRect
        var card: CGRect?
        let stacked: Bool
        var opacity: Double = 1
        var nameFrame: CGRect? = nil
        var bounds: CGRect { card?.union(face) ?? face }
    }
    struct StackCount { let owner: String; let hidden: Int; var frame: CGRect }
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
    private var geometryCache = PresentationCache()
    struct Sector { let id: String; let title: String; let start: Double; let sweep: Double; let count: Int; let members: Set<String> }
    struct DisplaySector { let id: String; let title: String; let frame: CGRect; let heading: CGRect }
    var nodes: [Node]
    var edges: [Edge] { presentation(scale: 1, zoom: 3).edges }
    let sectors: [Sector]
    var bounds: CGRect
    let signature: [String]
    static let cardWidth: CGFloat = 300
    static let satelliteSize: CGFloat = 30
    static func signature(_ rows: [LiveSession], missions: MissionBoard) -> [String] {
        rows.map { [$0.id, $0.parentId ?? "", LiveMapGraph.title($0), $0.castCategory, $0.mission ?? ""].joined(separator: "\u{1f}") }
            + missions.missions.map { $0.id + $0.title }
            + [AgentPresentation.shared.personasEnabled ? "personas" : "roles"]
    }
    var collapsedGroups: [String: Set<String>] = [:]
    var expandedFamilies: Set<String> = []
    init(rows inputRows: [LiveSession], missions: MissionBoard = MissionBoard(), expanded: Set<String> = []) {
        var rows = inputRows
        let parents = Set(rows.compactMap(\.parentId))
        let groups = Dictionary(grouping: rows.filter { $0.parentId != nil && !parents.contains($0.id) }, by: { ($0.parentId ?? "") + "/fan-" + $0.castCategory })
        for id in groups.keys.sorted() {
            guard let siblings = groups[id], siblings.count > 6 else { continue }
            if expanded.contains(id) {
                if let parent = siblings.first?.parentId { expandedFamilies.insert(parent) }
                continue
            }
            let members = Set(siblings.map(\.id))
            collapsedGroups[id] = members
            rows.removeAll { members.contains($0.id) }
            var group = siblings.sorted { $0.id < $1.id }[0]
            group.id = id
            group.taskBrief = nil
            group.title = DroneRegistry.speaker(for: group.castCategory).name + " ×" + String(siblings.count)
            rows.append(group)
        }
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
            face: CGRect(x: -28, y: -28, width: 56, height: 56), title: rows.isEmpty ? "Idle" : (AgentPresentation.shared.personasEnabled ? "Pulsar" : DroneRegistry.role(for: "pulsar")), category: "pulsar"))
        let titleFonts: [CGFloat: NSFont] = [12: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                            15: NSFont.systemFont(ofSize: 15, weight: .semibold)]
        func textHeight(_ text: String, width: CGFloat, size: CGFloat) -> CGFloat {
            let rect = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: titleFonts[size]!])
            return ceil(rect.height / 8) * 8
        }
        func size(_ row: LiveSession) -> CGSize {
            if parent[row.id] != nil { return CGSize(width: 128, height: 48 + textHeight(LiveMapGraph.title(row), width: 128, size: 12)) }
            return CGSize(width: Self.cardWidth, height: max(120, textHeight(LiveMapGraph.title(row), width: 220, size: 15) + 88))
        }
        // A compact tree occupies its actual rectangular footprint. Recursive orbit
        // disks made a single grandchild push its whole family far across the canvas.
        var familySizes: [String: CGSize] = [:]
        func familySize(_ row: LiveSession) -> CGSize {
            if let cached = familySizes[row.id] { return cached }
            let own = size(row), kids = (children[row.id] ?? []).sorted { $0.id < $1.id }
            let sizes = kids.map(familySize)
            let result = CGSize(width: own.width + (sizes.isEmpty ? 0 : 56 + (sizes.map(\.width).max() ?? 0)),
                height: max(own.height, sizes.reduce(0) { $0 + $1.height } + CGFloat(max(0, kids.count - 1)) * 36))
            familySizes[row.id] = result
            return result
        }
        func place(_ row: LiveSession, at origin: CGPoint) {
            let own = size(row), family = familySize(row)
            let frame = CGRect(x: origin.x, y: origin.y + (family.height - own.height) / 2, width: own.width, height: own.height)
            let satellite = parent[row.id] != nil
            let diameter: CGFloat = satellite ? Self.satelliteSize : 32
            let face = CGRect(x: satellite ? frame.midX - diameter / 2 : frame.minX + 16,
                y: frame.minY + (satellite ? 0 : 16), width: diameter, height: diameter)
            result.append(Node(id: row.id, parent: parent[row.id], frame: frame, face: face,
                title: LiveMapGraph.title(row), category: row.castCategory))
            let kids = (children[row.id] ?? []).sorted { ($0.castCategory, $0.id) < ($1.castCategory, $1.id) }
            let height = kids.reduce(CGFloat(0)) { $0 + familySize($1).height } + CGFloat(max(0, kids.count - 1)) * 36
            var y = origin.y + (family.height - height) / 2
            let fans = Dictionary(grouping: kids, by: \.castCategory)
            for child in kids {
                let fan = fans[child.castCategory] ?? []
                let index = fan.firstIndex { $0.id == child.id } ?? 0
                let phase = fan.count > 1 ? Double(index) / Double(fan.count - 1) : 0
                let arc = fan.count > 1 ? CGFloat(sin(phase * .pi)) * 48 : 0
                place(child, at: CGPoint(x: frame.maxX + 56 + arc, y: y))
                y += familySize(child).height + 36
            }
        }
        let roots = rows.filter { parent[$0.id] == nil }
        let unassigned = roots.filter { $0.mission == nil }.sorted { $0.id < $1.id }
        let lanes = Dictionary(uniqueKeysWithValues: unassigned.enumerated().map { ($0.element.id, $0.offset / 4) })
        let grouped = Dictionary(grouping: roots, by: { $0.mission ?? "unassigned-" + String(lanes[$0.id] ?? 0) })
        let keys = grouped.keys.sorted()
        let groupSizes = keys.map { key -> CGSize in
            let sizes = grouped[key]!.map(familySize)
            return CGSize(width: max(300, sizes.map(\.width).max() ?? 0) + 64,
                height: sizes.reduce(0) { $0 + $1.height } + CGFloat(max(0, sizes.count - 1)) * 56 + 88)
        }
        // Balanced shelves radiate either side of the fixed core. Bound a live
        // shelf to four roots so screen-sized overview labels can still fit.
        let columnWidth = (groupSizes.map(\.width).max() ?? 0) + 64
        var sectorList: [Sector] = []
        let total = max(1, rows.count)
        func itemCount(_ row: LiveSession) -> Int { 1 + (children[row.id] ?? []).reduce(0) { $0 + itemCount($1) } }
        var start = -Double.pi / 2
        for (index, key) in keys.enumerated() {
            let group = grouped[key]!.sorted { $0.id < $1.id }, groupSize = groupSizes[index]
            let x = 200 + CGFloat(index / 2) * columnWidth
            let y = -groupSize.height / 2
            let groupStart = result.count
            var rowY = y + 56
            for root in group {
                place(root, at: CGPoint(x: x + 32, y: rowY))
                rowY += familySize(root).height + 56
            }
            if !index.isMultiple(of: 2) {
                for i in groupStart..<result.count {
                    let node = result[i]
                    let reflected = CGRect(x: -node.frame.maxX, y: node.frame.minY, width: node.frame.width, height: node.frame.height)
                    let face = node.face.offsetBy(dx: reflected.minX - node.frame.minX, dy: 0)
                    result[i] = Node(id: node.id, parent: node.parent, frame: reflected, face: face, title: node.title, category: node.category)
                }
            }
            let count = group.reduce(0) { $0 + itemCount($1) }
            let sweep = 2 * .pi * Double(count) / Double(total)
            let title = missions.missions.first { $0.id == key || $0.history.contains { $0.id == key || $0.mission == key } }?.title ?? (key.hasPrefix("unassigned-") ? "Live work" : key)
            sectorList.append(Sector(id: key, title: (key.hasPrefix("unassigned-") ? "LIVE WORK" : (group.contains { LiveMapGraph.title($0) == SessionTitle.plain(title) } ? "MISSION GROUP" : SessionTitle.plain(title).uppercased())) + " · " + plural(count, "NODE", "NODES"), start: start, sweep: sweep, count: count,
                members: Set(result.dropFirst(groupStart).map(\.id))))
            start += sweep
        }
        nodes = result; sectors = sectorList
        bounds = result.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -32, dy: -56)
    }
    struct Fade {
        let from: Double
        let to: Double
        let began: Date
        func opacity(at now: Date) -> Double {
            let t = min(1, max(0, now.timeIntervalSince(began) / 0.4))
            return from + (to - from) * t
        }
    }
    var fades: [String: Fade] = [:]
    var animationEnd: Date? { fades.values.map { $0.began.addingTimeInterval(0.4) }.max() }
    func opacity(_ id: String, at now: Date) -> Double { fades[id]?.opacity(at: now) ?? 1 }

    /// Diff identities, retaining surviving geometry and departing instances for a
    /// crossfade. The centre never participates in removal or appearance fades.
    func reconciling(_ previous: LiveMapScene, at now: Date) -> LiveMapScene {
        var next = self
        next.geometryCache = PresentationCache()
        let old = Dictionary(uniqueKeysWithValues: previous.nodes.map { ($0.id, $0) })
        let desired = Set(nodes.map(\.id))
        next.nodes = nodes.map { node in
            guard node.id != LiveMapGraph.centreID, let prior = old[node.id] else { return node }
            return Node(id: node.id, parent: node.parent, frame: prior.frame, face: prior.face, title: node.title, category: node.category)
        }
        let survivors = next.nodes.filter { old[$0.id] != nil }
        var placed = survivors
        for index in next.nodes.indices where old[next.nodes[index].id] == nil {
            let node = next.nodes[index]
            var frame = node.frame
            while let collision = placed.first(where: { $0.frame.insetBy(dx: -16, dy: -16).intersects(frame) }) {
                frame.origin.y = collision.frame.maxY + 32
            }
            let dy = frame.minY - node.frame.minY
            next.nodes[index] = Node(id: node.id, parent: node.parent, frame: frame,
                face: node.face.offsetBy(dx: 0, dy: dy), title: node.title, category: node.category)
            placed.append(next.nodes[index])
        }
        for node in nodes where node.id != LiveMapGraph.centreID {
            let alpha = old[node.id].map { _ in previous.opacity(node.id, at: now) } ?? 0
            if alpha < 1 { next.fades[node.id] = Fade(from: alpha, to: 1, began: now) }
        }
        for node in previous.nodes where !desired.contains(node.id) && previous.opacity(node.id, at: now) > 0 {
            next.nodes.append(node)
            let prior = previous.fades[node.id]
            next.fades[node.id] = prior?.to == 0 ? prior : Fade(from: previous.opacity(node.id, at: now), to: 0, began: now)
        }
        next.bounds = next.nodes.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -32, dy: -56)
        return next
    }
    func settled() -> LiveMapScene {
        var next = self
        next.geometryCache = PresentationCache()
        next.nodes.removeAll { fades[$0.id]?.to == 0 }
        next.fades = [:]
        next.bounds = next.nodes.map(\.frame).reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -32, dy: -56)
        return next
    }

    /// Painted membership regions are measured from the actual LOD, including names
    /// and collapsed counts, so Fit and the renderer agree about every boundary.
    func displayedSectors(_ display: Presentation, scale: CGFloat) -> [DisplaySector] {
        let unit = 1 / scale
        return sectors.compactMap { sector in
            let members = display.nodes.filter { sector.members.contains($0.node.id) }
            guard !members.isEmpty else { return nil }
            let frames = members.flatMap { [$0.bounds] + ($0.nameFrame.map { [$0] } ?? []) }
                + display.counts.filter { sector.members.contains($0.owner) }.map(\.frame)
            let content = frames.reduce(CGRect.null) { $0.union($1) }
            let frame = content.insetBy(dx: -16 * unit, dy: -16 * unit)
            let heading = CGRect(x: frame.minX + 8 * unit, y: frame.minY - 28 * unit,
                width: max(frame.width - 16 * unit, 132 * unit), height: 20 * unit)
            return DisplaySector(id: sector.id, title: sector.title,
                frame: CGRect(x: frame.minX, y: heading.minY - 8 * unit, width: max(frame.width, heading.width + 16 * unit), height: frame.maxY - heading.minY + 8 * unit), heading: heading)
        }
    }
    /// The width is in world units; the minimum is one screen pixel at 1× backing.
    /// Use the short dimension for tiles, diameter for heads, and head size for links.
    static func keyline(size: CGFloat, scale: CGFloat) -> CGFloat {
        max(size * 0.08, 1 / max(scale, 0.0001))
    }

    /// All input methods share aggregation and geometry. At overview scale, complete
    /// families collapse into a count on their parent; visible children stay named.
    func presentation(scale: CGFloat, zoom: CGFloat) -> Presentation {
        let cache = geometryCache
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
            if node.parent != nil && expansion == 0 && !expandedFamilies.contains(root(node)) { continue }
            var face = node.displayedFace(scale: scale)
            let card = node.parent == nil && !core && LiveMapRenderer.detail(scale: scale) == .card ? node.frame : nil
            if card == nil {
                let initial = face, gap = 12 / scale
                let membership = sectors.first { $0.members.contains(node.id) }?.members ?? []
                func blocked(_ rect: CGRect) -> Bool {
                    displayed.contains { item in
                        guard membership.contains(item.node.id) else { return false }
                        var bounds = item.bounds
                        if item.node.id == LiveMapGraph.centreID {
                            bounds = bounds.union(CGRect(x: item.face.midX - 56 / scale, y: item.face.maxY + 8 / scale, width: 112 / scale, height: 44 / scale))
                        }
                        return bounds.insetBy(dx: -gap, dy: -gap).intersects(rect)
                    }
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
                guard !expandedFamilies.contains(item.node.id), let family = families[item.node.id] else { continue }
                let unit = 1 / scale, anchor = item.card ?? item.face
                var badge = CGRect(x: anchor.maxX + 4 * unit, y: anchor.minY,
                                   width: 100 * unit, height: 22 * unit)
                while displayed.contains(where: { item in
                    guard item.node.id != LiveMapGraph.centreID else { return false }
                    let bounds = item.node.id == LiveMapGraph.centreID ? item.bounds.union(CGRect(x: item.face.midX - 56 * unit, y: item.face.maxY + 8 * unit, width: 112 * unit, height: 44 * unit)) : item.bounds
                    return bounds.insetBy(dx: -4 * unit, dy: -4 * unit).intersects(badge)
                }) || counts.contains(where: { $0.frame.intersects(badge) }) {
                    badge.origin.y += 26 * unit
                }
                counts.append(StackCount(owner: item.node.id, hidden: family.count, frame: badge))
            }
        }
        // Reserve readable name rectangles after all heads/cards are known. Keep
        // names near their head, choosing the first free slot if neighbouring labels
        // would collide. The renderer and tests use these exact rectangles.
        let unit = 1 / scale
        let nameFont = NSFont.systemFont(ofSize: max(12, 12 / scale), weight: .medium)
        for i in displayed.indices {
            let item = displayed[i]
            guard item.node.id != LiveMapGraph.centreID, item.card == nil else { continue }
            let naturalWidth = (item.node.title as NSString).size(withAttributes: [.font: nameFont]).width
            let width = max(132 / scale, max(item.node.frame.width, min(224 / scale, naturalWidth + 8 / scale)))
            let measured = (item.node.title as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: nameFont])
            let height = max(20 / scale, ceil(measured.height) + 24 / scale)
            let labelX = counts.contains { $0.owner == item.node.id } ? item.face.minX : item.face.midX - width / 2
            var label = CGRect(x: labelX, y: item.face.maxY + 8 / scale, width: width, height: height)
            let membership = sectors.first { $0.members.contains(item.node.id) }?.members ?? []
            // Other sectors move as complete regions below. Do not let a foreign
            // label push this name away from its own head before that packing pass.
            let neighbours = displayed.filter { membership.contains($0.node.id) }
            let nameObstacles = neighbours.compactMap(\.nameFrame)
                + counts.filter { membership.contains($0.owner) }.map(\.frame)
            func blocked(_ frame: CGRect) -> Bool {
                nameObstacles.contains { $0.intersects(frame) } || neighbours.contains { $0.bounds.insetBy(dx: -2 / scale, dy: -2 / scale).intersects(frame) }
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
            displayed[i].nameFrame = label
        }
        // Screen-sized labels can grow past the original shelf at overview LOD.
        // Move the whole owning group together, retaining its tree and a clear gutter.
        let coreRegions: [CGRect] = displayed.filter { $0.node.id == LiveMapGraph.centreID }.map {
            $0.bounds.union(CGRect(x: $0.face.midX - 56 * unit, y: $0.face.maxY + 8 * unit, width: 112 * unit, height: 44 * unit))
        }
        var placed: [CGRect] = []
        for sector in sectors {
            let current = Presentation(nodes: displayed, edges: [], counts: counts, expansion: expansion)
            guard let region = displayedSectors(current, scale: scale).first(where: { $0.id == sector.id }) else { continue }
            var frame = region.frame
            if let core = coreRegions.first(where: { $0.insetBy(dx: -12 * unit, dy: -12 * unit).intersects(frame) }) {
                frame.origin.x = nodes.first(where: { sector.members.contains($0.id) })!.frame.midX < 0 ? core.minX - 24 * unit - frame.width : core.maxX + 24 * unit
            }
            while let collision = placed.first(where: { $0.insetBy(dx: -12 * unit, dy: -12 * unit).intersects(frame) }) {
                frame.origin.y = collision.maxY + 24 * unit
            }
            let dx = frame.minX - region.frame.minX, dy = frame.minY - region.frame.minY
            if dx != 0 || dy != 0 {
                for i in displayed.indices where sector.members.contains(displayed[i].node.id) {
                    displayed[i].face = displayed[i].face.offsetBy(dx: dx, dy: dy)
                    displayed[i].card = displayed[i].card?.offsetBy(dx: dx, dy: dy)
                    displayed[i].nameFrame = displayed[i].nameFrame?.offsetBy(dx: dx, dy: dy)
                }
                for i in counts.indices where sector.members.contains(counts[i].owner) { counts[i].frame.origin.x += dx; counts[i].frame.origin.y += dy }
            }
            placed.append(frame)
        }
        // Geometry always supplies cheap straight links. Routing is exclusively an
        // asynchronous cache operation; drawing, hit tests and detail anchors cannot route.
        let positions = Dictionary(uniqueKeysWithValues: displayed.map { ($0.node.id, $0) })
        let routes = displayed.compactMap { item -> Edge? in
            guard item.node.id != LiveMapGraph.centreID,
                  let owner = positions[item.node.parent ?? LiveMapGraph.centreID] else { return nil }
            return Edge(child: item.node.id, points: Self.straight(from: owner.bounds, to: item.bounds, clearance: 1 / scale))
        }
        let value = Presentation(nodes: displayed, edges: routes, counts: counts, expansion: expansion)
        cache.scale = scale; cache.zoom = zoom; cache.value = value
        return value
    }

    func centredBounds(scale: CGFloat, zoom: CGFloat) -> CGRect {
        let rect = visibleBounds(scale: scale, zoom: zoom)
        let x = max(abs(rect.minX), abs(rect.maxX)), y = max(abs(rect.minY), abs(rect.maxY))
        return CGRect(x: -x, y: -y, width: x * 2, height: y * 2)
    }

    func visibleBounds(scale: CGFloat, zoom: CGFloat) -> CGRect {
        let display = presentation(scale: scale, zoom: zoom)
        var frames = display.nodes.flatMap { item in [item.bounds] + (item.nameFrame.map { [$0] } ?? []) }
        frames += display.counts.map(\.frame)
        let unit = 1 / scale
        frames += displayedSectors(display, scale: scale).map(\.frame)
        if let core = display.nodes.first(where: { $0.node.id == LiveMapGraph.centreID }) {
            frames.append(CGRect(x: core.face.midX - 56 * unit, y: core.face.maxY + 8 * unit, width: 112 * unit, height: 44 * unit))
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

    static func straight(from source: CGRect, to target: CGRect, clearance: CGFloat) -> [CGPoint] {
        func port(_ rect: CGRect, toward p: CGPoint) -> CGPoint {
            let c = CGPoint(x: rect.midX, y: rect.midY), dx = p.x - c.x, dy = p.y - c.y
            guard abs(dx) + abs(dy) > 0.000001 else { return c }
            let t = min(abs(dx) < 0.000001 ? .infinity : (rect.width / 2 + clearance) / abs(dx),
                        abs(dy) < 0.000001 ? .infinity : (rect.height / 2 + clearance) / abs(dy))
            return CGPoint(x: c.x + dx * t, y: c.y + dy * t)
        }
        return [port(source, toward: CGPoint(x: target.midX, y: target.midY)),
                port(target, toward: CGPoint(x: source.midX, y: source.midY))]
    }

    /// Bounded orthogonal routing. Bounding-box filtering precedes exact segment
    /// intersection; dense or expired routes keep their straight-line placeholder.
    static func route(from source: CGRect, to target: CGRect, avoiding obstacles: [CGRect], clearance: CGFloat,
                      deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 0.004,
                      clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> [CGPoint] {
        let fallback = straight(from: source, to: target, clearance: clearance)
        let expires = min(deadline, clock() + 0.0005)
        guard !Task.isCancelled, clock() < expires else { return fallback }
        let a = CGPoint(x: source.midX, y: source.midY), b = CGPoint(x: target.midX, y: target.midY)
        let corridor = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            .insetBy(dx: -clearance * 4, dy: -clearance * 4)
        var nearby: [CGRect] = []
        var considered = Set<Int>()
        for (index, rect) in obstacles.enumerated() {
            guard !Task.isCancelled, clock() < expires else { return fallback }
            if rect.intersects(corridor) {
                guard nearby.count < 32 else { return fallback }
                nearby.append(rect); considered.insert(index)
            }
        }
        func candidate(_ via: [CGPoint]) -> [CGPoint]? {
            guard clock() < expires else { return nil }
            let first = via.first ?? b, last = via.last ?? a
            let points = [straight(from: source, to: CGRect(x: first.x, y: first.y, width: 0, height: 0), clearance: clearance)[0]]
                + via + [straight(from: target, to: CGRect(x: last.x, y: last.y, width: 0, height: 0), clearance: clearance)[0]]
            for (p, q) in zip(points, points.dropFirst()) {
                let box = CGRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(p.x - q.x), height: abs(p.y - q.y)).insetBy(dx: -0.001, dy: -0.001)
                // Check all intersecting boxes, even outside the direct corridor,
                // but bound work by the deadline. Far boxes never reach segment().
                for (index, rect) in obstacles.enumerated() {
                    guard clock() < expires else { return nil }
                    guard rect.intersects(box) else { continue }
                    if !considered.contains(index) {
                        guard considered.count < 32 else { return nil }
                        considered.insert(index)
                    }
                    guard clock() < expires else { return nil }
                    if segment(p, q, intersects: rect) { return nil }
                }
            }
            return points
        }
        if let direct = candidate([]) { return direct }
        if let bend = candidate([CGPoint(x: a.x, y: b.y)]) { return bend }
        if let bend = candidate([CGPoint(x: b.x, y: a.y)]) { return bend }
        for rect in nearby {
            guard !Task.isCancelled, clock() < expires else { return fallback }
            for x in [rect.minX - clearance, rect.maxX + clearance] {
                if let path = candidate([CGPoint(x: x, y: a.y), CGPoint(x: x, y: b.y)]) { return path }
            }
            for y in [rect.minY - clearance, rect.maxY + clearance] {
                if let path = candidate([CGPoint(x: a.x, y: y), CGPoint(x: b.x, y: y)]) { return path }
            }
        }
        return fallback
    }

    func hit(_ point: CGPoint, scale: CGFloat = 1, zoom: CGFloat = 3) -> Node? {
        presentation(scale: scale, zoom: zoom).nodes.reversed().first { $0.bounds.contains(point) }?.node
    }
    func visible(in world: CGRect) -> [Node] { nodes.filter { $0.frame.intersects(world) } }
}

/// Transport health is separate from valid zero-active membership. Empty reads
/// after a successful snapshot are incomplete evidence, never a removal event.
struct LiveMapFetchState {
    private(set) var lastSnapshot: LiveSessionsSnapshot?
    private(set) var unhealthySince: Date?
    mutating func receive(_ snapshot: LiveSessionsSnapshot, at now: Date) -> LiveSessionsSnapshot? {
        // One unreadable input must not freeze the map: draw what was read and show the
        // stale hint. Only an empty result during a failure keeps the last known state.
        if snapshot.sessions.isEmpty && (snapshot.readerError != nil || lastSnapshot?.sessions.isEmpty == false) {
            if unhealthySince == nil { unhealthySince = now }
            return nil
        }
        if snapshot.readerError == nil { unhealthySince = nil }
        else if unhealthySince == nil { unhealthySince = now }
        lastSnapshot = snapshot
        return snapshot
    }
    func stale(at now: Date) -> Bool { unhealthySince.map { now.timeIntervalSince($0) >= 10 } ?? false }
}
