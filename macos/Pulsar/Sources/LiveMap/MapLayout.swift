import CoreGraphics
import Foundation

/// Where everything on the live map sits. A pure function of the work, the panel and the seats
/// already taken, so a still map recomputes nothing and whoever is already drawn stays put.
///
/// The panel is two fans of cells, above and below Pulsar. A cell's place depends only on the
/// panel, never on how many jobs there are: a job takes the first free cell and keeps it. Its
/// agents sit in an arc around its dot, also in fixed seats, and borrow empty neighbouring cells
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
        /// Beside the dot (jobs) or the far side of the face (agents); empty for bare faces.
        var words: CGRect
        /// Changes when the node is given another place, not when the panel resizes.
        var place: String
        var above = false
        var id: String { node.id }
    }
    /// The words beside a face stack: everyone in it, next to named faces or (`all`) on its own.
    struct More: Equatable, Identifiable { var id: String; var count: Int; var all: Bool; var frame: CGRect }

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
    private static let named: CGFloat = 148, tight: CGFloat = 76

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
        var cols = 2, rows = 1, seatWidth: CGFloat = 84, layers = 0
        /// Column edges and dots, by side: above, then below.
        var cells: [[ClosedRange<CGFloat>]] = [], dots: [[CGFloat]] = []
        var depth: CGFloat = 0, spare: CGFloat = 0
        var top: CGFloat = 0, bottom: CGFloat = 0, midX: CGFloat = 0
        var bare: Bool { out.bare }
        /// Faces and words no line may touch, with the nodes they belong to.
        var walls: [(String, CGRect)] = []
        var branches: [(from: String, to: String, spot: Spot, x: CGFloat, v: CGFloat, r: CGFloat)] = []

        init(jobs: [Job], size: CGSize, seats: Seats) { self.jobs = jobs; panel = size; self.seats = seats }

        // Cells: index to row, side and column. Neighbours in the order are far apart on the map.
        static let two: [(above: Bool, col: Int)] = [(false, 0), (true, 1), (true, 0), (false, 1)]
        static let four: [(above: Bool, col: Int)] = [(false, 1), (true, 2), (true, 0), (false, 3), (true, 1), (false, 2), (false, 0), (true, 3)]
        var ring: [(above: Bool, col: Int)] { cols == 2 ? Self.two : Self.four }
        func cell(_ slot: Int) -> (row: Int, above: Bool, col: Int) { let at = ring[slot % ring.count]; return (slot / ring.count, at.above, at.col) }
        func slot(row: Int, above: Bool, col: Int) -> Int { row * ring.count + ring.firstIndex { $0.above == above && $0.col == col }! }
        mutating func run() {
            out.geometry.size = panel
            midX = panel.width / 2
            cols = StackedMapLayout.columns(panel.width)
            measure()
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
            // Room for small faces hanging from whoever started them: none, one layer or two.
            layers = bare ? 0 : spare >= 130 ? 2 : spare >= 70 ? 1 : 0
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
            for at in branches { branch(at) }
            for job in placed { trunk(job) }
            out.seats = seats
        }

        /// Two uneven columns, the wider one around the dot nearer Pulsar; or four even ones.
        mutating func measure() {
            let w = panel.width, m = StackedMapLayout.margin
            if cols == 2 {
                let below = w * 0.44, above = max(w * 0.54, min(w * 0.64, w - m - 176))
                seatWidth = min(92, (w - m - 3 - below) / 3)
                let low = below + seatWidth + 1, high = above - seatWidth - 1
                cells = [[m...high, (high + 2)...(w - m)], [m...low, (low + 2)...(w - m)]]
                dots = [[max(min(w * 0.31, high - 34), m + 100), above], [below, max(low + 34, min(w * 0.76, w - m - 124))]]
            } else {
                let each = (w - 2 * m - 48) / 4
                seatWidth = min(104, each / CGFloat(max(2, Int(each / 84))))
                let even = (0..<4).map { i -> ClosedRange<CGFloat> in let l = m + CGFloat(i) * (each + 16); return l...(l + each) }
                cells = [even, even]
                dots = [[0.52, 0.64, 0.42, 0.40], [0.58, 0.56, 0.36, 0.50]].map { side in zip(even, side).map { $0.lowerBound + each * $1 } }
            }
        }
        func bounds(_ above: Bool, _ col: Int) -> ClosedRange<CGFloat> { cells[above ? 0 : 1][col] }

        /// Whoever has a place keeps it; newcomers take the first empty one.
        static func keep(_ old: [String: Int], _ ids: [String]) -> [String: Int] {
            let wanted = Set(ids)
            var kept = old.filter { wanted.contains($0.key) }, taken = Set(kept.values), next = 0
            for id in ids where kept[id] == nil {
                while taken.contains(next) { next += 1 }
                kept[id] = next; taken.insert(next)
            }
            return kept
        }
        /// Seats by number, from those open now. Beyond them an agent overflows, numbered from `spill`.
        static let spill = 10_000
        mutating func seat(_ group: String, _ ids: [String], open: [Int]) -> [String: Int] {
            let allowed = Set(open), wanted = Set(ids)
            var kept = (seats.agents[group] ?? [:]).filter { wanted.contains($0.key) && allowed.contains($0.value) }
            let taken = Set(kept.values)
            var free = open.filter { !taken.contains($0) }[...], tail = Self.spill
            // Those who already overflowed come first, in their own order.
            let old = seats.agents[group] ?? [:]
            let waiting = ids.enumerated().filter { kept[$0.element] == nil }.sorted { (old[$0.element] ?? .max, $0.offset) < (old[$1.element] ?? .max, $1.offset) }
            for (_, id) in waiting { if let next = free.popFirst() { kept[id] = next } else { kept[id] = tail; tail += 1 } }
            seats.agents[group] = kept
            return kept
        }
        /// Every seat along a job's side, nearest its dot first. A seat's number is its place in
        /// this list, whoever happens to be next door.
        func row(_ slot: Int) -> [CGFloat] {
            let at = cell(slot), own = bounds(at.above, at.col), dot = dots[at.above ? 0 : 1][at.col], s = seatWidth
            let count = CGFloat(Int((own.upperBound - own.lowerBound + 0.01) / s))
            var x = min(max(dot - count * s / 2, own.lowerBound), own.upperBound - count * s) + s / 2
            while x - s * 1.5 >= StackedMapLayout.margin - 0.01 { x -= s }
            var all: [CGFloat] = []
            while x + s / 2 <= panel.width - StackedMapLayout.margin + 0.01 { all.append(x); x += s }
            return all.sorted { (abs($0 - dot).rounded(), $0) < (abs($1 - dot).rounded(), $1) }
        }
        /// Cells a seat stands in.
        func under(_ x: CGFloat, _ slot: Int) -> [Int] {
            let at = cell(slot)
            return (0..<cols).filter { let c = bounds(at.above, $0); return c.lowerBound < x + seatWidth / 2 - 0.5 && c.upperBound > x - seatWidth / 2 + 0.5 }
                .map { self.slot(row: at.row, above: at.above, col: $0) }
        }
        /// Open seats, walking out from the dot and stopping each way at the first closed cell.
        func open(_ slot: Int, _ places: [CGFloat], allowed: (Int) -> Bool) -> [Int] {
            let at = cell(slot), dot = dots[at.above ? 0 : 1][at.col]
            var shut: Set<Bool> = [], result: [Int] = []
            for (i, x) in places.enumerated() where !shut.contains(x < dot) {
                if under(x, slot).allSatisfy({ $0 == slot || allowed($0) }) { result.append(i) } else { shut.insert(x < dot) }
            }
            return result
        }
        /// A job with more agents than its own cell seats borrows the empty cells next to it.
        /// A loan stands while anyone sits in it, so one agent leaving moves no other.
        mutating func lend(_ placed: [Job]) {
            let used = Set(seats.jobs.values), old = seats.lent
            var gone = Set<Int>()
            seats.lent = [:]
            guard !bare, rows == 1 else { return }
            for job in placed {
                let slot = seats.jobs[job.id]!, places = row(slot), mine = Set(old[job.id] ?? [])
                let sat = Set(job.agents.compactMap { seats.agents[job.id]?[$0] })
                for i in open(slot, places, allowed: { mine.contains($0) && !used.contains($0) && !gone.contains($0) }) where sat.contains(i) {
                    for c in under(places[i], slot) where c != slot && seats.lent[job.id]?.contains(c) != true { seats.lent[job.id, default: []].append(c) }
                }
                gone.formUnion(seats.lent[job.id] ?? [])
            }
            for job in placed {
                let slot = seats.jobs[job.id]!, places = row(slot), mine = Set(seats.lent[job.id] ?? [])
                for i in open(slot, places, allowed: { mine.contains($0) || (!used.contains($0) && !gone.contains($0)) }).prefix(job.agents.count) {
                    for c in under(places[i], slot) where c != slot && seats.lent[job.id]?.contains(c) != true { seats.lent[job.id, default: []].append(c); gone.insert(c) }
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

        struct Spot { var slot: Int; var centre: CGPoint; var v: CGFloat }
        func spot(_ slot: Int) -> Spot {
            let at = cell(slot)
            // Uneven on purpose: no two dots stand at the same distance.
            let dip: [CGFloat] = cols == 2 ? [0.35, 0.75, 0, 1] : [1, 0.75, 0.1, 0.25, 0.9, 0.6, 0, 0.35]
            let reach = bare ? spare * 0.3 : cols == 2 ? min(44, spare * 0.5) : min(70, spare * 0.4)
            let v = CGFloat(at.row) * depth + (bare ? 21 : 30 + min(36, spare * 0.22)) + reach * dip[slot % dip.count]
            return Spot(slot: slot, centre: CGPoint(x: dots[at.above ? 0 : 1][at.col], y: y(v, at.above)), v: v)
        }
        /// Outwards from the dot, as wide as there is room for.
        func label(_ spot: Spot) -> CGRect {
            let at = cell(spot.slot), cell = bounds(at.above, at.col), x = spot.centre.x, leftward = x < midX, gap = StackedMapLayout.dot / 2 + 4
            let room = min(210, leftward ? x - gap - cell.lowerBound : cell.upperBound - x - gap)
            return CGRect(x: leftward ? x - gap - room : x + gap, y: spot.centre.y - StackedMapLayout.labelHeight / 2, width: room, height: StackedMapLayout.labelHeight)
        }

        mutating func place(_ job: Job) {
            let slot = seats.jobs[job.id]!, at = cell(slot), spot = spot(slot), dot = StackedMapLayout.dot, label = label(spot)
            let box = label.union(CGRect(x: spot.centre.x - dot / 2, y: spot.centre.y - dot / 2, width: dot, height: dot))
            add(job.id, MapGeometry.pulsarID, .job, style: .job, centre: spot.centre, radius: dot / 2, frame: box, words: label, place: "job\(slot)", above: at.above)
            hide(job.id, bare ? placeBare(job, spot, at.above) : placeArc(job, spot, at.above))
        }
        mutating func hide(_ id: String, _ count: Int) {
            let index = out.items.firstIndex { $0.id == id }!
            out.items[index].node.hiddenAgents = count; out.geometry.nodes[index].hiddenAgents = count
        }

        mutating func placeArc(_ job: Job, _ spot: Spot, _ above: Bool) -> Int {
            let at = cell(spot.slot), s = seatWidth, face = StackedMapLayout.face, start = spot.v - CGFloat(at.row) * depth
            let places = row(spot.slot), loans = Set(seats.lent[job.id] ?? [])
            let openNow = open(spot.slot, places) { loans.contains($0) }, taken = seat(job.id, job.agents, open: openNow)
            // Around the dot: the seat straight beyond it furthest out, the ends drawn back level
            // with it, all at about the same distance. Never nearer than its own words allow.
            let near = 15 + 9 + face / 2 + min(18, spare * 0.1)
            let far = max(near + 18, min(near + s * 1.05, depth - start - (StackedMapLayout.agentHeight - face / 2) - 4 - CGFloat(layers) * 28))
            let lean: CGFloat = [0.12, -0.14, 0.1, -0.1][spot.slot % 4] * s
            func v(_ x: CGFloat) -> CGFloat {
                let d = abs(x - spot.centre.x + lean) / (1.5 * s), end = min(1, d)
                // Beyond the arc's ends, still a little nearer each step, so a line passes over.
                return spot.v + far - (far - near) * end * end - (d > 1 ? min(6, (d - 1) * 4) : 0) - face / 2
            }
            let over = job.agents.contains { taken[$0]! >= Self.spill }
            // A stack stays by the dot; names reach further out than it does.
            let pile = over ? (openNow.last { abs(places[$0] - spot.centre.x) <= 1.7 * s } ?? openNow.last ?? 0) : -1
            var stack: [String] = []
            for id in job.agents {
                let index = taken[id]!
                if index == pile || index >= Self.spill { stack.append(id); continue }
                placeAgent(id, job, parent: job.id, x: places[index], v: v(places[index]), above: above, place: "\(spot.slot)/\(index)", from: spot)
            }
            guard over else { return 0 }
            stack.sort { (taken[$0]!, $0) < (taken[$1]!, $1) }
            let x = places[pile], top = v(x) + 4, small = StackedMapLayout.smallFace, pitch = min(27, (s - small) / 2)
            let count = pitch >= small + 1 ? 3 : 2, shown = stack.prefix(count), rest = stack.dropFirst(count), step = count == 3 ? pitch : 27
            for (i, id) in shown.enumerated() {
                let frame = rect(x + (CGFloat(i) - CGFloat(shown.count - 1) / 2) * step - small / 2, top, small, small, above)
                add(id, job.id, .agent, style: .small, centre: CGPoint(x: frame.midX, y: frame.midY), radius: small / 2, frame: frame, hidden: job.below(id), place: "\(spot.slot)/stack\(i)", above: above)
                branches.append((job.id, id, spot, frame.midX, top, small / 2))
            }
            let hidden = rest.reduce(0) { $0 + 1 + job.below($1) }
            let more = More(id: job.id, count: shown.count + hidden, all: stack.count == job.agents.count, frame: rect(x - s / 2 + 2, top + small + 3, s - 4, 16, above))
            out.mores.append(more); walls.append((job.id, more.frame))
            return hidden
        }

        mutating func placeAgent(_ id: String, _ job: Job, parent: String, x: CGFloat, v: CGFloat, above: Bool, place: String, from spot: Spot) {
            let wide = seatWidth - 4, face = StackedMapLayout.face, tall = StackedMapLayout.agentHeight, r = StackedMapLayout.nestedFace / 2
            add(id, parent, .agent, style: .agent, centre: CGPoint(x: x, y: y(v + face / 2, above)), radius: face / 2, frame: rect(x - wide / 2, v, wide, tall, above),
                words: rect(x - wide / 2, v + face + 2, wide, tall - face - 2, above), place: place, above: above)
            branches.append((parent, id, spot, x, v, face / 2))
            var hidden = job.below(id)
            if layers > 0, let kids = job.nested[id], !kids.isEmpty {
                // Beyond its starter's words, the third layer beyond that.
                let room = [0, 1, 2], taken = seat(id, kids, open: room), side = min(24, seatWidth / 2 - r - 2), offsets: [CGFloat] = [0, side, -side]
                for kid in kids where taken[kid]! < room.count {
                    let cx = x + offsets[taken[kid]!], kidV = v + tall + 10
                    let box = rect(cx - r, kidV, 2 * r, 2 * r, above)
                    add(kid, id, .agent, style: .nested, centre: CGPoint(x: cx, y: box.midY), radius: r, frame: box, place: place + "/\(taken[kid]!)", above: above)
                    edge(id, kid, drop(x, v + tall + 1, cx, kidV, above))
                    hidden -= 1
                    // The only one it started: drawn under it. More than one are counted on the named face.
                    if layers > 1, let under = job.nested[kid], under.count == 1, let last = under.first {
                        let lastV = kidV + 2 * r + 10, lastBox = rect(cx - r, lastV, 2 * r, 2 * r, above)
                        add(last, kid, .agent, style: .nested, centre: CGPoint(x: cx, y: lastBox.midY), radius: r, frame: lastBox, place: place + "/\(taken[kid]!)/0", above: above)
                        edge(kid, last, drop(cx, kidV + 2 * r, cx, lastV, above))
                        hidden -= 1
                    }
                }
            }
            hide(id, hidden)
        }
        func drop(_ x0: CGFloat, _ v0: CGFloat, _ x1: CGFloat, _ v1: CGFloat, _ above: Bool) -> CGPath {
            let third = (v1 - v0) / 3, bow: CGFloat = x0 == x1 ? 2 : 0
            return Self.curve(CGPoint(x: x0, y: y(v0, above)), CGPoint(x: x0 + bow, y: y(v0 + third * 1.5, above)), CGPoint(x: x1 + bow, y: y(v1 - third * 1.5, above)), CGPoint(x: x1, y: y(v1, above)))
        }

        /// Short of room: bare faces in fixed seats, nearest the job first, then the count.
        mutating func placeBare(_ job: Job, _ spot: Spot, _ above: Bool) -> Int {
            guard !job.agents.isEmpty else { return 0 }
            let at = cell(spot.slot), cell = bounds(at.above, at.col), face = StackedMapLayout.bareFace, pitch = face + 4, text: CGFloat = 54
            let start = cell.lowerBound, width = cell.upperBound - cell.lowerBound, count = max(1, Int((min(width, 340) - text) / pitch))
            let origin = min(max(start, spot.centre.x - CGFloat(count) * pitch / 2), start + width - CGFloat(count) * pitch - text)
            let places = (0..<count).map { origin + CGFloat($0) * pitch + face / 2 }.sorted { (abs($0 - spot.centre.x), $0) < (abs($1 - spot.centre.x), $1) }
            let taken = seat(job.id, job.agents, open: Array(0..<count)), v = spot.v + 15 + 9 + spare * 0.3
            var hidden = 0
            for id in job.agents {
                let index = taken[id]!
                if index >= count { hidden += 1 + job.below(id); continue }
                let frame = rect(places[index] - face / 2, v, face, face, above)
                add(id, job.id, .agent, style: .small, centre: CGPoint(x: frame.midX, y: frame.midY), radius: face / 2, frame: frame, hidden: job.below(id), place: "\(spot.slot)/\(index)/bare", above: above)
                branches.append((job.id, id, spot, frame.midX, v, face / 2))
            }
            if hidden > 0 {
                let more = More(id: job.id, count: hidden, all: false, frame: rect(origin + CGFloat(count) * pitch, v + 6, text, 16, above))
                out.mores.append(more); walls.append((job.id, more.frame))
            }
            return hidden
        }

        /// Either side of Pulsar, so no line to a job has to pass them.
        mutating func placeOwn(_ job: Job) {
            let room = min(230, midX - 76 - StackedMapLayout.margin), each = room >= 168 ? 2 : 1, width = room / CGFloat(each)
            let offsets: [CGFloat] = (0..<(2 * each)).map { i in (i % 2 == 0 ? 1 : -1) * (76 + (CGFloat(i / 2) + 0.5) * width) }
            let taken = seat(job.id, job.agents, open: Array(offsets.indices)), spill = taken.values.contains { $0 >= offsets.count }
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
            let more = More(id: job.id, count: shown.count + hidden, all: false, frame: CGRect(x: x - wide / 2, y: y0 + small + 3, width: wide, height: 16))
            out.mores.append(more); walls.append((job.id, more.frame))
        }

        // MARK: Lines

        /// Job to agent: towards it, or straight out first if its own words or another face are in the way.
        mutating func branch(_ at: (from: String, to: String, spot: Spot, x: CGFloat, v: CGFloat, r: CGFloat)) {
            let above = cell(at.spot.slot).above, dx = at.x - at.spot.centre.x, way: CGFloat = abs(dx) < 1 ? 0 : dx < 0 ? -1 : 1, r = StackedMapLayout.dot / 2
            let mid = at.v + at.r, base = at.spot.v
            func p(_ x: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: x, y: y(v, above)) }
            func path(_ leave: CGFloat, _ arrive: CGFloat, _ pull: CGFloat, _ settle: CGFloat) -> CGPath {
                let a = (x: at.spot.centre.x + way * r * sin(leave), v: base + r * cos(leave)), b = (x: at.x - way * at.r * sin(arrive), v: mid - at.r * cos(arrive))
                let length = hypot(b.x - a.x, b.v - a.v)
                // Always outwards: never past the face and back.
                let drop = max(1, b.v - a.v)
                return Self.curve(p(a.x, a.v), p(a.x + way * sin(leave) * length * pull, a.v + min(drop * 0.8, cos(leave) * length * pull)),
                                  p(b.x - way * sin(arrive) * length * settle, b.v - min(drop * 0.55, cos(arrive) * length * settle)), p(b.x, b.v))
            }
            let bearing = atan2(abs(dx), max(1, mid - base))
            var last = path(0, 0, 0.1, 0.1)
            for (leave, arrive, pull, settle) in [(min(1.3, bearing), min(0.8, bearing * 0.5), 0.38, 0.35), (min(0.9, bearing * 0.75), min(0.95, bearing * 0.5), 0.4, 0.3), (min(0.7, bearing * 0.5), min(0.6, bearing * 0.35), 0.45, 0.25),
                                                  (min(0.4, bearing * 0.3), 0.3, 0.35, 0.18), (0.2, 0, 0.25, 0.2), (0, 0, 0.16, 0.16), (0, 0, 0.1, 0.1)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
                last = path(leave, arrive, pull, settle)
                if clear(last, at.from, at.to) { return edge(at.from, at.to, last) }
            }
            // Barely room: down past the words, then along above the faces.
            edge(at.from, at.to, Self.curve(p(at.spot.centre.x, base + r), p(at.spot.centre.x, at.v + 4), p(at.spot.centre.x + dx * 0.55, at.v - 3), p(at.x, at.v)))
        }

        /// Pulsar to job: one sweep straight for it if the way is clear, otherwise by the lanes between cells.
        mutating func trunk(_ job: Job) {
            let slot = seats.jobs[job.id]!, at = cell(slot), spot = spot(slot), to = spot.centre
            let way: CGFloat = to.x < midX ? -1 : 1, r = StackedMapLayout.dot / 2, hub = CGPoint(x: midX, y: top + StackedMapLayout.hubDrop)
            let angle = min(1.05, atan2(abs(to.x - hub.x), abs(to.y - hub.y)))
            let a = at.above ? CGPoint(x: hub.x + way * 42 * sin(angle), y: hub.y - 42 * cos(angle)) : CGPoint(x: midX + way * min(24, abs(to.x - midX) * 0.12), y: bottom)
            let out: CGFloat = at.above ? -1 : 1
            // A shallow line barely bows, so it never passes its dot and comes back.
            let slope = min(1, abs(to.y - a.y) / max(1, abs(to.x - a.x)) * 1.1)
            for (curve, lift) in [(0.16, 0.0), (0.26, 0.0), (0.06, 0.0), (-0.1, 0.0), (0.2, 0.5), (0.36, 0.2)] as [(CGFloat, CGFloat)] {
                let bow = curve * slope
                // Arrive on the side it comes from, a little from above.
                let face = atan2(abs(to.x - a.x), abs(to.y - a.y)) * (1 + bow * 0.6)
                let turn = min(1.5, face)
                let b = CGPoint(x: to.x - way * r * sin(turn), y: to.y - out * r * cos(turn)), dx = b.x - a.x, dy = b.y - a.y
                let length = hypot(dx, dy), normal = CGPoint(x: -dy / max(1, length) * way * out * -1, y: dx / max(1, length) * way * out * -1)
                let c1 = CGPoint(x: a.x + dx * 0.35 - normal.x * length * bow, y: a.y + dy * 0.35 - normal.y * length * bow)
                let c2 = CGPoint(x: a.x + dx * 0.72 - normal.x * length * (bow + lift * 0.1), y: a.y + dy * 0.72 - normal.y * length * (bow + lift * 0.1))
                let path = Self.curve(a, c1, c2, b)
                if clear(path, job.id, job.id) { return edge(MapGeometry.pulsarID, job.id, path) }
            }
            let b = CGPoint(x: to.x - way * r, y: to.y), side = cells[at.above ? 0 : 1]
            let outer = cols == 4 && (at.col == 0 || at.col == 3), inner = side[cols / 2 - 1].upperBound, middle = (inner + side[cols / 2].lowerBound) / 2
            let lane = outer ? (at.col == 0 ? side[0].upperBound + 8 : side[3].lowerBound - 8) : middle, channel = y(CGFloat(at.row) * depth + 3, at.above)
            let points = outer ? [a, CGPoint(x: middle, y: y(at.row == 0 ? 3 : 8, at.above)), CGPoint(x: middle, y: channel), CGPoint(x: lane, y: channel), CGPoint(x: lane, y: b.y), b]
                : [a, CGPoint(x: a.x, y: y(4, at.above)), CGPoint(x: middle, y: y(10, at.above)), CGPoint(x: middle, y: b.y), b]
            edge(MapGeometry.pulsarID, job.id, Self.rounded(points))
        }
        /// Clear of everyone's faces and words but the two ends, and of the job's own words.
        func clear(_ path: CGPath, _ from: String, _ to: String) -> Bool {
            let points = MapLayoutPath.points(path, 40).dropFirst().dropLast(), reach = path.boundingBoxOfPath
            for (owner, wall) in walls where owner != MapGeometry.pulsarID && owner != to || owner == from {
                var wall = wall
                if owner == from || owner == to {
                    guard let words = out.items.first(where: { $0.id == owner })?.words, !words.isEmpty, wall.contains(CGPoint(x: words.midX, y: words.midY)) else { continue }
                    wall = words
                }
                wall = wall.insetBy(dx: -2, dy: -2)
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
