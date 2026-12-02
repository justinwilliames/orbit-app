import CoreGraphics
import Foundation

/// Where everything on the live map sits. A pure function of the work, the panel and the seats
/// already taken, so a still map recomputes nothing and whoever is already drawn stays put.
///
/// The panel is two fans of cells, above and below Pulsar. A cell's place depends only on the
/// panel, never on how many jobs there are: a job takes the first free cell and keeps it. Its
/// agents sit in an arc beyond it, also in fixed seats, and borrow empty neighbouring cells
/// before any of them are stacked. Everything is worked out pointing down, then mirrored for
/// the cells above, so lines always meet a face on the side its words are not.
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
    /// What is remembered between layouts so that comings and goings move nobody else.
    struct Seats: Equatable {
        var jobs: [String: Int] = [:]
        /// By starter: each agent's seat.
        var agents: [String: [String: Int]] = [:]
        /// By job: the empty cells next to it that its agents borrow, in the order they were lent.
        var lent: [String: [Int]] = [:]
    }
    enum Style: Equatable { case pulsar, job, agent, small, nested }
    struct Item: Equatable, Identifiable {
        var node: MapGeometry.Node
        var style: Style
        /// Words on the Pulsar side (jobs) or the far side (agents); empty for bare faces.
        var words: CGRect
        /// Changes when the node is given another place, not when the panel resizes.
        var place: String
        var above = false
        var id: String { node.id }
    }
    /// The words beside a face stack.
    struct More: Equatable, Identifiable { var id: String; var count: Int; var frame: CGRect }

    var geometry = MapGeometry()
    var items: [Item] = []
    var mores: [More] = []
    var seats = Seats()
    /// Short panels or stacked rows of jobs: bare faces only.
    var bare = false
    /// Rows of jobs each side; everything is spaced by it.
    var rows = 1
    var size: CGSize { geometry.size }
    var solids: [CGRect] { items.map(\.node.frame) + mores.map(\.frame) }

    static let pulsarHeight: CGFloat = 120, pulsarRadius: CGFloat = 32, hubDrop: CGFloat = 40
    static let labelHeight: CGFloat = 30, dot: CGFloat = 18, face: CGFloat = 36, agentHeight: CGFloat = 66
    static let smallFace: CGFloat = 24, bareFace: CGFloat = 28, nestedFace: CGFloat = 18
    static let margin: CGFloat = 8
    private static let named: CGFloat = 144, tight: CGFloat = 90

    static func columns(_ width: CGFloat) -> Int { width >= 1000 ? 4 : 2 }

    static func make(jobs: [Job], size: CGSize, seats: Seats = Seats()) -> Self {
        var builder = Builder(jobs: jobs, size: size, seats: seats)
        builder.run()
        return builder.out
    }

    // MARK: -

    private struct Builder {
        let jobs: [Job], panel: CGSize
        var out = StackedMapLayout(), seats: Seats
        var cols = 2, rows = 1, cellWidth: CGFloat = 0, perCell = 2, seatWidth: CGFloat = 84, satellites = false
        var depth: CGFloat = 0, spare: CGFloat = 0
        var top: CGFloat = 0, bottom: CGFloat = 0, midX: CGFloat = 0
        var bare: Bool { out.bare }
        /// Faces and words no line may touch, with the nodes they belong to.
        var walls: [(String, CGRect)] = []

        init(jobs: [Job], size: CGSize, seats: Seats) { self.jobs = jobs; panel = size; self.seats = seats }

        // Cells: index to row, side and column. Neighbours in the order are far apart on the map.
        static let two: [(above: Bool, col: Int)] = [(false, 0), (true, 1), (true, 0), (false, 1)]
        static let four: [(above: Bool, col: Int)] = [(false, 1), (true, 2), (true, 0), (false, 3), (true, 1), (false, 2), (false, 0), (true, 3)]
        var ring: [(above: Bool, col: Int)] { cols == 2 ? Self.two : Self.four }
        func cell(_ slot: Int) -> (row: Int, above: Bool, col: Int) { let at = ring[slot % ring.count]; return (slot / ring.count, at.above, at.col) }
        func slot(row: Int, above: Bool, col: Int) -> Int { row * ring.count + ring.firstIndex { $0.above == above && $0.col == col }! }
        /// Left edge of a column, clear of the lanes between columns.
        func left(_ col: Int) -> CGFloat { StackedMapLayout.margin + CGFloat(col) * (cellWidth + 16) }

        mutating func run() {
            out.geometry.size = panel
            midX = panel.width / 2
            cols = StackedMapLayout.columns(panel.width)
            cellWidth = (panel.width - 2 * StackedMapLayout.margin - CGFloat(cols - 1) * 16) / CGFloat(cols)
            perCell = max(2, Int(cellWidth / 132))
            seatWidth = min(190, cellWidth / CGFloat(perCell)); satellites = seatWidth >= 132
            let others = jobs.filter { !$0.headless }
            seats.jobs = Self.keep(seats.jobs, others.map(\.id))
            seats.agents = seats.agents.filter { id, _ in jobs.contains { $0.id == id || $0.nested[id] != nil } }
            rows = ((seats.jobs.values.max() ?? 0) / ring.count) + 1
            out.rows = rows
            let side = (panel.height - StackedMapLayout.pulsarHeight) / 2
            out.bare = side / CGFloat(rows) < StackedMapLayout.named
            let least = bare ? StackedMapLayout.tight : StackedMapLayout.named
            depth = min(max(least, side / CGFloat(rows)), bare ? 130 : StackedMapLayout.named + 180)
            spare = depth - least
            let height = max(panel.height, StackedMapLayout.pulsarHeight + 2 * CGFloat(rows) * depth)
            out.geometry.size = CGSize(width: panel.width, height: height)
            top = (height - StackedMapLayout.pulsarHeight) / 2; bottom = top + StackedMapLayout.pulsarHeight
            add(MapGeometry.pulsarID, nil, .pulsar, style: .pulsar, centre: CGPoint(x: midX, y: top + StackedMapLayout.hubDrop), radius: StackedMapLayout.pulsarRadius,
                frame: CGRect(x: midX - 70, y: top, width: 140, height: StackedMapLayout.pulsarHeight),
                words: CGRect(x: midX - 70, y: top + 82, width: 140, height: 38), place: "pulsar")
            if let own = jobs.first(where: \.headless) { placeOwn(own) }
            let placed = others.sorted { seats.jobs[$0.id]! < seats.jobs[$1.id]! }
            lend(placed)
            for job in placed { place(job) }
            for job in placed { trunk(job) }
            out.seats = seats
        }

        /// Whoever has a seat keeps it; newcomers take the first empty one.
        static func keep(_ old: [String: Int], _ ids: [String]) -> [String: Int] {
            let wanted = Set(ids)
            var kept = old.filter { wanted.contains($0.key) }, taken = Set(kept.values), next = 0
            for id in ids where kept[id] == nil {
                while taken.contains(next) { next += 1 }
                kept[id] = next; taken.insert(next)
            }
            return kept
        }
        /// Seats within `limit`: those beyond it move into gaps first, and only then overflow.
        mutating func seat(_ group: String, _ ids: [String], limit: Int) -> [String: Int] {
            var kept = Self.keep(seats.agents[group] ?? [:], ids)
            let over = kept.filter { $0.value >= limit }.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
            var free = Set(0..<limit).subtracting(kept.values).sorted(), tail = limit
            for (id, _) in over {
                if !free.isEmpty { kept[id] = free.removeFirst() } else { kept[id] = tail; tail += 1 }
            }
            seats.agents[group] = kept
            return kept
        }
        /// A job with more agents than its own cell holds borrows the empty cells next to it.
        /// A loan stands while anyone sits in it, so one agent leaving moves no other.
        mutating func lend(_ placed: [Job]) {
            let used = Set(seats.jobs.values), old = seats.lent
            var gone = Set<Int>()
            seats.lent = [:]
            guard !bare else { return }
            var needs: [String: Int] = [:]
            for job in placed {
                let kept = Self.keep(seats.agents[job.id] ?? [:], job.agents), far = (kept.values.max() ?? 0) / perCell
                needs[job.id] = max(Int(ceil(Double(job.agents.count) / Double(perCell))) - 1, min(far, old[job.id]?.count ?? 0))
                let own = cell(seats.jobs[job.id]!)
                for slot in (old[job.id] ?? []).prefix(needs[job.id]!) {
                    let at = cell(slot), between = own.col < at.col ? own.col...at.col : at.col...own.col
                    guard at.row == own.row, at.above == own.above, !used.contains(slot), !gone.contains(slot),
                          !between.contains(where: { $0 != own.col && used.contains(self.slot(row: own.row, above: own.above, col: $0)) }) else { continue }
                    seats.lent[job.id, default: []].append(slot); gone.insert(slot)
                }
            }
            for job in placed {
                let at = cell(seats.jobs[job.id]!)
                var need = needs[job.id]! - (seats.lent[job.id]?.count ?? 0)
                // Inwards first, then outwards, stopping at the first cell that is taken.
                for way in (at.col * 2 < cols ? [1, -1] : [-1, 1]) {
                    var col = at.col + way
                    while need > 0, col >= 0, col < cols {
                        let next = slot(row: at.row, above: at.above, col: col)
                        if seats.lent[job.id]?.contains(next) != true {
                            if used.contains(next) || gone.contains(next) { break }
                            seats.lent[job.id, default: []].append(next); gone.insert(next); need -= 1
                        }
                        col += way
                    }
                }
            }
        }

        // MARK: Places

        /// Points at distance `v` beyond Pulsar's block, below or above it.
        func rect(_ x: CGFloat, _ v: CGFloat, _ w: CGFloat, _ h: CGFloat, _ above: Bool) -> CGRect {
            CGRect(x: x, y: above ? top - v - h : bottom + v, width: w, height: h)
        }
        func y(_ v: CGFloat, _ above: Bool) -> CGFloat { above ? top - v : bottom + v }
        mutating func add(_ id: String, _ parent: String?, _ kind: MapGeometry.Node.Kind, style: Style, centre: CGPoint, radius: CGFloat,
                          frame: CGRect, words: CGRect = .zero, hidden: Int = 0, place: String, above: Bool = false) {
            out.geometry.nodes.append(.init(id: id, parent: parent, kind: kind, centre: centre, radius: radius, frame: frame, hiddenAgents: hidden))
            out.items.append(Item(node: out.geometry.nodes[out.geometry.nodes.count - 1], style: style, words: words, place: place, above: above))
            walls.append((id, frame))
        }
        mutating func edge(_ from: String, _ to: String, _ path: CGPath) {
            out.geometry.edges.append(.init(id: MapGeometry.edgeID(from, to), from: from, to: to, path: path))
        }

        struct Spot { var slot: Int; var centre: CGPoint; var start: CGFloat; var v: CGFloat }
        func spot(_ slot: Int) -> Spot {
            let at = cell(slot), start = CGFloat(at.row) * depth, label = labelWidth
            // Uneven on purpose: no two cells share an angle. Narrow cells lean out, for a lane wide
            // enough that the line to them still sweeps.
            let nudge: [CGFloat] = cellWidth < 320 ? [0.8, 0.9, 0.65, 1, 0.8, 0.9, 0.65, 1] : [0.4, 0.5, 0.1, 0.55, 0.6, 0.3, 0.4, 0.2], dip: [CGFloat] = [0.6, 0.15, 1, 0, 0.5, 0.9, 0.2, 0.75]
            let slack = max(0, (cellWidth - label) / 2) * nudge[slot % 8], outward: CGFloat = at.col * 2 < cols ? -1 : 1
            let x = left(at.col) + cellWidth / 2 + outward * slack
            let inner = cols == 4 && (at.col == 1 || at.col == 2)
            let lead = (bare ? 6 : 10) + spare * (bare ? 0.4 : 0.2) + (bare ? 0 : spare * 0.15 * dip[slot % 8] + (inner ? spare * 0.1 : 0))
            let v = start + lead + StackedMapLayout.labelHeight + 2
            return Spot(slot: slot, centre: CGPoint(x: x, y: y(v + StackedMapLayout.dot / 2, at.above)), start: start, v: v)
        }
        var labelWidth: CGFloat { min(168, cellWidth - 54) }

        mutating func place(_ job: Job) {
            let slot = seats.jobs[job.id]!, at = cell(slot), spot = spot(slot), dot = StackedMapLayout.dot
            let label = rect(spot.centre.x - labelWidth / 2, spot.v - 2 - StackedMapLayout.labelHeight, labelWidth, StackedMapLayout.labelHeight, at.above)
            let box = label.union(CGRect(x: spot.centre.x - dot / 2, y: spot.centre.y - dot / 2, width: dot, height: dot))
            let index = out.items.count
            add(job.id, MapGeometry.pulsarID, .job, style: .job, centre: spot.centre, radius: dot / 2, frame: box, words: label, place: "job\(slot)", above: at.above)
            let hidden = bare ? placeBare(job, spot, at.above) : placeArc(job, spot, at.above)
            out.items[index].node.hiddenAgents = hidden
            let node = out.geometry.nodes.firstIndex { $0.id == job.id }!
            out.geometry.nodes[node].hiddenAgents = hidden
        }

        mutating func placeArc(_ job: Job, _ spot: Spot, _ above: Bool) -> Int {
            let at = cell(spot.slot), dotEnd = spot.v + StackedMapLayout.dot
            let drop = 12 + spare * 0.25, bow = 6 + min(60, spare * 0.3)
            func xs(_ col: Int) -> [CGFloat] { (0..<perCell).map { left(col) + cellWidth / 2 + (CGFloat($0) - CGFloat(perCell - 1) / 2) * seatWidth } }
            func near(_ list: [CGFloat]) -> [CGFloat] { list.sorted { (abs($0 - spot.centre.x), $0) < (abs($1 - spot.centre.x), $1) } }
            // Own seats first, then each borrowed cell from the nearest out.
            let borrowed = (seats.lent[job.id] ?? []).map { cell($0).col }
            let places = near(xs(at.col)) + borrowed.flatMap { near(xs($0)) }
            let taken = seat(job.id, job.agents, limit: places.count)
            // The nearer the job's own line, the further out: an arc around it.
            func v(_ x: CGFloat) -> CGFloat { let d = (x - spot.centre.x) / (cellWidth * 0.6); return dotEnd + drop + bow / (1 + d * d) }
            let spill = taken.values.contains { $0 >= places.count }
            var stack: [String] = []
            for id in job.agents {
                let index = taken[id]!
                if spill && index >= places.count - 1 { stack.append(id); continue }
                placeAgent(id, job, parent: job.id, x: places[index], v: v(places[index]), above: above, place: "\(spot.slot)/\(index)/\(([at.col] + borrowed)[index / perCell])", from: spot)
            }
            guard spill else { return 0 }
            stack.sort { (taken[$0]!, $0) < (taken[$1]!, $1) }
            let x = places[places.count - 1], at0 = v(x), small = StackedMapLayout.smallFace
            let shown = stack.prefix(3), rest = stack.dropFirst(3)
            for (i, id) in shown.enumerated() {
                let frame = rect(x + (CGFloat(i) - CGFloat(shown.count - 1) / 2) * 27 - small / 2, at0, small, small, above)
                add(id, job.id, .agent, style: .small, centre: CGPoint(x: frame.midX, y: frame.midY), radius: small / 2, frame: frame, hidden: job.below(id), place: "\(spot.slot)/stack\(i)", above: above)
                branch(job.id, id, spot, frame.midX, at0, above)
            }
            let hidden = rest.reduce(0) { $0 + 1 + job.below($1) }
            let more = More(id: job.id, count: shown.count + hidden, frame: rect(x - seatWidth / 2 + 4, at0 + small + 3, seatWidth - 8, 16, above))
            out.mores.append(more); walls.append((job.id, more.frame))
            return hidden
        }

        mutating func placeAgent(_ id: String, _ job: Job, parent: String, x: CGFloat, v: CGFloat, above: Bool, place: String, from spot: Spot) {
            let wide = min(satellites ? 120 : 130, seatWidth - (satellites ? 48 : 6)), face = StackedMapLayout.face
            let frame = rect(x - wide / 2, v, wide, StackedMapLayout.agentHeight, above)
            let centre = CGPoint(x: x, y: y(v + face / 2, above)), words = rect(x - wide / 2, v + face + 2, wide, StackedMapLayout.agentHeight - face - 2, above)
            var hidden = job.below(id)
            let index = out.items.count
            add(id, parent, .agent, style: .agent, centre: centre, radius: face / 2, frame: frame, words: words, place: place, above: above)
            if spot.slot >= 0 { branch(parent, id, spot, x, v, above) }
            if satellites, spot.slot >= 0, let kids = job.nested[id], !kids.isEmpty {
                let taken = seat(id, kids, limit: 2), r = StackedMapLayout.nestedFace / 2
                for kid in kids where taken[kid]! < 2 {
                    let way: CGFloat = taken[kid]! == 0 ? 1 : -1
                    let cx = x + way * (wide / 2 + 3 + r), kidV = v + face / 2 - r, under = job.nested[kid] ?? [], beneath = job.below(kid)
                    var box = rect(cx - r, kidV, 2 * r, 2 * r, above)
                    let at = CGPoint(x: cx, y: box.midY), counted = beneath > 1
                    if counted { box = box.union(rect(cx - r - 2, kidV + 2 * r, 2 * r + 4, 15, above)) }
                    add(kid, id, .agent, style: .nested, centre: at, radius: r, frame: box, hidden: counted ? beneath : 0, place: place + "/\(taken[kid]!)", above: above)
                    edge(id, kid, Self.curve(CGPoint(x: x + way * face / 2, y: centre.y), CGPoint(x: x + way * (face / 2 + 8), y: centre.y - 4), CGPoint(x: cx - way * (r + 8), y: centre.y - 4), CGPoint(x: cx - way * r, y: centre.y)))
                    hidden -= 1 + beneath
                    if beneath == 1, let last = under.first {
                        let lastV = kidV + 2 * r + 8, lastBox = rect(cx - r, lastV, 2 * r, 2 * r, above)
                        add(last, kid, .agent, style: .nested, centre: CGPoint(x: cx, y: lastBox.midY), radius: r, frame: lastBox, place: place + "/\(taken[kid]!)/0", above: above)
                        let a = y(kidV + 2 * r, above), b = y(lastV, above)
                        edge(kid, last, Self.curve(CGPoint(x: cx, y: a), CGPoint(x: cx + way * 3, y: a + (b - a) / 3), CGPoint(x: cx + way * 3, y: a + (b - a) * 2 / 3), CGPoint(x: cx, y: b)))
                    }
                }
            }
            out.items[index].node.hiddenAgents = hidden
            out.geometry.nodes[out.geometry.nodes.firstIndex { $0.id == id }!].hiddenAgents = hidden
        }

        /// Short of room: bare faces in fixed seats, nearest the job first, then the count.
        mutating func placeBare(_ job: Job, _ spot: Spot, _ above: Bool) -> Int {
            guard !job.agents.isEmpty else { return 0 }
            let at = cell(spot.slot), face = StackedMapLayout.bareFace, pitch = face + 4
            let start = left(at.col), room = min(cellWidth, 340) - 50, count = max(1, Int(room / pitch))
            let origin = min(max(start, spot.centre.x - CGFloat(count) * pitch / 2), start + cellWidth - CGFloat(count) * pitch - 50)
            let places = (0..<count).map { origin + CGFloat($0) * pitch + face / 2 }.sorted { (abs($0 - spot.centre.x), $0) < (abs($1 - spot.centre.x), $1) }
            let taken = seat(job.id, job.agents, limit: count), v = spot.v + StackedMapLayout.dot + 6 + spare * 0.4
            var hidden = 0
            for id in job.agents {
                let index = taken[id]!
                if index >= count { hidden += 1 + job.below(id); continue }
                let frame = rect(places[index] - face / 2, v, face, face, above)
                add(id, job.id, .agent, style: .small, centre: CGPoint(x: frame.midX, y: frame.midY), radius: face / 2, frame: frame, hidden: job.below(id), place: "\(spot.slot)/\(index)/bare", above: above)
                branch(job.id, id, spot, frame.midX, v, above)
            }
            if hidden > 0 {
                let more = More(id: job.id, count: hidden, frame: rect(origin + CGFloat(count) * pitch, v + 6, 50, 16, above))
                out.mores.append(more); walls.append((job.id, more.frame))
            }
            return hidden
        }

        /// Either side of Pulsar, so no line to a job has to pass them.
        mutating func placeOwn(_ job: Job) {
            let room = min(230, midX - 76 - StackedMapLayout.margin), each = room >= 168 ? 2 : 1, width = room / CGFloat(each)
            let offsets: [CGFloat] = (0..<(2 * each)).map { i in (i % 2 == 0 ? 1 : -1) * (76 + (CGFloat(i / 2) + 0.5) * width) }
            let taken = seat(job.id, job.agents, limit: offsets.count), spill = taken.values.contains { $0 >= offsets.count }
            var stack: [String] = []
            let hub = CGPoint(x: midX, y: top + StackedMapLayout.hubDrop), wide = width - 6
            func line(_ id: String, _ x: CGFloat, _ faceTop: CGFloat, far: Bool) -> CGPath {
                let way: CGFloat = x < midX ? -1 : 1
                let from = CGPoint(x: hub.x + way * 28, y: hub.y - 16)
                let rise: CGFloat = far ? top - 6 : top + 12
                return Self.curve(from, CGPoint(x: from.x + way * 24, y: rise), CGPoint(x: x - way * (far ? 34 : 12), y: rise), CGPoint(x: x, y: faceTop))
            }
            for id in job.agents {
                let index = taken[id]!
                if spill && index >= offsets.count - 1 { stack.append(id); continue }
                let far = index >= 2, x = midX + offsets[index], y0 = top + (far ? 38 : 30), face = StackedMapLayout.face
                let frame = CGRect(x: x - wide / 2, y: y0, width: wide, height: StackedMapLayout.agentHeight)
                add(id, MapGeometry.pulsarID, .agent, style: .agent, centre: CGPoint(x: x, y: y0 + face / 2), radius: face / 2, frame: frame,
                    words: CGRect(x: frame.minX, y: y0 + face + 2, width: wide, height: StackedMapLayout.agentHeight - face - 2), hidden: job.below(id), place: "own/\(index)")
                edge(MapGeometry.pulsarID, id, line(id, x, y0, far: far))
            }
            guard spill else { return }
            stack.sort { (taken[$0]!, $0) < (taken[$1]!, $1) }
            let last = offsets.count - 1, far = last >= 2, x = midX + offsets[last], y0 = top + (far ? 38 : 30), small = StackedMapLayout.smallFace
            let shown = stack.prefix(min(3, Int((width - 2) / 27))), rest = stack.dropFirst(shown.count)
            for (i, id) in shown.enumerated() {
                let frame = CGRect(x: x + (CGFloat(i) - CGFloat(shown.count - 1) / 2) * 27 - small / 2, y: y0, width: small, height: small)
                add(id, MapGeometry.pulsarID, .agent, style: .small, centre: CGPoint(x: frame.midX, y: frame.midY), radius: small / 2, frame: frame, hidden: job.below(id), place: "own/stack\(i)")
                edge(MapGeometry.pulsarID, id, line(id, frame.midX, y0, far: far))
            }
            let hidden = rest.reduce(0) { $0 + 1 + job.below($1) }
            out.geometry.nodes[0].hiddenAgents = hidden; out.items[0].node.hiddenAgents = hidden
            let more = More(id: job.id, count: shown.count + hidden, frame: CGRect(x: x - wide / 2, y: y0 + small + 3, width: wide, height: 16))
            out.mores.append(more); walls.append((job.id, more.frame))
        }

        // MARK: Lines

        /// Job to agent. It never passes the far edge of the gap between them until it arrives,
        /// and nearer seats sit further out, so it cannot cross another agent.
        mutating func branch(_ from: String, _ to: String, _ spot: Spot, _ x: CGFloat, _ v: CGFloat, _ above: Bool) {
            let dx = x - spot.centre.x, way: CGFloat = abs(dx) < 1 ? 0 : dx < 0 ? -1 : 1
            // Leave the dot on the side the agent is on.
            let lean = min(1, abs(dx) / 60) * 0.9, r = StackedMapLayout.dot / 2
            let a = CGPoint(x: spot.centre.x + way * r * sin(lean), y: spot.v + r + r * cos(lean)), b = CGPoint(x: x, y: v), drop = max(1, b.y - a.y)
            func p(_ x: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: x, y: y(v, above)) }
            edge(from, to, Self.curve(p(a.x, a.y), p(a.x + dx * 0.45, a.y + drop * 0.3), p(b.x - way * min(abs(dx) * 0.12, 14), a.y + drop * 0.45), p(b.x, b.y)))
        }

        /// Pulsar to job: one sweep if the way is clear, otherwise by the lanes between cells.
        mutating func trunk(_ job: Job) {
            let slot = seats.jobs[job.id]!, at = cell(slot), spot = spot(slot), to = spot.centre
            let way: CGFloat = to.x < midX ? -1 : 1, r = StackedMapLayout.dot / 2, hub = CGPoint(x: midX, y: top + StackedMapLayout.hubDrop)
            let angle: CGFloat = min(0.9, abs(to.x - midX) / 320)
            let a = at.above ? CGPoint(x: hub.x + way * 40 * sin(angle), y: hub.y - 40 * cos(angle)) : CGPoint(x: midX + way * 6, y: bottom)
            let b = CGPoint(x: to.x - way * r, y: to.y), run = abs(b.x - a.x), rise = b.y - a.y
            let options = [
                Self.curve(a, CGPoint(x: a.x + way * run * 0.1, y: a.y + rise * 0.55), CGPoint(x: b.x - way * run * 0.55, y: b.y), b),
                Self.curve(a, CGPoint(x: a.x, y: a.y + rise * 0.8), CGPoint(x: b.x - way * run * 0.6, y: b.y), b),
                Self.curve(a, CGPoint(x: a.x + way * run * 0.5, y: a.y + rise * 0.15), CGPoint(x: b.x - way * run * 0.35, y: b.y), b),
                Self.curve(a, CGPoint(x: a.x, y: b.y), CGPoint(x: a.x, y: b.y), b)]
            let text = out.items.first { $0.id == job.id }!.words
            for path in options where clear(path, job.id, text) { return edge(MapGeometry.pulsarID, job.id, path) }
            let outer = cols == 4 && (at.col == 0 || at.col == 3)
            let lane = outer ? (at.col == 0 ? left(1) - 8 : left(3) - 8) : midX, channel = y(spot.start + 3, at.above)
            let points = outer ? [a, CGPoint(x: midX, y: channel), CGPoint(x: lane, y: channel), CGPoint(x: lane, y: b.y), b] : [a, CGPoint(x: midX, y: (a.y + b.y) / 2), CGPoint(x: midX, y: b.y), b]
            edge(MapGeometry.pulsarID, job.id, Self.rounded(points))
        }
        func clear(_ path: CGPath, _ id: String, _ text: CGRect) -> Bool {
            let points = MapLayoutPath.points(path, 40).dropFirst()
            let reach = path.boundingBoxOfPath
            for (owner, wall) in walls where owner != MapGeometry.pulsarID {
                let wall = (owner == id && wall.contains(CGPoint(x: text.midX, y: text.midY)) ? text : wall).insetBy(dx: -3, dy: -3)
                if wall.intersects(reach), points.contains(where: { wall.contains($0) }) { return false }
            }
            return true
        }
        static func curve(_ a: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ b: CGPoint) -> CGPath {
            let path = CGMutablePath(); path.move(to: a); path.addCurve(to: b, control1: c1, control2: c2); return path
        }
        static func rounded(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath(); path.move(to: points[0])
            for i in 1..<(points.count - 1) {
                let p = points[i - 1], q = points[i], n = points[i + 1]
                func toward(_ other: CGPoint) -> CGPoint {
                    let length = max(0.01, hypot(other.x - q.x, other.y - q.y)), r = min(34, length / 2)
                    return CGPoint(x: q.x + (other.x - q.x) * r / length, y: q.y + (other.y - q.y) * r / length)
                }
                path.addLine(to: toward(p)); path.addQuadCurve(to: toward(n), control: q)
            }
            path.addLine(to: points[points.count - 1])
            return path
        }
    }

    /// Every agent belongs to whoever started it, inside its nearest job on the map.
    static func jobs(_ rows: [LiveSession], isSeat: (LiveSession) -> Bool) -> [Job] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var direct: [String: [String]] = [:], nested: [String: [String: [String]]] = [:], order: [String] = []
        for row in rows.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
            if isSeat(row) { continue }
            if !row.isAgent { order.append(row.id); continue }
            var parent = row.parentId, seen: Set<String> = [row.id], owner = LiveMapGraph.centreID, loop = false
            while let id = parent, let step = byID[id] {
                if !seen.insert(id).inserted { loop = true; break }
                if isSeat(step) { break }
                if !step.isAgent { owner = id; break }
                parent = step.parentId
            }
            if !loop, let starter = row.parentId, let step = byID[starter], step.isAgent, !isSeat(step) { nested[owner, default: [:]][starter, default: []].append(row.id) }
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
