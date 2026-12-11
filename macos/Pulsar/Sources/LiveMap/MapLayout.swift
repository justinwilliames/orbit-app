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
    /// One mission's arc of the circle (Justin, 10 Dec 2026: "group by mission"). `members` are
    /// top-level branch ids (a session, or an agent Pulsar started himself), in drawing order.
    struct Sector: Equatable, Sendable {
        var key: String
        var title: String
        var members: [String]
        /// Something in it waits on the person: drawn first, at the top of the circle.
        var urgent = false
    }
    /// A sector's name, drawn just beyond its outermost card on the sector's middle angle.
    struct SectorLabel: Equatable {
        var key: String
        var title: String
        var frame: CGRect
        var urgent: Bool
    }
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
    var labels: [SectorLabel] = []
    var seats = Seats()
    var bare = false
    var rows = 1
    var size: CGSize { geometry.size }
    var solids: [CGRect] { items.map(\.node.frame) }

    static let pulsarHeight: CGFloat = 134, pulsarRadius: CGFloat = 32, hubDrop: CGFloat = 40
    /// Words: the task on up to two lines, then the current step (10 Dec 2026: "lead with the task").
    static let face: CGFloat = 36, wordsWidth: CGFloat = 108, wordsHeight: CGFloat = 48
    /// Clear space between one mission's arc and the next, in leaf units.
    static let sectorGap: Double = 0.6
    static let labelHeight: CGFloat = 18
    /// A sector label's width for its title: about 6.4 points a character at 11 points semibold.
    static func labelWidth(_ title: String) -> CGFloat { min(200, CGFloat(title.count) * 6.4 + 16) }
    static let margin: CGFloat = 24
    /// The least clear space between any two cards, and between a line and any card it does not join.
    static let gap: CGFloat = 8
    /// Lines leave Pulsar at his outer ring, not at the edge of his block.
    static let hubRing: CGFloat = 41

    // MARK: Tree

    private struct Branch {
        let id: String
        let kind: MapGeometry.Node.Kind
        var children: [Branch]
        var leaves: Int { children.isEmpty ? 1 : children.reduce(0) { $0 + $1.leaves } }
        /// Share of the circle. A parent with an odd number of children keeps half a slot empty in
        /// the middle, so no child sits on the parent's own line out from Pulsar: they fan to
        /// either side of it. An even family already straddles that line.
        var weight: Double { children.isEmpty ? 1 : children.reduce(0) { $0 + $1.weight } + (kind == .agent && children.count % 2 == 1 ? 0.5 : 0) }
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

    /// `scale` is the interface size: the layout is worked out at the design size for a panel
    /// `1 / scale` as large, then every position and size is multiplied by `scale`, so cards,
    /// faces, gaps and lines all shrink together and nothing new can touch.
    static func make(jobs: [Job], size: CGSize, seats: Seats = Seats(), scale: Double = 1, sectors: [Sector] = []) -> Self {
        let s = CGFloat(InterfaceScale.clamp(scale))
        guard s != 1 else { return make(jobs: jobs, designSize: size, sectors: sectors) }
        var result = make(jobs: jobs, designSize: CGSize(width: size.width / s, height: size.height / s), sectors: sectors).scaled(by: s, panel: size)
        result.seats = Seats(panel: size)
        return result
    }

    /// Every point, size and line multiplied by `s`; the canvas never smaller than the panel.
    func scaled(by s: CGFloat, panel: CGSize) -> Self {
        var t = CGAffineTransform(scaleX: s, y: s), out = self
        func node(_ n: MapGeometry.Node) -> MapGeometry.Node {
            var n = n; n.centre = n.centre.applying(t); n.radius *= s; n.frame = n.frame.applying(t); return n
        }
        out.items = items.map { item in var item = item; item.node = node(item.node); item.words = item.words.applying(t); return item }
        out.labels = labels.map { label in var label = label; label.frame = label.frame.applying(t); return label }
        out.geometry.nodes = geometry.nodes.map(node)
        out.geometry.edges = geometry.edges.map { edge in var edge = edge; edge.path = edge.path.copy(using: &t) ?? edge.path; return edge }
        out.geometry.size = CGSize(width: max(panel.width, (geometry.size.width * s).rounded(.up)),
                                   height: max(panel.height, (geometry.size.height * s).rounded(.up)))
        return out
    }

    private static func make(jobs: [Job], designSize size: CGSize, sectors: [Sector]) -> Self {
        let (top, groups) = ordered(tree(jobs), sectors: sectors)
        // Widen until nothing touches and no line crosses another; the canvas grows to suit.
        // Families move apart first; a family's own fan opens wider only now and then.
        // Big steps out until it is clear, then halve back towards the tightest clear spacing.
        func scales(_ t: Double) -> (CGFloat, CGFloat) { (CGFloat(pow(1.2, t)), CGFloat(pow(1.07, t))) }
        var best = build(top, groups: groups, ring: 1, fan: 1, panel: size), chosen: (CGFloat, CGFloat) = (1, 1)
        if !best.clear {
            var low = 0.0, high = 0.0
            repeat {
                low = high; high += 1
                let (ring, fan) = scales(high)
                best = build(top, groups: groups, ring: ring, fan: fan, panel: size); chosen = (ring, fan)
            } while !best.clear && high < 40
            for _ in 0..<4 where best.clear {
                let middle = (low + high) / 2, (ring, fan) = scales(middle), next = build(top, groups: groups, ring: ring, fan: fan, panel: size)
                if next.clear { best = next; high = middle; chosen = (ring, fan) } else { low = middle }
            }
        }
        // Arc names are placed once, on the spacing chosen: they never change it.
        if !groups.isEmpty { best = build(top, groups: groups, ring: chosen.0, fan: chosen.1, panel: size, named: true) }
        var result = best.layout
        result.seats = Seats(panel: size)
        return result
    }

    /// Top-level branches in sector order, and each sector's run of them. Branches no sector names
    /// go last, in one untitled run. Without sectors the order is the jobs' own, as before.
    private struct Group { var key: String; var title: String; var urgent: Bool; var range: Range<Int> }
    private static func ordered(_ top: [Branch], sectors: [Sector]) -> ([Branch], [Group]) {
        guard !sectors.isEmpty else { return (top, []) }
        let byID = Dictionary(top.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [Branch] = [], groups: [Group] = [], used: Set<String> = []
        for sector in sectors {
            let members = sector.members.compactMap { id in used.contains(id) ? nil : byID[id] }
            guard !members.isEmpty else { continue }
            members.forEach { used.insert($0.id) }
            groups.append(Group(key: sector.key, title: sector.title, urgent: sector.urgent, range: out.count..<(out.count + members.count)))
            out += members
        }
        let rest = top.filter { !used.contains($0.id) }
        if !rest.isEmpty { groups.append(Group(key: "", title: "", urgent: false, range: out.count..<(out.count + rest.count))); out += rest }
        return (out, groups)
    }

    private struct Card {
        var id: String, parent: String?, kind: MapGeometry.Node.Kind
        var face: CGPoint, radius: CGFloat, frame: CGRect, words: CGRect
        var out: CGPoint, axis: CGVector, side: Side, depth: Int, angle: Double
    }
    /// The least angle between neighbours that keeps cards `apart` clear at distance `r`.
    private static func spacing(_ r: CGFloat, apart: CGFloat) -> Double { 2 * asin(min(1, Double(apart / (2 * r)))) }

    private static func build(_ top: [Branch], groups: [Group], ring ringScale: CGFloat, fan fanScale: CGFloat, panel: CGSize, named: Bool = false) -> (layout: Self, clear: Bool) {
        let apart: CGFloat = 120
        var cards: [Card] = [Card(id: MapGeometry.pulsarID, parent: nil, kind: .pulsar, face: .zero, radius: pulsarRadius, frame: hubFrame,
                                  words: CGRect(x: -70, y: 42, width: 140, height: pulsarHeight - 82), out: .zero, axis: CGVector(dx: 0, dy: 1), side: .down, depth: 0, angle: 0)]
        var edges: [(from: String, to: String, start: CGPoint, axis: CGVector, hub: Bool)] = []
        // Radial tree (8 Dec 2026, "bunch them closer"): every family keeps a wedge of the circle
        // in proportion to its leaves, each generation on its own ring just beyond the last one's
        // cards. Rings are as small as the cards on them allow, so the map stays tight.
        struct Slot { let branch: Branch; let parent: String; let depth: Int; let angle: Double }
        var slots: [Slot] = []
        func allot(_ branches: [Branch], parent: String, lead: Bool = false, depth: Int, from a0: Double, to a1: Double) {
            // A lead agent with an odd number of helpers keeps half a slot empty in the middle: its own line runs on through it.
            let reserve = lead && branches.count % 2 == 1, hole = branches.count / 2
            let total = branches.reduce(0) { $0 + $1.weight } + (reserve ? 0.5 : 0)
            let unit = (a1 - a0) / max(0.5, total)
            var at = a0
            for (index, branch) in branches.enumerated() {
                if reserve && index == hole { at += unit * 0.5 }
                let share = unit * branch.weight
                let mid = at + share / 2
                slots.append(Slot(branch: branch, parent: parent, depth: depth, angle: mid))
                allot(branch.children, parent: branch.id, lead: branch.kind == .agent, depth: depth + 1, from: at, to: at + share)
                at += share
            }
        }
        // Each mission keeps one arc, with a little clear sky between arcs. The first arc (the one
        // that needs the person, when any does) sits straight up, the rest clockwise.
        var arcs: [(group: Group, from: Double, to: Double)] = []
        if groups.count > 1 {
            let units = top.reduce(0) { $0 + $1.weight } + sectorGap * Double(groups.count)
            let unit = 2 * Double.pi / units
            let first = top[groups[0].range].reduce(0) { $0 + $1.weight }
            var at = -Double.pi / 2 - first * unit / 2
            for group in groups {
                let span = top[group.range].reduce(0) { $0 + $1.weight } * unit
                allot(Array(top[group.range]), parent: MapGeometry.pulsarID, depth: 1, from: at, to: at + span)
                arcs.append((group, at, at + span))
                at += span + sectorGap * unit
            }
        } else {
            // The first family straight up, the rest clockwise.
            let firstShare = top.isEmpty ? 0 : 2 * Double.pi * top[0].weight / max(1, top.reduce(0) { $0 + $1.weight })
            allot(top, parent: MapGeometry.pulsarID, depth: 1, from: -Double.pi / 2 - firstShare / 2, to: 1.5 * Double.pi - firstShare / 2)
            if let only = groups.first { arcs.append((only, -Double.pi / 2 - firstShare / 2, 1.5 * Double.pi - firstShare / 2)) }
        }
        let deepest = slots.map(\.depth).max() ?? 0
        /// Words sit on the far side of the face from Pulsar, so lines run on past them.
        func placeSide(_ slot: Slot) -> Side { side(slot.angle) }
        /// How far a card reaches from its face along the unit vector u.
        func reach(_ f: CGRect, from c: CGPoint, along u: CGVector) -> CGFloat {
            [CGPoint(x: f.minX, y: f.minY), CGPoint(x: f.maxX, y: f.minY), CGPoint(x: f.minX, y: f.maxY), CGPoint(x: f.maxX, y: f.maxY)]
                .map { ($0.x - c.x) * u.dx + ($0.y - c.y) * u.dy }.max() ?? 0
        }
        // Rings are ellipses shaped like the panel: wide cards sit top and bottom, where the
        // ellipse is longest; short ones at the sides, where it is shortest.
        let stretch = CGFloat(min(1.6, max(1, sqrt(Double(panel.width / max(1, panel.height))))))
        func onRing(_ r: CGFloat, _ angle: Double) -> CGPoint { CGPoint(x: r * stretch * CGFloat(cos(angle)), y: r / stretch * CGFloat(sin(angle))) }
        /// How far a unit of ring radius moves a face at this angle.
        func unit(_ angle: Double) -> CGFloat { hypot(stretch * CGFloat(cos(angle)), CGFloat(sin(angle)) / stretch) }
        // Each ring's least radius: neighbours on it must clear each other along the ring.
        var radius: [Int: CGFloat] = [:]
        var previous: CGFloat = hubRing + 64
        for depth in 1...max(1, deepest) {
            let ring = slots.filter { $0.depth == depth }.sorted { $0.angle < $1.angle }
            var least = previous
            // The width each card takes across the circle at its own angle.
            func across(_ slot: Slot) -> CGFloat {
                let c = card(.zero, side: placeSide(slot), radius: face / 2).frame
                let t = CGVector(dx: -sin(slot.angle), dy: cos(slot.angle))
                return c.width * abs(t.dx) + c.height * abs(t.dy)
            }
            if ring.count > 1 {
                for (i, a) in ring.enumerated() {
                    do {
                        let b = ring[(i + 1) % ring.count]
                        var gapAngle = b.angle - a.angle
                        if gapAngle <= 0 { gapAngle += 2 * Double.pi }
                        let apart = (across(a) + across(b)) / 2 + gap
                        let pa = onRing(1, a.angle), pb = onRing(1, a.angle + min(Double.pi, gapAngle))
                        least = max(least, apart / max(0.0001, hypot(pa.x - pb.x, pa.y - pb.y)))
                    }
                }
            }
            radius[depth] = least * (depth == 1 ? ringScale : fanScale)
            // The next ring starts beyond the furthest reach of this ring's cards.
            let outward = ring.map { slot -> CGFloat in
                let u = CGVector(dx: cos(slot.angle), dy: sin(slot.angle))
                return (reach(card(.zero, side: placeSide(slot), radius: face / 2).frame, from: .zero, along: u) + gap + face / 2) / unit(slot.angle)
            }.max() ?? face
            // Growing also opens the gap between rings, so long lines leave their family steeply.
            previous = radius[depth]! + outward * fanScale
        }
        // A family reads as a fan: no leaf sits much nearer its parent than its furthest sibling.
        var faces: [String: CGPoint] = [MapGeometry.pulsarID: .zero]
        for slot in slots { faces[slot.branch.id] = onRing(radius[slot.depth] ?? previous, slot.angle) }
        for (parent, family) in Dictionary(grouping: slots.filter { $0.parent != MapGeometry.pulsarID }, by: \.parent) {
            guard family.count > 1, let p = faces[parent] else { continue }
            let reach = family.compactMap { faces[$0.branch.id] }.map { hypot($0.x - p.x, $0.y - p.y) }
            let floor = (reach.max() ?? 0) / 1.8
            for slot in family where slot.branch.children.isEmpty {
                guard let f = faces[slot.branch.id] else { continue }
                let d = hypot(f.x - p.x, f.y - p.y)
                if d > 0, d < floor { faces[slot.branch.id] = CGPoint(x: p.x + (f.x - p.x) * floor / d, y: p.y + (f.y - p.y) * floor / d) }
            }
        }
        for slot in slots {
            let f = faces[slot.branch.id] ?? .zero, side = placeSide(slot), c = card(f, side: side, radius: face / 2)
            cards.append(Card(id: slot.branch.id, parent: slot.parent, kind: slot.branch.kind, face: f, radius: face / 2, frame: c.frame, words: c.words,
                              out: c.out, axis: c.axis, side: side, depth: slot.depth, angle: slot.angle))
        }
        let placed = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        for slot in slots {
            if slot.parent == MapGeometry.pulsarID, let child = placed[slot.branch.id] {
                let length = max(1, hypot(child.face.x, child.face.y)), u = CGVector(dx: child.face.x / length, dy: child.face.y / length)
                edges.append((slot.parent, slot.branch.id, CGPoint(x: hubRing * u.dx, y: hubRing * u.dy), u, true))
            } else if let parent = placed[slot.parent], let child = placed[slot.branch.id] {
                let dx = child.face.x - parent.face.x, dy = child.face.y - parent.face.y, length = max(1, hypot(dx, dy))
                let toward = CGVector(dx: dx / length, dy: dy / length)
                let family = slots.filter { $0.parent == slot.parent }.sorted { $0.angle < $1.angle }
                let index = family.firstIndex { $0.branch.id == slot.branch.id } ?? 0
                if toward.dx * parent.axis.dx + toward.dy * parent.axis.dy > 0 {
                    // Straight on past the words: leave a little beyond the far edge of the card,
                    // each child from its own point along that edge, so a family never meets in one point.
                    let normal = CGVector(dx: -parent.axis.dy, dy: parent.axis.dx)
                    let across = abs(normal.dx) > 0.5 ? parent.frame.width : parent.frame.height
                    let step = family.count > 1 ? min(12, max(0, across - 12) / CGFloat(family.count - 1)) : 0
                    let shift = (CGFloat(index) - CGFloat(family.count - 1) / 2) * step
                    edges.append((slot.parent, slot.branch.id, CGPoint(x: parent.out.x + parent.axis.dx * 6 + normal.dx * shift, y: parent.out.y + parent.axis.dy * 6 + normal.dy * shift), parent.axis, false))
                } else {
                    // To the side of the words: leave the face on that side, clear of them.
                    let side = abs(parent.axis.dx) > 0.5 ? CGVector(dx: 0, dy: toward.dy >= 0 ? 1 : -1) : CGVector(dx: toward.dx >= 0 ? 1 : -1, dy: 0)
                    let spread = CGFloat(index) - CGFloat(family.count - 1) / 2
                    let normal = CGVector(dx: -side.dy, dy: side.dx)
                    // Starts spread along the face, never beyond the parent's own card.
                    let room = abs(normal.dx) > 0.5 ? parent.frame.width : parent.frame.height
                    let step = family.count > 1 ? min(4, max(0, room - 8) / CGFloat(family.count - 1)) : 0
                    let room6 = parent.frame.insetBy(dx: -6, dy: -6)
                    let start = CGPoint(x: min(room6.maxX, max(room6.minX, parent.face.x + side.dx * (parent.radius + 4) + normal.dx * spread * step)),
                                        y: min(room6.maxY, max(room6.minY, parent.face.y + side.dy * (parent.radius + 4) + normal.dy * spread * step)))
                    edges.append((slot.parent, slot.branch.id, start, side, false))
                }
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        var lines: [(from: String, to: String, path: CGPath, points: [CGPoint], hub: Bool)] = []
        for edge in edges {
            guard let child = byID[edge.to] else { continue }
            let u = CGVector(dx: cos(child.angle), dy: sin(child.angle))
            // Out of the parent along its own axis, into the face from Pulsar's side.
            let end = CGPoint(x: child.face.x - child.radius * u.dx, y: child.face.y - child.radius * u.dy)
            let length = hypot(end.x - edge.start.x, end.y - edge.start.y), reach = length * 0.35
            // Each line bows to one side by its own amount, like a nerve, not a spoke, unless its ends line up.
            var bend = length * (edge.hub ? bow(edge.to) : 0.065 + abs(bow(edge.to)) * 0.1)
            // Inside a family, lines bow towards the family's middle, away from the neighbours' cards.
            if !edge.hub, let parent = byID[edge.from] {
                let siblings = cards.filter { $0.parent == edge.from }
                let centre = siblings.isEmpty ? parent.face : CGPoint(x: siblings.map(\.face.x).reduce(0, +) / CGFloat(siblings.count), y: siblings.map(\.face.y).reduce(0, +) / CGFloat(siblings.count))
                let towards = (end.x - edge.start.x) * (centre.y - edge.start.y) - (end.y - edge.start.y) * (centre.x - edge.start.x)
                // Positive bend pushes along the left normal; match the sign to the side the centre lies on.
                bend = abs(bend) * (towards >= 0 ? 1 : -1)
            }
            // Lines between cards that sit exactly above, below or beside each other run straight;
            // the bow fades in as the two ends move off that line.
            var curvature = MapEdgeCurve.curvature(from: edge.start, to: end)
            // A straight line must still clear the words and the other cards; if it would not, keep the bow.
            if curvature < 1 {
                let straight = MapEdgeCurve.path(from: edge.start, to: end, leaving: edge.axis, arriving: u, reach: reach, bend: bend, curvature: curvature)
                let bounds = straight.boundingBoxOfPath, points = MapLayoutPath.points(straight, 40)
                let body = points.dropFirst().dropLast()
                // The same test the layout's clear check makes, so a straight line never blocks a spacing.
                let blocked = cards.contains { card in
                    if edge.hub, card.kind == .pulsar { return false }
                    let own = card.id == edge.from || card.id == edge.to
                    let box = own ? card.words.insetBy(dx: -2, dy: -2) : card.frame.insetBy(dx: -4, dy: -4)
                    guard box.intersects(bounds) else { return false }
                    return own ? body.contains { box.contains($0) } : hits(points, box)
                }
                if blocked { curvature = 1 }
            }
            func curve(_ bend: CGFloat) -> CGMutablePath {
                MapEdgeCurve.path(from: edge.start, to: end, leaving: edge.axis, arriving: u, reach: reach, bend: bend, curvature: curvature)
            }
            /// How far the drawn curve strays from its chord at most.
            func strays(_ path: CGPath) -> CGFloat {
                MapLayoutPath.points(path, 24).map { p in abs((end.x - edge.start.x) * (edge.start.y - p.y) - (edge.start.x - p.x) * (end.y - edge.start.y)) / max(length, 1) }.max() ?? 0
            }
            // A helper off its lead's own line can have the lead's axis cancel the bow: bow harder
            // until the line reads as a curve. Only a fully off-axis line is pushed this way.
            var path = curve(bend)
            for _ in 0..<3 where curvature >= 1 && strays(path) <= max(3.5, length * 0.045) { bend *= 2; path = curve(bend) }
            lines.append((edge.from, edge.to, path, MapLayoutPath.points(path, 40), edge.hub))
        }
        // Each titled arc's name on the arc's middle angle, as near Pulsar as it can sit past the arc's
        // first ring of cards while touching no card, no line and no other name. It steps outward
        // until clear, so a name never widens the map's rings: only the canvas grows to hold it.
        var labels: [SectorLabel] = []
        if named, groups.count > 1 || groups.first.map({ !$0.title.isEmpty }) == true {
            var familyOf: [String: String] = [:]
            for group in arcs.map(\.group) where !group.title.isEmpty {
                func mark(_ branch: Branch) { familyOf[branch.id] = group.key; branch.children.forEach(mark) }
                top[group.range].forEach(mark)
            }
            for arc in arcs where !arc.group.title.isEmpty {
                let mid = (arc.from + arc.to) / 2, u = CGVector(dx: cos(mid), dy: sin(mid))
                let first = cards.filter { familyOf[$0.id] == arc.group.key && $0.depth == 1 }
                let near = first.map { reach($0.frame, from: .zero, along: u) }.max() ?? (hubRing + 64)
                let w = labelWidth(arc.group.title), h = labelHeight
                let half = w / 2 * abs(u.dx) + h / 2 * abs(u.dy)
                var d = near + gap + 4 + half, frame = CGRect.zero
                for _ in 0..<400 {
                    frame = CGRect(x: d * u.dx - w / 2, y: d * u.dy - h / 2, width: w, height: h)
                    let box = frame.insetBy(dx: -gap / 2, dy: -gap / 2)
                    let blocked = cards.contains { box.intersects($0.frame) } || labels.contains { box.intersects($0.frame) }
                        || lines.contains { box.intersects($0.path.boundingBoxOfPath) && hits($0.points, box) }
                    if !blocked { break }
                    d += 8
                }
                labels.append(SectorLabel(key: arc.group.key, title: arc.group.title, frame: frame, urgent: arc.group.urgent))
            }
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
                    // Segments, not sample points: a long line's samples can step right over a card.
                    if box.intersects(line.path.boundingBoxOfPath), own ? body.contains(where: { box.contains($0) }) : hits(line.points, box) { clear = false; break check }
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
        for label in labels { bounds = bounds.union(label.frame) }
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
        out.labels = labels.map { var label = $0; label.frame = label.frame.applying(shift); return label }
        for line in lines {
            out.geometry.edges.append(.init(id: MapGeometry.edgeID(line.from, line.to), from: line.from, to: line.to, path: line.path.copy(using: &shift) ?? line.path))
        }
        return (out, clear)
    }

    /// How far a line bows, as a share of its length: the same for the same agent every time,
    /// to one side or the other, between 0.10 and 0.22.
    /// Whether any segment of the polyline passes through the box. Ends count too: a line
    /// may not start or end inside someone else's card.
    static func hits(_ points: [CGPoint], _ box: CGRect) -> Bool {
        guard points.count > 1 else { return false }
        for i in 0..<(points.count - 1) where segment(points[i], points[i + 1], meets: box) { return true }
        return false
    }
    /// Liang-Barsky clip of a segment against a rectangle.
    static func segment(_ a: CGPoint, _ b: CGPoint, meets box: CGRect) -> Bool {
        if box.contains(a) || box.contains(b) { return true }
        let dx = b.x - a.x, dy = b.y - a.y
        var t0: CGFloat = 0, t1: CGFloat = 1
        for (p, q) in [(-dx, a.x - box.minX), (dx, box.maxX - a.x), (-dy, a.y - box.minY), (dy, box.maxY - a.y)] {
            if p == 0 { if q < 0 { return false }; continue }
            let r = q / p
            if p < 0 { if r > t1 { return false }; t0 = max(t0, r) } else { if r < t0 { return false }; t1 = min(t1, r) }
        }
        return t0 <= t1
    }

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

/// One map line's curve. A line whose ends sit at 0, 90, 180 or 270 degrees from each other is
/// straight; off that, its bow and its leave and arrive angles fade in over `fadeDistance`.
enum MapEdgeCurve {
    /// Ends this close to one axis count as lined up.
    static let alignedTolerance: CGFloat = 1.5
    /// How far off the axis a line must be before it bows fully.
    static let fadeDistance: CGFloat = 24
    /// 0 for a lined-up pair, rising to 1 once the shorter of the two offsets passes the fade.
    static func curvature(from a: CGPoint, to b: CGPoint) -> CGFloat {
        let off = min(abs(b.x - a.x), abs(b.y - a.y))
        guard off > alignedTolerance else { return 0 }
        return min(1, (off - alignedTolerance) / fadeDistance)
    }
    static func path(from start: CGPoint, to end: CGPoint, leaving: CGVector, arriving: CGVector,
                     reach: CGFloat, bend: CGFloat, curvature: CGFloat) -> CGMutablePath {
        let path = CGMutablePath(); path.move(to: start)
        let length = hypot(end.x - start.x, end.y - start.y)
        guard curvature > 0, length > 0 else { path.addLine(to: end); return path }
        let chord = CGVector(dx: (end.x - start.x) / length, dy: (end.y - start.y) / length)
        // Each handle turns from the chord towards its own direction as the ends move off the axis.
        func blend(_ v: CGVector) -> CGVector { CGVector(dx: chord.dx + (v.dx - chord.dx) * curvature, dy: chord.dy + (v.dy - chord.dy) * curvature) }
        let out = blend(leaving), into = blend(arriving), b = bend * curvature
        let normal = CGVector(dx: -chord.dy * b, dy: chord.dx * b)
        path.addCurve(to: end, control1: CGPoint(x: start.x + out.dx * reach + normal.dx, y: start.y + out.dy * reach + normal.dy),
                      control2: CGPoint(x: end.x - into.dx * reach + normal.dx, y: end.y - into.dy * reach + normal.dy))
        return path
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
