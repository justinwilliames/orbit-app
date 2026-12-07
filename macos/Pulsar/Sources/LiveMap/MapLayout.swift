import CoreGraphics
import Foundation

/// Where everything on the live map sits. A pure function of the work, the panel and the seats
/// already taken, so a still map recomputes nothing and whoever is already drawn stays put.
///
/// The panel is two fans of cells, above and below Pulsar. A cell's place depends only on the
/// panel, never on how many jobs there are: a job takes the first free cell and keeps it. Its
/// agents sit in an arc around its dot, also in fixed seats, and borrow empty neighbouring cells,
/// then more rows. Short of room their portraits are drawn smaller, then the map grows taller:
/// everyone running is always drawn. Everything is worked out pointing down, then mirrored for the cells above, so lines always meet a face on
/// the side its words are not.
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
        var drawn: [String: Item] = [:]
        var panel: CGSize = .zero
    }
    /// Portrait sizes; every agent keeps its name, task and activity.
    enum Style: Equatable { case pulsar, job, agent, compact, named, small, tiny }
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
    /// How an agent is drawn. Width is the seat's when zero; each is tried before the next.
    struct Step { var style: Style; var face: CGFloat; var height: CGFloat; var pitch: CGFloat; var gap: CGFloat; var gutter: CGFloat; var sag: CGFloat }
    static let steps = [Step(style: .agent, face: 20, height: 66, pitch: 0, gap: 3, gutter: 10, sag: 14), Step(style: .compact, face: 28, height: 58, pitch: 0, gap: 4, gutter: 8, sag: 8),
                        Step(style: .compact, face: 0, height: 28, pitch: 64, gap: 4, gutter: 8, sag: 6), Step(style: .compact, face: 0, height: 28, pitch: 68, gap: 8, gutter: 8, sag: 4),
                        Step(style: .compact, face: 0, height: 28, pitch: 60, gap: 0, gutter: 0, sag: 0)]

    var geometry = MapGeometry()
    var items: [Item] = []
    var seats = Seats()
    /// Short panels or stacked rows of jobs: no arcs.
    var bare = false
    /// Rows of jobs each side; everything is spaced by it.
    var rows = 1
    var size: CGSize { geometry.size }
    var solids: [CGRect] { items.map(\.node.frame) }

    static let pulsarHeight: CGFloat = 120, pulsarRadius: CGFloat = 32, hubDrop: CGFloat = 40
    static let labelHeight: CGFloat = 30, dot: CGFloat = 18, face: CGFloat = 36, agentHeight: CGFloat = 66
    static let margin: CGFloat = 8
    private static let named: CGFloat = 148, tight: CGFloat = 76

    static func columns(_ width: CGFloat) -> Int { width >= 1000 ? 4 : 2 }

    static func make(jobs: [Job], size: CGSize, seats: Seats = Seats()) -> Self {
        var grow: CGFloat = 0, extra = 0
        while true {
            var builder = Builder(jobs: jobs, size: size, seats: seats, grow: grow, extra: extra)
            builder.run()
            if builder.short || builder.ownShort || (jobs.reduce(0, { $0 + $1.total }) > 16 && builder.out.items.contains { $0.node.radius == 0 }), let compact = compact(jobs: jobs, size: size) { return finish(compact, panel: size, previous: seats) }
            // Not everyone fits, even bare: more rows of cells, or taller ones, and the map scrolls.
            if builder.ownShort, extra < 3 { extra += 1 } else if builder.short || builder.ownShort, grow < 8000 { grow += max(26, grow * 0.2, (builder.missed / 26).rounded(.up) * 26) } else { return finish(builder.out, panel: size, previous: seats) }
        }
    }
    /// Keep occupied places when a new child requires the compact arrangement.
    private static func finish(_ layout: Self, panel: CGSize, previous: Seats) -> Self {
        var result = layout
        if previous.panel == panel, !previous.drawn.isEmpty {
            var kept: [Item] = [], added: [Item] = []
            for item in result.items {
                if var old = previous.drawn[item.id] {
                    old.node.parent = item.node.parent
                    kept.append(old)
                } else { added.append(item) }
            }
            for var item in added {
                if kept.contains(where: { $0.node.frame.insetBy(dx: -2, dy: -2).intersects(item.node.frame) }) {
                    var free: CGRect?
                    search: for y in stride(from: CGFloat(8), through: result.size.height - 28, by: 4) {
                        for x in stride(from: CGFloat(8), through: result.size.width - 84, by: 4) {
                            let box = CGRect(x: x, y: y, width: 76, height: 28)
                            if !kept.contains(where: { $0.node.frame.insetBy(dx: -2, dy: -2).intersects(box) }) { free = box; break search }
                        }
                    }
                    if let free {
                        item.node.frame = free; item.words = free; item.style = .compact; item.above = false
                        item.node.centre = CGPoint(x: free.midX, y: free.minY); item.node.radius = 0
                    }
                }
                kept.append(item)
            }
            result.items = kept
            result.geometry.nodes = kept.map(\.node)
        }
        let byID = Dictionary(uniqueKeysWithValues: result.items.map { ($0.id, $0) })
        routeLock.lock(); let saved = finishedRoutes.first { $0.items == result.items }?.edges; routeLock.unlock()
        if let saved {
            result.geometry.edges = saved
            result.seats.drawn = byID; result.seats.panel = panel
            return result
        }
        let barriers = result.items.map { (id: $0.id, words: $0.words.isEmpty ? CGRect.null : $0.words.insetBy(dx: 0.5, dy: 0.5), body: $0.node.frame.insetBy(dx: 0.5, dy: 0.5)) }
        for index in result.geometry.edges.indices {
            let edge = result.geometry.edges[index]
            guard let source = byID[edge.from], let target = byID[edge.to] else { continue }
            let points = MapLayoutPath.points(edge.path, 80)
            let end = points.last ?? .zero
            let misses = abs(hypot(end.x - target.node.centre.x, end.y - target.node.centre.y) - target.node.radius) > 1
                || !source.node.frame.insetBy(dx: -9, dy: -9).contains(points.first ?? .zero)
            let reach = edge.path.boundingBoxOfPath
            let crosses = barriers.contains { item in
                let body = item.id != edge.from && item.id != edge.to ? item.body : CGRect.null
                guard item.words.intersects(reach) || body.intersects(reach) else { return false }
                return points.contains { item.words.contains($0) || body.contains($0) }
            }
            if misses || crosses {
                let a = CGPoint(x: source.node.frame.midX, y: source.node.frame.minY)
                let b = CGPoint(x: target.node.centre.x, y: target.node.centre.y + (target.above ? target.node.radius : -target.node.radius))
                let obstacles = result.items.compactMap { item -> CGRect? in
                    if item.id == edge.from || item.id == edge.to { return item.words.isEmpty ? nil : item.words.insetBy(dx: 0.5, dy: 0.5) }
                    return item.node.frame.insetBy(dx: 0.5, dy: 0.5)
                }
                if let path = route(a, b, obstacles: obstacles) { result.geometry.edges[index].path = path }
            }
        }
        result.seats.drawn = byID; result.seats.panel = panel
        routeLock.lock()
        if finishedRoutes.count >= 8 { finishedRoutes.removeFirst() }
        finishedRoutes.append((result.items, result.geometry.edges))
        routeLock.unlock()
        return result
    }

    private static let routeLock = NSLock()
    private static var finishedRoutes: [(items: [Item], edges: [MapGeometry.Edge])] = []
    private static var savedRoutes: [[CGFloat]: CGPath] = [:]
    private static var savedRouteOrder: [[CGFloat]] = []

    /// An orthogonal visibility grid routes only links whose old path touches a label.
    private static func route(_ a: CGPoint, _ b: CGPoint, obstacles: [CGRect]) -> CGPath? {
        let key = [a.x, a.y, b.x, b.y] + obstacles.flatMap { [$0.minX, $0.minY, $0.width, $0.height] }
        routeLock.lock(); let saved = savedRoutes[key]; routeLock.unlock()
        if let saved { return saved }
        let xs = Set([a.x, b.x] + obstacles.flatMap { [$0.minX - 2, $0.maxX + 2] }).sorted()
        let ys = Set([a.y, b.y] + obstacles.flatMap { [$0.minY - 2, $0.maxY + 2] }).sorted()
        let width = xs.count, height = ys.count
        func point(_ index: Int) -> CGPoint { CGPoint(x: xs[index % width], y: ys[index / width]) }
        func clear(_ a: CGPoint, _ b: CGPoint) -> Bool {
            !obstacles.contains { box in
                if a.x == b.x { return a.x > box.minX && a.x < box.maxX && max(a.y, b.y) > box.minY && min(a.y, b.y) < box.maxY }
                return a.y > box.minY && a.y < box.maxY && max(a.x, b.x) > box.minX && min(a.x, b.x) < box.maxX
            }
        }
        guard let ax = xs.firstIndex(of: a.x), let ay = ys.firstIndex(of: a.y), let bx = xs.firstIndex(of: b.x), let by = ys.firstIndex(of: b.y) else { return nil }
        let start = ay * width + ax, goal = by * width + bx
        var queue = [start], cursor = 0, previous = [start: start]
        while cursor < queue.count {
            let here = queue[cursor]; cursor += 1
            if here == goal { break }
            let x = here % width, y = here / width
            let neighbours = [x > 0 ? here - 1 : nil, x + 1 < width ? here + 1 : nil, y > 0 ? here - width : nil, y + 1 < height ? here + width : nil].compactMap { $0 }
            for next in neighbours where previous[next] == nil && clear(point(here), point(next)) {
                previous[next] = here; queue.append(next)
            }
        }
        guard previous[goal] != nil else { return nil }
        var points: [CGPoint] = [], at = goal
        while at != start { points.append(point(at)); at = previous[at]! }
        points.append(a)
        let path = CGMutablePath(); path.move(to: a)
        for point in points.reversed().dropFirst() { path.addLine(to: point) }
        if points.count == 1 { path.addLine(to: a) }
        routeLock.lock()
        if savedRoutes[key] == nil {
            if savedRouteOrder.count >= 128 { savedRoutes.removeValue(forKey: savedRouteOrder.removeFirst()) }
            savedRoutes[key] = path; savedRouteOrder.append(key)
        }
        routeLock.unlock()
        return path
    }

    /// Two text lines in the available bands when a deep fan would needlessly scroll.
    /// Connectors use the gaps between rows and the outside margin, retaining every parent.
    private static func compact(jobs: [Job], size: CGSize) -> Self? {
        let columns = max(1, Int((size.width - 16) / 76))
        let available = (size.height - pulsarHeight) / 2
        var rows = max(0, Int((available - 8) / 34))
        var entries: [(String, String, MapGeometry.Node.Kind)] = []
        func walk(_ id: String, parent: String, job: Job) {
            entries.append((id, parent, .agent))
            for child in job.nested[id] ?? [] { walk(child, parent: id, job: job) }
        }
        for job in jobs {
            if !job.headless { entries.append((job.id, MapGeometry.pulsarID, .job)) }
            for id in job.agents { walk(id, parent: job.headless ? MapGeometry.pulsarID : job.id, job: job) }
        }
        rows = max(rows, (entries.count + columns * 2 - 1) / (columns * 2))
        guard rows > 0 else { return nil }
        let height = max(size.height, pulsarHeight + 2 * (CGFloat(rows) * 34 + 8))
        let band = (height - pulsarHeight) / 2
        var result = Self()
        result.geometry.size = CGSize(width: size.width, height: height); result.bare = true
        let hub = CGRect(x: size.width / 2 - 70, y: band, width: 140, height: pulsarHeight)
        let core = MapGeometry.Node(id: MapGeometry.pulsarID, kind: .pulsar, centre: CGPoint(x: hub.midX, y: hub.minY + hubDrop), radius: pulsarRadius, frame: hub)
        result.items = [Item(node: core, style: .pulsar, words: .zero, place: "pulsar")]
        let width = (size.width - 16) / CGFloat(columns)
        for (index, entry) in entries.enumerated() {
            let row = index / columns, column = index % columns
            let y = row < rows ? 6 + CGFloat(row) * 34 : band + pulsarHeight + 6 + CGFloat(row - rows) * 34
            let frame = CGRect(x: 8 + CGFloat(column) * width, y: y, width: width - 8, height: 28)
            let node = MapGeometry.Node(id: entry.0, parent: entry.1, kind: entry.2, centre: CGPoint(x: frame.midX, y: frame.minY), radius: 0, frame: frame)
            result.items.append(Item(node: node, style: .compact, words: frame, place: "compact/\(index)"))
        }
        result.geometry.nodes = result.items.map(\.node)
        let frames = Dictionary(uniqueKeysWithValues: result.items.map { ($0.id, $0.node.frame) })
        for entry in entries {
            guard let source = frames[entry.1], let target = frames[entry.0] else { continue }
            let a = CGPoint(x: source.midX, y: source.minY), b = CGPoint(x: target.midX, y: target.minY)
            let path = CGMutablePath(); path.move(to: a)
            for point in [CGPoint(x: a.x, y: a.y - 3), CGPoint(x: 2, y: a.y - 3), CGPoint(x: 2, y: b.y - 3), CGPoint(x: b.x, y: b.y - 3), b] { path.addLine(to: point) }
            result.geometry.edges.append(.init(id: MapGeometry.edgeID(entry.1, entry.0), from: entry.1, to: entry.0, path: path))
        }
        return result
    }

    /// Everyone drawn but Pulsar, in words. Nil when he is alone.
    static func count(_ jobs: [Job]) -> String? {
        let parts = [(jobs.reduce(0) { $0 + $1.total }, "agent"), (jobs.filter { !$0.headless }.count, "session")].filter { $0.0 > 0 }
        return parts.isEmpty ? nil : parts.map { plural($0.0, $0.1) }.joined(separator: ", ")
    }

    // MARK: -

    private struct Builder {
        let jobs: [Job], panel: CGSize
        var out = StackedMapLayout(), seats: Seats
        let grow: CGFloat, extra: Int
        /// Somebody has no seat yet: a job's agent, or one of Pulsar's own.
        var short = false, ownShort = false
        var missed: CGFloat = 0
        final class Memo {
            var seats: [[Int]: ([CGFloat], [Int])] = [:]
            var rows: [[CGFloat]: [CGFloat]] = [:]
            var fields: [[Int]: Field] = [:]
            var sizes: [String: (total: Int, tall: Int)] = [:]
        }
        /// How many a job's agents are, and how many layers of them.
        func extent(_ job: Job) -> (total: Int, tall: Int) {
            if let hit = memo.sizes[job.id] { return hit }
            func tall(_ id: String) -> Int { (job.nested[id] ?? []).reduce(0) { max($0, 1 + tall($1)) } }
            let found = (job.total, job.agents.reduce(0) { max($0, 1 + tall($1)) })
            memo.sizes[job.id] = found
            return found
        }
        let memo = Memo()
        var claimed = Set<Int>(), oldLent: [String: [Int]] = [:]
        var cols = 2, rows = 1, seatWidth: CGFloat = 84, layers = 0
        /// Column edges and dots, by side: above, then below.
        var cells: [[ClosedRange<CGFloat>]] = [], dots: [[CGFloat]] = []
        var depth: CGFloat = 0, spare: CGFloat = 0
        var top: CGFloat = 0, bottom: CGFloat = 0, midX: CGFloat = 0
        var bare: Bool { out.bare }
        /// Faces and words no line may touch, with the nodes they belong to.
        var walls: [(String, CGRect)] = []
        var branches: [(from: String, to: String, spot: Spot, x: CGFloat, v: CGFloat, r: CGFloat, safe: CGPath)] = []

        init(jobs: [Job], size: CGSize, seats: Seats, grow: CGFloat, extra: Int) { self.jobs = jobs; panel = size; self.seats = seats; self.grow = grow; self.extra = extra }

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
            rows = ((seats.jobs.values.max() ?? 0) / ring.count) + 1 + extra
            out.rows = rows
            let side = (panel.height - StackedMapLayout.pulsarHeight) / 2
            out.bare = side / CGFloat(rows) < StackedMapLayout.named
            let least = bare ? StackedMapLayout.tight : StackedMapLayout.named
            depth = min(max(least, side / CGFloat(rows)), bare ? 130 : StackedMapLayout.named + 180) + grow
            spare = depth - least
            // Room for small faces hanging from whoever started them: none, one layer or two.
            layers = bare ? 0 : spare >= 130 ? 2 : spare >= 70 ? 1 : 0
            let height = max(panel.height, StackedMapLayout.pulsarHeight + 2 * CGFloat(rows) * depth)
            out.geometry.size = CGSize(width: panel.width, height: height)
            top = (height - StackedMapLayout.pulsarHeight) / 2; bottom = top + StackedMapLayout.pulsarHeight
            add(MapGeometry.pulsarID, nil, .pulsar, style: .pulsar, centre: CGPoint(x: midX, y: top + StackedMapLayout.hubDrop), radius: StackedMapLayout.pulsarRadius,
                frame: CGRect(x: midX - 70, y: top, width: 140, height: StackedMapLayout.pulsarHeight),
                words: CGRect(x: midX - 70, y: top + 82, width: 140, height: 38), place: "pulsar")
            for job in others { missed = max(missed, missing(job)) }
            if missed > 0 { short = true; return }
            if let own = jobs.first(where: \.headless) { placeOwn(own) }
            if ownShort { return }
            let placed = others.sorted { seats.jobs[$0.id]! < seats.jobs[$1.id]! }
            lend(placed)
            for job in placed { place(job) }
            if short { return }
            seats.lent = seats.lent.filter { !$0.value.isEmpty }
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
        /// Every seat along a job's side, nearest its dot first. A seat's number is its place in
        /// this list, whoever happens to be next door.
        func row(_ slot: Int, _ pitch: CGFloat? = nil) -> [CGFloat] {
            let at = cell(slot), own = bounds(at.above, at.col), dot = dots[at.above ? 0 : 1][at.col], s = pitch ?? seatWidth, key = [CGFloat(slot), s]
            if let hit = memo.rows[key] { return hit }
            let count = CGFloat(Int((own.upperBound - own.lowerBound + 0.01) / s))
            var x = min(max(dot - count * s / 2, own.lowerBound), own.upperBound - count * s) + s / 2
            while x - s * 1.5 >= StackedMapLayout.margin - 0.01 { x -= s }
            var all: [CGFloat] = []
            while x + s / 2 <= panel.width - StackedMapLayout.margin + 0.01 { all.append(x); x += s }
            // Already in order: walk out from the dot.
            var right = all.firstIndex { $0 >= dot } ?? all.count, left = right - 1
            var near: [CGFloat] = []
            while left >= 0 || right < all.count {
                let l = left >= 0 ? (dot - all[left]).rounded() : .infinity, r = right < all.count ? (all[right] - dot).rounded() : .infinity
                if l <= r { near.append(all[left]); left -= 1 } else { near.append(all[right]); right += 1 }
            }
            memo.rows[key] = near
            return near
        }
        /// Cells a seat stands in.
        func under(_ x: CGFloat, _ slot: Int, _ pitch: CGFloat? = nil) -> [Int] {
            let at = cell(slot), s = pitch ?? seatWidth
            return (0..<cols).filter { let c = bounds(at.above, $0); return c.lowerBound < x + s / 2 - 0.5 && c.upperBound > x - s / 2 + 0.5 }
                .map { self.slot(row: at.row, above: at.above, col: $0) }
        }
        /// Open seats, walking out from the dot and stopping each way at the first closed cell.
        func open(_ slot: Int, _ places: [CGFloat], _ pitch: CGFloat? = nil, allowed: (Int) -> Bool) -> [Int] {
            let at = cell(slot), dot = dots[at.above ? 0 : 1][at.col]
            var shut: Set<Bool> = [], result: [Int] = []
            for (i, x) in places.enumerated() where !shut.contains(x < dot) {
                if under(x, slot, pitch).allSatisfy({ $0 == slot || allowed($0) }) { result.append(i) } else { shut.insert(x < dot) }
            }
            return result
        }
        /// A job with more agents than its own cell seats borrows the empty cells next to it.
        /// A loan stands while anyone sits in it, so one agent leaving moves no other.
        mutating func lend(_ placed: [Job]) {
            let used = Set(seats.jobs.values).union(claimed), old = seats.lent
            var gone = Set<Int>()
            oldLent = old
            seats.lent = [:]
            guard !bare, rows == 1 else { return }
            for job in placed {
                let slot = seats.jobs[job.id]!, places = row(slot), mine = Set(old[job.id] ?? [])
                let sat = Set(job.agents.compactMap { seats.agents[job.id]?[$0] }.filter { $0 < 1000 })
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
            placeAgents(job, spot)
        }
        // MARK: Agents

        /// A row of seats, its ends nearer Pulsar than its middle. A thread may pass at its lanes.
        struct Row { var step: Int; var xs: [CGFloat]; var lanes: [CGFloat]; var top: CGFloat; var bottom: CGFloat; var v: (CGFloat) -> CGFloat; var width: CGFloat; var open: [Int] }
        /// Rows one behind the other, and where threads enter them. Kids start at `split`.
        struct Field {
            enum Entry { case job(Spot), wing(CGFloat), cell(Int) }
            var key: Int, group: Int, above: Bool, rows: [Row], split: Int?, entry: Entry, place: String
        }
        struct At: Hashable { var field: Int; var row: Int; var seat: Int }

        func pitch(_ step: Int) -> CGFloat {
            let at = StackedMapLayout.steps[step]
            return at.pitch > 0 ? at.pitch : step == 0 ? seatWidth : min(seatWidth, 76)
        }
        /// How far a row of cells reaches from Pulsar's block.
        func limit(_ row: Int) -> CGFloat { (row == rows - 1 ? max(CGFloat(rows) * depth, (out.geometry.size.height - StackedMapLayout.pulsarHeight) / 2) : CGFloat(row + 1) * depth) - 4 }
        static func lanes(_ xs: [CGFloat], _ pitch: CGFloat) -> [CGFloat] {
            let sorted = xs.sorted()
            return sorted.count < 2 ? sorted.flatMap { [$0 - pitch / 2, $0 + pitch / 2] } : zip(sorted, sorted.dropFirst()).map { ($0 + $1) / 2 }
        }
        /// Rows of `x`, after `split` of them rows of `y`, from `start` as far as `end`.
        func fill(_ rows: inout [Row], x: Int, y: Int, split: Int?, start: CGFloat, end: CGFloat, middle: CGFloat, sag: CGFloat, seats: (Int) -> (xs: [CGFloat], open: [Int])) {
            while true {
                let index = split.map { rows.count >= $0 ? y : x } ?? x, step = StackedMapLayout.steps[index], p = pitch(index), bend = min(step.sag, sag)
                let top = rows.last.map { $0.bottom + max(step.gutter, StackedMapLayout.steps[$0.step].gutter) } ?? start
                guard top + step.height + bend <= end + 0.01 else { return }
                let (xs, open) = seats(index), lean = p * 0.1
                guard !open.isEmpty else { return }
                let reach = max(p, open.map { abs(xs[$0] - middle) + lean }.max() ?? p)
                rows.append(Row(step: index, xs: xs, lanes: Self.lanes(open.map { xs[$0] }, p), top: top, bottom: top + step.height + bend,
                                v: { let d = min(1, abs($0 - middle + lean) / reach); return top + bend * (1 - d * d) }, width: p - step.gap, open: open))
            }
        }
        /// A seat's number never depends on who sits elsewhere, so it can be remembered.
        static func code(_ field: Field, _ row: Int, _ seat: Int) -> Int { field.key * 1_000_000 + field.rows[row].step * 100_000 + row * 1000 + seat }

        /// Roots in the open seats nearest first, each with its own agents in later rows near it.
        /// Whoever is already sitting stays. Nil when somebody is left standing.
        func assign(_ job: Job, _ fields: [Field], remember: Bool) -> [String: At]? {
            let need = extent(job)
            guard fields.contains(where: { $0.rows.count >= need.tall }), fields.reduce(0, { $0 + $1.rows.reduce(0) { $0 + $1.open.count } }) >= need.total else { return nil }
            var order: [At] = []
            for group in Set(fields.map(\.group)).sorted() {
                let mine = fields.indices.filter { fields[$0].group == group }
                for r in 0..<(mine.map { min(fields[$0].rows.count, fields[$0].split ?? Int.max) }.max() ?? 0) {
                    let here = mine.filter { r < fields[$0].rows.count }
                    for rank in 0..<(here.map { fields[$0].rows[r].open.count }.max() ?? 0) {
                        for f in here where rank < fields[f].rows[r].open.count { order.append(At(field: f, row: r, seat: fields[f].rows[r].open[rank])) }
                    }
                }
            }
            guard order.count >= job.agents.count else { return nil }
            var known: [Int: At] = [:]
            let old = remember ? seats.agents[job.id] ?? [:] : [:]
            if !old.isEmpty {
                for (f, field) in fields.enumerated() { for (r, row) in field.rows.enumerated() { for seat in row.open { known[Self.code(field, r, seat)] = At(field: f, row: r, seat: seat) } } }
            }
            var taken = Set<At>(), at: [String: At] = [:]
            if !known.isEmpty {
                for id in job.agents { if let c = old[id], let seat = known[c], seat.row < fields[seat.field].split ?? Int.max, taken.insert(seat).inserted { at[id] = seat } }
            }
            func tall(_ id: String) -> Int { (job.nested[id] ?? []).reduce(0) { max($0, 1 + tall($1)) } }
            /// Everyone under `id`, each in the nearest seat of the first later row with one.
            func settle(_ id: String) -> Bool {
                guard let kids = job.nested[id], !kids.isEmpty, let seat = at[id] else { return true }
                let field = fields[seat.field], x = field.rows[seat.row].xs[seat.seat], first = max(seat.row + 1, field.split ?? 0)
                if !known.isEmpty { for kid in kids { if let c = old[kid], let k = known[c], k.field == seat.field, k.row >= first, taken.insert(k).inserted { at[kid] = k } } }
                for kid in kids {
                    var found = at[kid]
                    if found == nil { for r in first..<max(first, field.rows.count - tall(kid)) {
                        var best = CGFloat.infinity
                        for s in field.rows[r].open {
                            let d = abs(field.rows[r].xs[s] - x), here = At(field: seat.field, row: r, seat: s)
                            if d < best - 0.01, !taken.contains(here) { best = d; found = here }
                        }
                        if found != nil { break }
                    } }
                    guard let found else { return false }
                    at[kid] = found; taken.insert(found)
                    if !settle(kid) { return false }
                }
                return true
            }
            for id in job.agents where at[id] != nil { guard settle(id) else { return nil } }
            var waiting = job.agents.filter { at[$0] == nil }
            if !job.nested.isEmpty {
                let heights = Dictionary(uniqueKeysWithValues: waiting.map { ($0, tall($0)) })
                waiting = waiting.enumerated().sorted { (-heights[$0.element]!, $0.offset) < (-heights[$1.element]!, $1.offset) }.map(\.element)
            }
            for id in waiting {
                // A family that does not fit under this seat may fit in another field, or row.
                var failed = Set<[Int]>(), seated = false
                for seat in order where !taken.contains(seat) && !failed.contains([seat.field, seat.row]) {
                    let before = (taken, at)
                    at[id] = seat; taken.insert(seat)
                    if settle(id) { seated = true; break }
                    (taken, at) = before; failed.insert([seat.field, seat.row])
                }
                guard seated else { return nil }
            }
            return at
        }
        func seated(_ job: Job, _ fields: [Field]) -> [String: At]? {
            assign(job, fields, remember: true) ?? (seats.agents[job.id]?.isEmpty == false ? assign(job, fields, remember: false) : nil)
        }
        typealias Plan = (rank: Int, fields: [Field], at: [String: At])
        /// The roomiest way everyone fits. What agents started themselves may be drawn smaller than they
        /// are, but nobody loses a name so that another may keep a task.
        func plan(_ job: Job, _ fields: (_ x: Int, _ y: Int, _ split: Int?) -> [Field]?) -> Plan? {
            let tall = extent(job).tall
            for low in StackedMapLayout.steps.indices {
                // Nothing larger fits where this does not.
                guard let same = fields(low, low, nil), let plain = seated(job, same) else { continue }
                if tall > 1 { for high in 0..<low { for split in 1...3 {
                    if let mixed = fields(high, low, split), let at = seated(job, mixed) { return (low * 10 + high, mixed, at) }
                } } }
                return (low * 10 + low, same, plain)
            }
            return nil
        }

        func seats(_ slot: Int, _ step: Int, _ loans: Set<Int>) -> ([CGFloat], [Int]) {
            let key = [slot, step] + loans.sorted()
            if let hit = memo.seats[key] { return hit }
            let p = pitch(step), xs = row(slot, p), found = (xs, open(slot, xs, p) { loans.contains($0) })
            memo.seats[key] = found
            return found
        }
        /// Rows of one step a job has room for, at most; nothing is tried that cannot fit.
        func most(_ spot: Spot, _ step: Int) -> Int {
            let at = StackedMapLayout.steps[step]
            return max(0, Int((limit(cell(spot.slot).row) - spot.v - 21 + at.gutter + 0.02) / (at.height + at.gutter)))
        }
        /// A job's own rows, over its cell and those lent to it.
        func field(_ job: Job, _ spot: Spot, _ loans: Set<Int>, _ x: Int, _ y: Int, _ split: Int?) -> Field {
            let slot = spot.slot, at = cell(slot), dot = spot.centre.x, s = seatWidth
            var made: [Row] = []
            if x == 0, !bare {
                // Around the dot: the seat straight beyond it furthest out, the ends drawn back level
                // with it, all at about the same distance. Never nearer than its own words allow.
                let face = StackedMapLayout.face, start = spot.v - CGFloat(at.row) * depth
                let inset = (face - StackedMapLayout.steps[0].face) / 2
                let near = 15 + 9 + face / 2 + inset + min(18, spare * 0.1)
                let far = max(near + 18, min(near + s * 1.05, depth - start - (StackedMapLayout.agentHeight - face / 2) - 4 - CGFloat(layers) * 28 + (layers > 0 ? inset : 0)))
                let lean: CGFloat = [0.12, -0.14, 0.1, -0.1][slot % 4] * s, centre = spot.v
                func v(_ x: CGFloat) -> CGFloat {
                    let d = abs(x - dot + lean) / (1.5 * s), end = min(1, d)
                    // Beyond the arc's ends, still a little nearer each step, so a line passes over.
                    return centre + far - (far - near) * end * end - (d > 1 ? min(6, (d - 1) * 4) : 0) - face / 2
                }
                let (xs, open) = seats(slot, 0, loans)
                made.append(Row(step: 0, xs: xs, lanes: Self.lanes(open.map { xs[$0] }, s), top: open.map { v(xs[$0]) }.min() ?? centre + near,
                                bottom: centre + far - face / 2 + StackedMapLayout.agentHeight, v: v, width: s - 3, open: open))
            }
            fill(&made, x: x, y: y, split: split, start: spot.v + (x < 3 ? 23 + min(10, spare * 0.1) : 21), end: limit(at.row), middle: dot, sag: spare * 0.15) { seats(slot, $0, loans) }
            return Field(key: 0, group: 0, above: at.above, rows: made, split: split, entry: .job(spot), place: "\(slot)")
        }
        /// Seats in a row over a job's cell and those lent to it, at most.
        func across(_ slot: Int, _ step: Int, _ loans: Set<Int>) -> Int {
            let at = cell(slot), cols = loans.union([slot]).map { cell($0).col }, low = bounds(at.above, cols.min()!).lowerBound, high = bounds(at.above, cols.max()!).upperBound
            return Int((high - low + 0.01) / pitch(step)) + 1
        }
        /// What a job lacks even at its smallest, with every empty cell beside it.
        func missing(_ job: Job) -> CGFloat {
            let slot = seats.jobs[job.id]!, at = cell(slot), spot = spot(slot), last = StackedMapLayout.steps.count - 1, step = StackedMapLayout.steps[last], need = extent(job), used = Set(seats.jobs.values)
            if need.tall <= most(spot, last), need.total <= most(spot, last) * (across(slot, last, []) - 1) { return 0 }
            let loans = at.row < rows - 1 ? [] : Set((0..<cols).map { self.slot(row: at.row, above: at.above, col: $0) }).subtracting(used)
            let wide = max(1, seats(slot, last, loans).1.count), wanted = max(need.tall, (need.total + wide - 1) / wide)
            return wanted <= most(spot, last) ? 0 : max(1, (CGFloat(wanted) * (step.height + step.gutter) - step.gutter - (limit(at.row) - spot.v - 21)) * 1.5)
        }
        mutating func placeAgents(_ job: Job, _ spot: Spot) {
            guard !job.agents.isEmpty else { return }
            let slot = spot.slot, at = cell(slot), shut = Set(seats.jobs.values).union(claimed), others = Set(seats.lent.filter { $0.key != job.id }.flatMap(\.value))
            func free(_ c: Int) -> Bool { c != slot && !shut.contains(c) && !others.contains(c) }
            var loans = Set(seats.lent[job.id] ?? [])
            // Only the outermost row lends: threads to further rows run between the inner cells.
            let lends = at.row == rows - 1
            if lends, let old = oldLent[job.id] {
                for code in (seats.agents[job.id] ?? [:]).values where code < 1_000_000 {
                    let p = pitch(code / 100_000 % 10), xs = row(slot, p)
                    if code % 1000 < xs.count { loans.formUnion(under(xs[code % 1000], slot, p).filter { old.contains($0) && free($0) }) }
                }
            }
            let need = extent(job)
            func fits(_ step: Int, _ loans: Set<Int>) -> Bool { let rows = most(spot, step) + (step == 0 ? 1 : 0); return need.tall <= rows && need.total <= rows * across(slot, step, loans) }
            func make(_ loans: Set<Int>) -> Plan? { plan(job) { x, y, split in 
                guard fits(y, loans) else { return nil }
                // As many rows of the larger as those it started need, and no more.
                if let split { let wide = max(1, seats(slot, x, loans).1.count); guard split == (job.agents.count + wide - 1) / wide, split <= most(spot, x) + 1 else { return nil } }
                let f = field(job, spot, loans, x, y, split); return f.rows.isEmpty ? nil : [f]
            } }
            var best = make(loans)
            while lends, (best?.rank ?? .max) > 0 {
                // The next empty cell along, whichever side is nearer.
                let mine = loans.union([slot]).map { cell($0).col }, next = [mine.min()! - 1, mine.max()! + 1].filter { $0 >= 0 && $0 < cols }
                    .sorted { abs($0 - at.col) < abs($1 - at.col) }.map { self.slot(row: at.row, above: at.above, col: $0) }.first(where: free)
                guard let next else { break }
                loans.insert(next)
                if let wider = make(loans), wider.rank < (best?.rank ?? .max) { best = wider; seats.lent[job.id] = loans.sorted() }
            }
            guard let best else { short = true; return }
            put(job, best)
        }

        /// Either side of Pulsar, so no line to a job has to pass them; then around him, in cells no
        /// job needs.
        mutating func placeOwn(_ job: Job) {
            let used = Set(seats.jobs.values)
            let free = (0..<(rows * ring.count)).filter { !used.contains($0) }.sorted { a, b in
                func inner(_ slot: Int) -> Int { let c = cell(slot).col; return cols == 2 || c == 1 || c == 2 ? 0 : 1 }
                // Jobs take the first cells, so these are the last; above first, across from the first job.
                func late(_ slot: Int) -> Int { slot % ring.count < 2 ? 1 : 0 }
                return (cell(a).row, inner(a), late(a), cell(a).above ? 0 : 1, a) < (cell(b).row, inner(b), late(b), cell(b).above ? 0 : 1, b)
            }
            let sat = (seats.agents[job.id] ?? [:]).values, (need, tall) = extent(job)
            var rooms: [Int: Int] = [:], deep: [Int: Int] = [:]
            /// Seats there would be if everyone were drawn this way.
            func room(_ step: Int) -> Int {
                if let hit = rooms[step] { return hit }
                let found = (free.map { around($0, 1, step, step, nil) } + [wing(1, step, step, nil), wing(-1, step, step, nil)]).reduce((0, 0)) { all, field in (all.0 + field.rows.reduce(0) { $0 + $1.open.count }, max(all.1, field.rows.count)) }
                rooms[step] = found.0; deep[step] = found.1
                return found.0
            }
            let best = plan(job) { x, y, split in
                guard room(y) >= need, tall <= deep[y, default: 0], split.map({ $0 < 3 }) ?? true else { return nil }
                // A cell somebody sits in stays until they have gone.
                let held = Set(sat.filter { $0 >= 3_000_000 && [x, y].contains($0 / 100_000 % 10) }.map { $0 / 1_000_000 - 3 })
                let cells = free.filter(held.contains) + free.filter { !held.contains($0) }
                // One row in each of a few cells before a second row in one, while nobody sits in a second.
                for single in job.nested.isEmpty && x == y && !sat.contains(where: { $0 >= 3_000_000 && $0 / 1000 % 100 > 0 }) ? [true, false] : [false] {
                    var fields = [wing(1, x, y, split), wing(-1, x, y, split)].filter { !$0.rows.isEmpty }
                    for count in 0...cells.count {
                        if count > 0 {
                            var next = around(cells[count - 1], count, x, y, split)
                            if single { next.rows = Array(next.rows.prefix(1)) }
                            fields.append(next)
                        }
                        if count >= held.count, fields.reduce(0, { $0 + $1.rows.reduce(0) { $0 + $1.open.count } }) >= need, seated(job, fields) != nil { return fields }
                    }
                }
                return nil
            }
            guard let best else { ownShort = true; return }
            claimed = Set(best.at.values.compactMap { if case .cell(let slot) = best.fields[$0.field].entry { return slot } else { return nil } })
            put(job, best)
        }
        func wing(_ way: CGFloat, _ x: Int, _ y: Int, _ split: Int?) -> Field {
            let room = min(230, midX - 76 - StackedMapLayout.margin), tall = StackedMapLayout.pulsarHeight
            var made: [Row] = []
            func seats(_ step: Int) -> ([CGFloat], [Int]) {
                let count = step == 0 ? (room >= 168 ? 2 : 1) : max(1, Int(room / pitch(step))), each = step == 0 ? room / CGFloat(count) : min(pitch(step), room)
                return ((0..<count).map { midX + way * (76 + (CGFloat($0) + 0.5) * each) }, Array(0..<count))
            }
            if x == 0 {
                let (xs, open) = seats(0), each = room / CGFloat(open.count)
                made.append(Row(step: 0, xs: xs, lanes: Self.lanes(xs, each), top: 30 - tall, bottom: 38 - tall + StackedMapLayout.agentHeight,
                                v: { [midX] in (abs($0 - midX) > 76 + each ? 38 : 30) - tall }, width: each - 6, open: open))
            }
            fill(&made, x: x, y: y, split: split, start: 26 - tall, end: -2, middle: midX, sag: 0, seats: seats)
            return Field(key: way > 0 ? 1 : 2, group: 0, above: false, rows: made, split: split, entry: .wing(way), place: way > 0 ? "right" : "left")
        }
        func around(_ slot: Int, _ group: Int, _ x: Int, _ y: Int, _ split: Int?) -> Field {
            let key = [slot, x, y, split ?? 0]
            if var hit = memo.fields[key] { hit.group = group; return hit }
            let at = cell(slot), own = bounds(at.above, at.col), leftward = (own.lowerBound + own.upperBound) / 2 < midX
            var made: [Row] = []
            let start = CGFloat(at.row) * depth + 14 + min(20, spare * 0.1)
            fill(&made, x: x, y: y, split: split, start: start, end: limit(at.row), middle: midX, sag: spare * 0.2) { step in
                let p = pitch(step), wide = own.upperBound - own.lowerBound, count = Int((wide + 0.01) / p)
                // From the side nearer Pulsar.
                let xs = (0..<max(0, count)).map { i in leftward ? own.upperBound - (CGFloat(i) + 0.5) * p : own.lowerBound + (CGFloat(i) + 0.5) * p }
                return (xs, Array(xs.indices))
            }
            let found = Field(key: slot + 3, group: group, above: at.above, rows: made, split: split, entry: .cell(slot), place: "own\(slot)")
            memo.fields[key] = found
            return found
        }

        mutating func put(_ job: Job, _ plan: Plan) {
            var codes: [String: Int] = [:], occupied: [Int: [Int: [CGFloat]]] = [:]
            for (id, at) in plan.at { let row = plan.fields[at.field].rows[at.row]; codes[id] = Self.code(plan.fields[at.field], at.row, at.seat); occupied[at.field, default: [:]][at.row, default: []].append(row.xs[at.seat]) }
            seats.agents[job.id] = codes
            var queue = job.agents.map { ($0, job.id) }
            while !queue.isEmpty {
                let (id, parent) = queue.removeFirst()
                guard let at = plan.at[id] else { continue }
                let field = plan.fields[at.field], row = field.rows[at.row], step = StackedMapLayout.steps[row.step], x = row.xs[at.seat], v = row.v(x), named = step.height > step.face
                let frame = named ? rect(x - row.width / 2, v, row.width, step.height, field.above) : rect(x - step.face / 2, v, step.face, step.face, field.above)
                let words = named ? rect(x - row.width / 2, v + (step.face == 0 ? 0 : step.face + 2), row.width, step.height - (step.face == 0 ? 0 : step.face + 2), field.above) : .zero
                let from = job.headless && parent == job.id ? MapGeometry.pulsarID : parent
                add(id, from, .agent, style: step.style, centre: CGPoint(x: x, y: y(v + step.face / 2, field.above)), radius: step.face / 2, frame: frame, words: words, place: field.place + "/\(codes[id]!)", above: field.above)
                let starter = parent == job.id ? nil : plan.at[parent], path = thread(field, starter, at, occupied[at.field] ?? [:])
                if starter == nil, at.row == 0, step.style != .tiny, case .job(let spot) = field.entry { branches.append((from, id, spot, x, v, step.face / 2, path)) } else { edge(from, id, path) }
                queue += (job.nested[id] ?? []).map { ($0, id) }
            }
        }
        /// Between rows it bends; past a row it runs straight, where nobody sits. So it touches nothing.
        func thread(_ field: Field, _ from: At?, _ to: At, _ occupied: [Int: [CGFloat]]) -> CGPath {
            let goal = field.rows[to.row], x = goal.xs[to.seat], path = CGMutablePath(), hub = CGPoint(x: midX, y: top + StackedMapLayout.hubDrop)
            var at = CGPoint.zero
            func p(_ x: CGFloat, _ v: CGFloat) -> CGPoint { CGPoint(x: x, y: y(v, field.above)) }
            func line(_ x: CGFloat, _ v: CGFloat) { let to = p(x, v); if hypot(to.x - at.x, to.y - at.y) > 0.2 { path.addLine(to: to); at = to } }
            func bend(_ x: CGFloat, _ v: CGFloat) { let to = p(x, v), mid = (at.y + to.y) / 2; path.addCurve(to: to, control1: CGPoint(x: at.x, y: mid), control2: CGPoint(x: to.x, y: mid)); at = to }
            func lane(_ r: Int) -> CGFloat {
                let row = field.rows[r], step = StackedMapLayout.steps[row.step], half = (step.height > step.face ? row.width : step.face) / 2 + 2
                if (occupied[r] ?? []).allSatisfy({ abs($0 - x) >= half }) { return x }
                return row.lanes.min { abs($0 - x) < abs($1 - x) } ?? x
            }
            func target(_ r: Int) -> CGFloat { r == to.row ? x : lane(r) }
            let first = from.map { $0.row + 1 } ?? 0, entry = target(first), entryV = first == to.row ? goal.v(x) : field.rows[first].top
            if let from {
                let row = field.rows[from.row], sx = row.xs[from.seat], bottom = row.v(sx) + StackedMapLayout.steps[row.step].height
                at = p(sx, bottom + 1); path.move(to: at)
                line(sx, row.bottom); bend(entry, field.rows[first].top)
            } else {
                switch field.entry {
                case .job(let spot):
                    at = p(spot.centre.x, spot.v + StackedMapLayout.dot / 2); path.move(to: at)
                    line(spot.centre.x, spot.v + 17); bend(entry, field.rows[0].top)
                case .wing(let way):
                    let far = goal.step == 0 && to.row == 0 && abs(x - midX) > 76 + goal.width, rise = far ? top - 6 : goal.step == 0 && to.row == 0 ? top + 12 : top + 8
                    at = CGPoint(x: hub.x + way * 28, y: hub.y - 16); path.move(to: at)
                    let end = p(entry, entryV)
                    path.addCurve(to: end, control1: CGPoint(x: at.x + way * 24, y: rise), control2: CGPoint(x: goal.step == 0 && to.row == 0 ? entry - way * (far ? 34 : 12) : entry, y: rise)); at = end
                case .cell(let slot):
                    let cell = cell(slot), way: CGFloat = entry < midX ? -1 : 1, sx = midX + way * min(24, abs(entry - midX) * 0.12)
                    at = p(sx, 0); path.move(to: at)
                    if cell.row == 0 {
                        // Under the words of any job it passes.
                        bend(entry, cols == 4 && (cell.col == 0 || cell.col == 3) ? 13 : field.rows[0].top)
                    } else {
                        let side = cells[cell.above ? 0 : 1], middle = (side[cols / 2 - 1].upperBound + side[cols / 2].lowerBound) / 2, channel = CGFloat(cell.row) * depth + 3
                        line(sx, 4); bend(middle, 8); line(middle, channel - 1)
                        line(middle, channel); line(entry, channel)
                    }
                    line(entry, field.rows[0].top)
                }
            }
            for r in first..<max(first, to.row) { line(target(r), field.rows[r].bottom); bend(target(r + 1), field.rows[r + 1].top) }
            line(x, goal.v(x))
            return path
        }

        // MARK: Lines

        /// Job to agent: towards it, or straight out first if its own words or another face are in the way.
        mutating func branch(_ at: (from: String, to: String, spot: Spot, x: CGFloat, v: CGFloat, r: CGFloat, safe: CGPath)) {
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
            edge(at.from, at.to, at.safe)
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
            let fallback = Self.rounded(points)
            if clear(fallback, job.id, job.id) { return edge(MapGeometry.pulsarID, job.id, fallback) }
            // Tall labeled maps can fill the centre lane. The outside margin stays clear.
            for side in [StackedMapLayout.margin / 2, panel.width - StackedMapLayout.margin / 2] {
                let start = y(4, at.above)
                let outside = Self.rounded([a, CGPoint(x: a.x, y: start), CGPoint(x: side, y: start), CGPoint(x: side, y: b.y), b])
                if clear(outside, job.id, job.id) { return edge(MapGeometry.pulsarID, job.id, outside) }
            }
            edge(MapGeometry.pulsarID, job.id, fallback)
        }
        /// Clear of everyone's faces and words but the two ends, and of the job's own words.
        func clear(_ path: CGPath, _ from: String, _ to: String) -> Bool {
            let reach = path.boundingBoxOfPath
            var points: [CGPoint]?
            for (owner, wall) in walls where owner != MapGeometry.pulsarID && owner != to || owner == from {
                guard wall.insetBy(dx: -2, dy: -2).intersects(reach) else { continue }
                var wall = wall
                if owner == from || owner == to {
                    guard let words = out.items.first(where: { $0.id == owner })?.words, !words.isEmpty, wall.contains(CGPoint(x: words.midX, y: words.midY)) else { continue }
                    wall = words
                }
                wall = wall.insetBy(dx: -2, dy: -2)
                guard wall.intersects(reach) else { continue }
                // Most lines pass near nothing: their points are worked out only when one might.
                let along = points ?? Array(MapLayoutPath.points(path, max(40, Int((reach.width + reach.height) / 8))).dropFirst().dropLast())
                points = along
                for point in along where wall.contains(point) { return false }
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
    static func jobs(_ rows: [LiveSession], isSeat: (LiveSession) -> Bool, working: (LiveSession) -> Bool = { _ in true }) -> [Job] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var direct: [String: [String]] = [:], nested: [String: [String: [String]]] = [:], order: [String] = []
        // Whoever is working takes a seat first. Seats already taken are kept.
        let late = Set(rows.filter { $0.isAgent && !working($0) }.map(\.id))
        for row in rows.sorted(by: { (late.contains($0.id) ? 1 : 0, $0.startedAt, $0.id) < (late.contains($1.id) ? 1 : 0, $1.startedAt, $1.id) }) {
            if row.parentId == nil && !row.isAgent { order.append(row.id); continue }
            var parent = row.parentId, seen: Set<String> = [row.id], owner = LiveMapGraph.centreID, loop = false
            while let id = parent, let step = byID[id] {
                if !seen.insert(id).inserted { loop = true; break }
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
