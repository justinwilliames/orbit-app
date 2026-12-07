import CoreGraphics
import Foundation

/// Where everything on the live map sits: Pulsar in the middle, everyone he runs fanned out
/// around him through the full circle, and each one's own agents on a further ring inside its
/// sector, so no two families cross. Rings grow with the count until nothing touches, and the
/// canvas grows past the panel when it must: the map pans, it never squeezes.
///
/// Every node is a card: a face on the side nearer Pulsar and words on the far side. Lines are
/// curves from a parent card's far edge (Pulsar's outer ring) to its child's face, so no line
/// crosses an agent's words; Pulsar's own words sit on a plate over his lines.
struct StackedMapLayout: Equatable {
    struct Job: Equatable, Sendable {
        var id: String
        /// Started by the job itself.
        var agents: [String]
        /// Started by another agent: starter to its own agents.
        var nested: [String: [String]] = [:]
        /// Agents the Orchestrator started itself hang straight off Pulsar.
        var headless = false
        /// Everyone under `id`, however deep.
        func below(_ id: String) -> Int { (nested[id] ?? []).reduce(0) { $0 + 1 + below($1) } }
        var total: Int { agents.reduce(0) { $0 + 1 + below($1) } }
    }
    /// Kept for callers that hand the last layout back; the radial layout is a pure function of the work.
    struct Seats: Equatable {
        var panel: CGSize = .zero
    }
    enum Style: Equatable { case pulsar, job, agent, compact, named, small, tiny }
    struct Item: Equatable, Identifiable {
        var node: MapGeometry.Node
        var style: Style
        /// The card's words, on the side away from Pulsar.
        var words: CGRect
        /// Changes when the node moves to another ring or side.
        var place: String
        /// Words above the face.
        var above = false
        var id: String { node.id }
    }

    var geometry = MapGeometry()
    var items: [Item] = []
    var seats = Seats()
    var bare = false
    var rows = 1
    var size: CGSize { geometry.size }
    var solids: [CGRect] { items.map(\.node.frame) }

    static let pulsarHeight: CGFloat = 134, pulsarRadius: CGFloat = 32, hubDrop: CGFloat = 40
    static let face: CGFloat = 36, wordsWidth: CGFloat = 124, wordsHeight: CGFloat = 44
    static let margin: CGFloat = 24
    /// The least clear space between any two cards, and between a line and any card it does not join.
    static let gap: CGFloat = 10
    /// Lines leave Pulsar at his outer ring, not at the edge of his block.
    static let hubRing: CGFloat = 41

    // MARK: Tree

    private struct Branch {
        let id: String
        let kind: MapGeometry.Node.Kind
        var children: [Branch]
        var leaves: Int { children.isEmpty ? 1 : children.reduce(0) { $0 + $1.leaves } }
    }
    private static func tree(_ jobs: [Job]) -> [Branch] {
        func agent(_ id: String, _ job: Job) -> Branch { Branch(id: id, kind: .agent, children: (job.nested[id] ?? []).map { agent($0, job) }) }
        var top: [Branch] = []
        for job in jobs {
            let agents = job.agents.map { agent($0, job) }
            if job.headless { top += agents } else { top.append(Branch(id: job.id, kind: .job, children: agents)) }
        }
        return top
    }

    // MARK: Cards

    enum Side { case right, left, down, up }
    static func side(_ angle: Double) -> Side {
        let c = cos(angle), s = sin(angle)
        if c >= 0.6 { return .right }
        if c <= -0.6 { return .left }
        return s >= 0 ? .down : .up
    }
    /// Face centre at `f`; the card and its words for that side, and where its own lines leave it.
    static func card(_ f: CGPoint, side: Side, radius r: CGFloat) -> (frame: CGRect, words: CGRect, out: CGPoint, axis: CGVector) {
        let w = wordsWidth, h = wordsHeight
        switch side {
        case .right:
            let words = CGRect(x: f.x + r + 6, y: f.y - h / 2, width: w, height: h)
            let frame = CGRect(x: f.x - r, y: f.y - h / 2, width: words.maxX - (f.x - r), height: h)
            return (frame, words, CGPoint(x: frame.maxX, y: f.y), CGVector(dx: 1, dy: 0))
        case .left:
            let words = CGRect(x: f.x - r - 6 - w, y: f.y - h / 2, width: w, height: h)
            let frame = CGRect(x: words.minX, y: f.y - h / 2, width: f.x + r - words.minX, height: h)
            return (frame, words, CGPoint(x: frame.minX, y: f.y), CGVector(dx: -1, dy: 0))
        case .down:
            let words = CGRect(x: f.x - (w + 12) / 2, y: f.y + r + 2, width: w + 12, height: h)
            let frame = CGRect(x: words.minX, y: f.y - r, width: words.width, height: words.maxY - (f.y - r))
            return (frame, words, CGPoint(x: f.x, y: frame.maxY), CGVector(dx: 0, dy: 1))
        case .up:
            let words = CGRect(x: f.x - (w + 12) / 2, y: f.y - r - 2 - h, width: w + 12, height: h)
            let frame = CGRect(x: words.minX, y: words.minY, width: words.width, height: f.y + r - words.minY)
            return (frame, words, CGPoint(x: f.x, y: frame.minY), CGVector(dx: 0, dy: -1))
        }
    }
    /// Pulsar's block, face centre at the origin.
    static let hubFrame = CGRect(x: -70, y: -hubDrop, width: 140, height: pulsarHeight)

    // MARK: Make

    static func make(jobs: [Job], size: CGSize, seats: Seats = Seats()) -> Self {
        let top = tree(jobs)
        // Widen until nothing touches and no line crosses another; the canvas grows to suit.
        // Families move apart first; a family's own fan opens wider only now and then.
        // Big steps out until it is clear, then halve back towards the tightest clear spacing.
        func scales(_ t: Double) -> (CGFloat, CGFloat) { (CGFloat(pow(1.2, t)), CGFloat(pow(1.07, t))) }
        var best = build(top, ring: 1, fan: 1, panel: size)
        if !best.clear {
            var low = 0.0, high = 0.0
            repeat {
                low = high; high += 1
                let (ring, fan) = scales(high)
                best = build(top, ring: ring, fan: fan, panel: size)
            } while !best.clear && high < 40
            for _ in 0..<4 where best.clear {
                let middle = (low + high) / 2, (ring, fan) = scales(middle), next = build(top, ring: ring, fan: fan, panel: size)
                if next.clear { best = next; high = middle } else { low = middle }
            }
        }
        var result = best.layout
        result.seats = Seats(panel: size)
        return result
    }

    private struct Card {
        var id: String, parent: String?, kind: MapGeometry.Node.Kind
        var face: CGPoint, radius: CGFloat, frame: CGRect, words: CGRect
        var out: CGPoint, axis: CGVector, side: Side, depth: Int, angle: Double
    }
    /// The least angle between neighbours that keeps cards `apart` clear at distance `r`.
    private static func spacing(_ r: CGFloat, apart: CGFloat) -> Double { 2 * asin(min(1, Double(apart / (2 * r)))) }

    private static func build(_ top: [Branch], ring ringScale: CGFloat, fan fanScale: CGFloat, panel: CGSize) -> (layout: Self, clear: Bool) {
        let apart: CGFloat = 120
        var cards: [Card] = [Card(id: MapGeometry.pulsarID, parent: nil, kind: .pulsar, face: .zero, radius: pulsarRadius, frame: hubFrame,
                                  words: CGRect(x: -70, y: 42, width: 140, height: pulsarHeight - 82), out: .zero, axis: CGVector(dx: 0, dy: 1), side: .down, depth: 0, angle: 0)]
        var edges: [(from: String, to: String, start: CGPoint, axis: CGVector, hub: Bool)] = []
        func add(_ branch: Branch, parent: String, face f: CGPoint, angle: Double, depth: Int, start: CGPoint, axis: CGVector) {
            let side = side(angle), c = card(f, side: side, radius: face / 2)
            cards.append(Card(id: branch.id, parent: parent, kind: branch.kind, face: f, radius: face / 2, frame: c.frame, words: c.words,
                              out: c.out, axis: c.axis, side: side, depth: depth, angle: angle))
            edges.append((parent, branch.id, start, axis, parent == MapGeometry.pulsarID))
            // Lines leave a little beyond the card, so their first bend never brushes its words.
            let origin = CGPoint(x: c.out.x + c.axis.dx * 6, y: c.out.y + c.axis.dy * 6)
            fan(branch.children, from: branch.id, origin: origin, axis: c.axis, angle: angle, depth: depth + 1, across: side == .left || side == .right ? c.frame.height : c.frame.width)
        }
        /// A family fans out from the far edge of its parent's card, facing away from Pulsar,
        /// each child given a share of the half circle in proportion to its own family.
        func fan(_ children: [Branch], from parent: String, origin: CGPoint, axis: CGVector, angle: Double, depth: Int, across: CGFloat) {
            guard !children.isEmpty else { return }
            let leaves = Double(children.reduce(0) { $0 + $1.leaves })
            let least = Double(children.map(\.leaves).min() ?? 1) / leaves
            // Half a circle at most; fewer children sit closer together, straight ahead.
            let spread = children.count == 1 ? 0 : min(Double.pi, Double(children.count) * 0.5)
            var r: CGFloat = 96
            if children.count > 1 { r = max(r, apart / CGFloat(2 * sin(spread * least / 2))) }
            r *= fanScale
            var at = angle - spread / 2
            // Lines leave from points spread along the card's far edge, in the same order as the
            // children, so a family never meets in one point.
            let normal = CGVector(dx: -axis.dy, dy: axis.dx)
            let step = children.count > 1 ? min(12, max(0, across - 12) / CGFloat(children.count - 1)) : 0
            for (index, child) in children.enumerated() {
                let share = spread * Double(child.leaves) / leaves, phi = children.count == 1 ? angle : at + share / 2
                let u = CGVector(dx: cos(phi), dy: sin(phi)), shift = (CGFloat(index) - CGFloat(children.count - 1) / 2) * step
                let start = CGPoint(x: origin.x + normal.dx * shift, y: origin.y + normal.dy * shift)
                add(child, parent: parent, face: CGPoint(x: origin.x + r * u.dx, y: origin.y + r * u.dy), angle: phi, depth: depth, start: start, axis: axis)
                at += share
            }
        }
        // Pulsar's own: evenly round the whole circle, the first straight up, the rest clockwise.
        let shares = top.map { _ in 2 * Double.pi / Double(max(1, top.count)) }
        var ring = hubRing + 96
        if top.count > 1, let least = shares.min() { ring = max(ring, apart / CGFloat(2 * sin(least / 2))) }
        ring *= ringScale
        var at = -Double.pi / 2 - (shares.first ?? 0) / 2
        for (branch, share) in zip(top, shares) {
            let phi = at + share / 2, u = CGVector(dx: cos(phi), dy: sin(phi))
            add(branch, parent: MapGeometry.pulsarID, face: CGPoint(x: ring * u.dx, y: ring * u.dy), angle: phi, depth: 1,
                start: CGPoint(x: hubRing * u.dx, y: hubRing * u.dy), axis: u)
            at += share
        }
        let byID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        var lines: [(from: String, to: String, path: CGPath, points: [CGPoint], hub: Bool)] = []
        for edge in edges {
            guard let child = byID[edge.to] else { continue }
            let u = CGVector(dx: cos(child.angle), dy: sin(child.angle))
            // Out of the parent along its own axis, into the face from Pulsar's side.
            let end = CGPoint(x: child.face.x - child.radius * u.dx, y: child.face.y - child.radius * u.dy)
            let length = hypot(end.x - edge.start.x, end.y - edge.start.y), reach = length * 0.35
            // Never straight: each line bows to one side by its own amount, like a nerve, not a spoke.
            let chord = length > 0 ? CGVector(dx: (end.x - edge.start.x) / length, dy: (end.y - edge.start.y) / length) : CGVector(dx: 1, dy: 0)
            let bend = length * bow(edge.to), normal = CGVector(dx: -chord.dy * bend, dy: chord.dx * bend)
            let path = CGMutablePath(); path.move(to: edge.start)
            path.addCurve(to: end, control1: CGPoint(x: edge.start.x + edge.axis.dx * reach + normal.dx, y: edge.start.y + edge.axis.dy * reach + normal.dy),
                          control2: CGPoint(x: end.x - u.dx * reach + normal.dx, y: end.y - u.dy * reach + normal.dy))
            lines.append((edge.from, edge.to, path, MapLayoutPath.points(path, 40), edge.hub))
        }
        // Nothing touches: cards apart, lines clear of every card but their own ends' faces, no line crosses another.
        var clear = true
        check: do {
            for i in cards.indices {
                let a = cards[i].frame.insetBy(dx: -gap / 2, dy: -gap / 2)
                for j in cards.indices where j > i && a.intersects(cards[j].frame.insetBy(dx: -gap / 2, dy: -gap / 2)) { clear = false; break check }
            }
            for line in lines {
                let body = line.points.dropFirst().dropLast()
                for card in cards {
                    let own = card.id == line.from || card.id == line.to
                    // Pulsar's words sit on a plate over his own lines.
                    if line.hub, card.kind == .pulsar { continue }
                    let box = own ? card.words.insetBy(dx: -2, dy: -2) : card.frame.insetBy(dx: -4, dy: -4)
                    if box.intersects(line.path.boundingBoxOfPath), body.contains(where: { box.contains($0) }) { clear = false; break check }
                }
            }
            for i in lines.indices {
                for j in lines.indices where j > i {
                    let a = lines[i], b = lines[j]
                    if a.from == b.from || a.to == b.from || b.to == a.from { continue }
                    if a.path.boundingBoxOfPath.intersects(b.path.boundingBoxOfPath), crosses(a.points, b.points) { clear = false; break check }
                }
            }
        }
        // The canvas: Pulsar in its middle, everyone inside with a margin, never smaller than the panel.
        var bounds = cards.reduce(CGRect.null) { $0.union($1.frame) }
        for line in lines { bounds = bounds.union(line.path.boundingBoxOfPath) }
        let halfW = max(abs(bounds.minX), abs(bounds.maxX)) + margin, halfH = max(abs(bounds.minY), abs(bounds.maxY)) + margin
        let canvas = CGSize(width: max(panel.width, 2 * halfW).rounded(.up), height: max(panel.height, 2 * halfH).rounded(.up))
        var shift = CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2)
        var out = Self()
        out.geometry.size = canvas
        for card in cards {
            let node = MapGeometry.Node(id: card.id, parent: card.parent, kind: card.kind, centre: card.face.applying(shift), radius: card.radius, frame: card.frame.applying(shift))
            let style: Style = card.kind == .pulsar ? .pulsar : card.kind == .job ? .job : .agent
            out.items.append(Item(node: node, style: style, words: card.words.applying(shift), place: "\(card.depth)/\(card.side)", above: card.side == .up))
        }
        out.geometry.nodes = out.items.map(\.node)
        for line in lines {
            out.geometry.edges.append(.init(id: MapGeometry.edgeID(line.from, line.to), from: line.from, to: line.to, path: line.path.copy(using: &shift) ?? line.path))
        }
        return (out, clear)
    }

    /// How far a line bows, as a share of its length: the same for the same agent every time,
    /// to one side or the other, between 0.10 and 0.22.
    static func bow(_ id: String) -> CGFloat {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        let amount = 0.10 + 0.12 * CGFloat(hash % 1000) / 999
        return (hash >> 20) % 2 == 0 ? amount : -amount
    }

    /// Two sampled lines cross, end points apart.
    static func crosses(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        func side(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        guard a.count > 1, b.count > 1 else { return false }
        for i in 1..<a.count {
            let p1 = a[i - 1], p2 = a[i]
            for j in 1..<b.count {
                let q1 = b[j - 1], q2 = b[j]
                if max(p1.x, p2.x) < min(q1.x, q2.x) || max(q1.x, q2.x) < min(p1.x, p2.x) || max(p1.y, p2.y) < min(q1.y, q2.y) || max(q1.y, q2.y) < min(p1.y, p2.y) { continue }
                let d1 = side(q1, q2, p1), d2 = side(q1, q2, p2), d3 = side(p1, p2, q1), d4 = side(p1, p2, q2)
                if (d1 > 0) != (d2 > 0) && (d3 > 0) != (d4 > 0) && d1 != 0 && d2 != 0 && d3 != 0 && d4 != 0 { return true }
            }
        }
        return false
    }

    /// Everyone drawn but Pulsar, in words. Nil when he is alone.
    static func count(_ jobs: [Job]) -> String? {
        let parts = [(jobs.reduce(0) { $0 + $1.total }, "agent"), (jobs.filter { !$0.headless }.count, "session")].filter { $0.0 > 0 }
        return parts.isEmpty ? nil : parts.map { plural($0.0, $0.1) }.joined(separator: ", ")
    }

    /// Every agent belongs to whoever started it, inside its nearest job on the map.
    static func jobs(_ rows: [LiveSession], isSeat: (LiveSession) -> Bool, working: (LiveSession) -> Bool = { _ in true }) -> [Job] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var direct: [String: [String]] = [:], nested: [String: [String: [String]]] = [:], order: [String] = []
        // Whoever is working takes a seat first. Seats already taken are kept.
        let late = Set(rows.filter { $0.isAgent && !working($0) }.map(\.id))
        for row in rows.sorted(by: { (late.contains($0.id) ? 1 : 0, $0.startedAt, $0.id) < (late.contains($1.id) ? 1 : 0, $1.startedAt, $1.id) }) {
            // The Orchestrator seat is Pulsar: no node of its own, its agents hang off the hub.
            if isSeat(row) { continue }
            if row.parentId == nil && !row.isAgent { order.append(row.id); continue }
            var parent = row.parentId, seen: Set<String> = [row.id], owner = LiveMapGraph.centreID, loop = false
            while let id = parent, let step = byID[id] {
                if !seen.insert(id).inserted { loop = true; break }
                if isSeat(step) { break }
                if step.parentId == nil && !step.isAgent { owner = id; break }
                parent = step.parentId
            }
            if !loop, let starter = row.parentId, let step = byID[starter], step.parentId != nil || step.isAgent { nested[owner, default: [:]][starter, default: []].append(row.id) }
            else { direct[owner, default: []].append(row.id) }
        }
        let own = direct[LiveMapGraph.centreID] ?? []
        return (own.isEmpty ? [] : [Job(id: LiveMapGraph.centreID, agents: own, nested: nested[LiveMapGraph.centreID] ?? [:], headless: true)])
            + order.map { Job(id: $0, agents: direct[$0] ?? [], nested: nested[$0] ?? [:]) }
    }
}

enum MapLayoutPath {
    /// `count + 1` points along a path, evenly shared between its pieces.
    static func points(_ path: CGPath, _ count: Int) -> [CGPoint] {
        var pieces: [(CGPoint, CGPoint, CGPoint, CGPoint)] = [], last = CGPoint.zero
        func mix(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
        path.applyWithBlock { element in
            let p = element.pointee.points
            switch element.pointee.type {
            case .moveToPoint: last = p[0]
            case .addLineToPoint: pieces.append((last, mix(last, p[0], 1 / 3), mix(last, p[0], 2 / 3), p[0])); last = p[0]
            case .addQuadCurveToPoint: pieces.append((last, mix(last, p[0], 2 / 3), mix(p[1], p[0], 2 / 3), p[1])); last = p[1]
            case .addCurveToPoint: pieces.append((last, p[0], p[1], p[2])); last = p[2]
            default: break
            }
        }
        guard !pieces.isEmpty else { return [] }
        return (0...count).map { i in
            let at = CGFloat(i) / CGFloat(count) * CGFloat(pieces.count), index = min(pieces.count - 1, Int(at)), t = at - CGFloat(index), u = 1 - t
            let (a, b, c, d) = pieces[index]
            let wa: CGFloat = u * u * u, wb: CGFloat = 3 * u * u * t, wc: CGFloat = 3 * u * t * t, wd: CGFloat = t * t * t
            return CGPoint(x: wa * a.x + wb * b.x + wc * c.x + wd * d.x, y: wa * a.y + wb * b.y + wc * c.y + wd * d.y)
        }
    }
}
