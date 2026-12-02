import SwiftUI

/// The approved concept's narrow arrangement: Pulsar centred, jobs stacked around him, each
/// job's agents as small round faces beneath it. Pure arithmetic over fixed-height cells, so
/// nothing can overlap or leave the width, and a still map has nothing to recompute.
struct StackedMapLayout: Equatable {
    struct Job: Equatable, Sendable {
        var id: String
        var agents: [String]
        /// Running agents each of these started, at any depth: counted on its face, never dropped.
        var nested: [String: Int] = [:]
        /// Agents the Orchestrator started itself hang straight off Pulsar.
        var headless = false
    }
    struct Cell: Equatable { var id: String; var frame: CGRect; var face: CGRect }
    struct Block: Equatable {
        var job: Job
        /// The job's dot and its words.
        var box: CGRect
        var dot: CGRect
        var cells: [Cell]
        /// Collapsed: faces only, then the count in `more`.
        var collapsed: Bool
        var more: CGRect?
        var hidden: Int
        var gutter: CGPath
        var feeders: CGPath
        var frame: CGRect
    }
    var size: CGSize = .zero
    var pulsar: CGRect = .zero
    var blocks: [Block] = []
    /// Faces or boxes plus text: everything that must not touch anything else.
    var solids: [CGRect] {
        var all: [CGRect] = [pulsar]
        for block in blocks {
            if !block.box.isEmpty { all.append(block.box) }
            for cell in block.cells { all.append(cell.frame) }
            if let more = block.more { all.append(more) }
        }
        return all
    }

    static let margin: CGFloat = 12, gap: CGFloat = 22
    static let pulsarHeight: CGFloat = 112, boxHeight: CGFloat = 36, cellHeight: CGFloat = 70, stripHeight: CGFloat = 34, drop: CGFloat = 16, dotSize: CGFloat = 20, bow: CGFloat = 20

    /// One function for every size: jobs fan left and right, above and below Pulsar.
    static func make(jobs: [Job], size: CGSize) -> Self {
        grid(jobs: jobs, size: size, columns: max(2, min(4, Int((size.width - 2 * margin) / columnWidth))))
    }
    static let columnWidth: CGFloat = 330
    /// Few enough agents for the concept's arcs; more keep rows and face stacks.
    static let arcLimit = 7

    /// Wide: up to `columns` jobs side by side, above and below Pulsar. Jobs above put their
    /// agents on the outer side, so a line never has to cross a label to reach its job.
    private static func grid(jobs: [Job], size: CGSize, columns: Int) -> Self {
        let own = jobs.first(where: \.headless), others = jobs.filter { !$0.headless }
        // One row each side needs no lanes and can spread across the whole width.
        let single = others.count <= 2 * columns, across = single ? max(1, (others.count + 1) / 2) : columns
        let lane: CGFloat = single ? 0 : 24, arcs = jobs.reduce(0) { $0 + $1.agents.count } <= arcLimit
        let width = (size.width - 2 * margin) / CGFloat(across), inner = width - lane - 16
        let perRow = max(2, Int(inner / 84))
        var shut = Set(others.filter { $0.agents.count > perRow }.map(\.id))
        func bend(_ job: Job) -> CGFloat { arcs && !shut.contains(job.id) && job.agents.count > 2 ? bow : 0 }
        func height(_ job: Job) -> CGFloat { boxHeight + (job.agents.isEmpty ? 0 : drop + (shut.contains(job.id) ? stripHeight : cellHeight + bend(job))) }
        let belowCount = (others.count + 1) / 2
        // Fill whole rows before starting another: nearest Pulsar first, below then above.
        var below: [[Job]] = [], above: [[Job]] = []
        var queue = others
        if others.count <= 2 * columns {
            if belowCount > 0 { below = [Array(queue.prefix(belowCount))]; queue.removeFirst(belowCount) }
            if !queue.isEmpty { above = [queue] }
        } else {
            var toBelow = true
            while !queue.isEmpty {
                let row = Array(queue.prefix(columns)); queue.removeFirst(row.count)
                if toBelow { below.append(row) } else { above.append(row) }
                toBelow.toggle()
            }
        }
        func rowHeight(_ row: [Job]) -> CGFloat { row.map(height).max() ?? 0 }
        func side(_ rows: [[Job]]) -> CGFloat { rows.reduce(0) { $0 + rowHeight($1) + gap + 14 } }
        if pulsarHeight + side(above) + side(below) > size.height {
            for job in others.filter({ !$0.agents.isEmpty }).sorted(by: { ($0.agents.count, $0.id) > ($1.agents.count, $1.id) }) {
                shut.insert(job.id)
                if pulsarHeight + side(above) + side(below) <= size.height { break }
            }
        }
        let up = side(above), down = side(below), natural = up + pulsarHeight + down
        let centred = 2 * max(up, down) + pulsarHeight <= size.height
        let top = centred ? (size.height - pulsarHeight) / 2 : up + max(0, (size.height - natural) / 2)
        let midX = size.width / 2, hub = CGPoint(x: midX, y: top + 34)
        var result = Self(size: CGSize(width: size.width, height: max(size.height, natural)),
            pulsar: CGRect(x: midX - 70, y: top, width: 140, height: pulsarHeight))
        func cells(_ job: Job, centre: CGFloat, top rowTop: CGFloat, room inner: CGFloat, collapsed: Bool, bow: CGFloat = 0, over: Bool = false, axis: CGFloat = 0) -> ([Cell], CGRect?, Int) {
            if collapsed {
                // Wide: faces centred on the job. Tight: faces and count share the column.
                let tight = inner < 260
                let shown = min(max(1, tight ? min(3, Int((inner - 58) / 34)) : Int((inner / 2 - 64) / 17)), job.agents.count), hidden = job.agents.count - shown
                let left = tight ? axis - CGFloat(shown) * 17 + 2 : centre - CGFloat(shown) * 17 + 2
                let faces = job.agents.prefix(shown).enumerated().map { i, id in
                    CGRect(x: left + CGFloat(i) * 34, y: rowTop + 2, width: 30, height: 30)
                }
                return (zip(job.agents, faces).map { Cell(id: $0, frame: $1, face: $1) },
                        CGRect(x: left + CGFloat(shown) * 34, y: rowTop + 9, width: tight ? 58 : 64, height: 16), hidden)
            }
            let cell = min(120, inner / CGFloat(max(1, job.agents.count))), left = centre - cell * CGFloat(job.agents.count) / 2
            return (job.agents.enumerated().map { i, id in
                // An arc around the job: the middle sits furthest from it.
                let half = CGFloat(max(1, job.agents.count - 1)) / 2, t = (CGFloat(i) - half) / half
                let out = bow * max(0, 1 - t * t), dy = over ? bow - out : out
                let frame = CGRect(x: left + CGFloat(i) * cell, y: rowTop + dy, width: cell, height: cellHeight)
                return Cell(id: id, frame: frame, face: CGRect(x: frame.midX - 16, y: frame.minY, width: 32, height: 32))
            }, nil, 0)
        }
        func place(_ job: Job, column: Int, of count: Int, row: Int, rows: Int, y: CGFloat, tall: CGFloat, over: Bool) {
            // A lone row is centred under Pulsar; stacked rows keep the grid so lanes stay clear.
            let shift = rows == 1 && single ? (CGFloat(across - count) / 2) * width : 0
            let left = margin + shift + CGFloat(column) * width, centre = left + lane + (width - lane) / 2
            let collapsed = shut.contains(job.id) && !job.agents.isEmpty
            let agentHeight = job.agents.isEmpty ? 0 : (collapsed ? stripHeight : cellHeight + bend(job))
            let boxY = over ? y + tall - boxHeight : y
            // The dot on the job's axis with its words beside it; a tight column moves the dot
            // over so the words keep a readable width.
            let right = left + width - 8, words: CGFloat = min(240, max(118, right - centre - dotSize / 2 - 8))
            let tightStrip = collapsed && inner < 260
            let stripFaces: Int = max(1, min(3, job.agents.count, Int((inner - 58) / 34)))
            let stripAxis: CGFloat = left + lane + 8 + CGFloat(stripFaces) * 17
            let dotX: CGFloat = tightStrip ? stripAxis : min(centre, right - words - 8 - dotSize / 2)
            let wide = tightStrip ? right - dotX - dotSize / 2 - 8 : words
            let dot = CGRect(x: dotX - dotSize / 2, y: boxY + (boxHeight - dotSize) / 2, width: dotSize, height: dotSize)
            let box = CGRect(x: dot.minX, y: boxY, width: dotSize + 8 + wide, height: boxHeight)
            let rowTop = over ? boxY - drop - agentHeight : box.maxY + drop
            let (made, more, hidden) = cells(job, centre: centre, top: rowTop, room: inner, collapsed: collapsed, bow: bend(job), over: over, axis: dot.midX)
            let feeders = CGMutablePath()
            if !job.agents.isEmpty {
                // Over a job the line stops under the label, never through it.
                let start = CGPoint(x: dot.midX, y: over ? dot.minY : dot.maxY), meet = over ? rowTop + agentHeight + 2 : rowTop
                if collapsed {
                    // To the middle of the faces, past the words first.
                    let faces = made.isEmpty ? centre : (made[0].face.minX + made[made.count - 1].face.maxX) / 2
                    let turn = CGPoint(x: start.x, y: over ? box.minY : box.maxY), half = (turn.y + meet) / 2
                    feeders.move(to: start); feeders.addLine(to: turn)
                    feeders.addCurve(to: CGPoint(x: faces, y: meet), control1: CGPoint(x: turn.x, y: half), control2: CGPoint(x: faces, y: half))
                }
                else {
                    for cell in made {
                        // Straight down past the words first, then out to the face.
                        let turn = CGPoint(x: start.x, y: over ? box.minY : box.maxY), end = CGPoint(x: cell.face.midX, y: over ? cell.frame.maxY + 2 : cell.face.minY)
                        feeders.move(to: start); feeders.addLine(to: turn)
                        feeders.addCurve(to: end, control1: CGPoint(x: turn.x, y: (turn.y + end.y) / 2), control2: CGPoint(x: end.x, y: (turn.y + end.y) / 2))
                    }
                }
            }
            let path = CGMutablePath(), edgeY = over ? top - 6 : top + pulsarHeight + 2
            if row == 0 {
                let from = CGPoint(x: midX, y: over ? hub.y - 34 : edgeY), to = CGPoint(x: dot.midX, y: over ? dot.maxY : dot.minY)
                let half = (from.y + to.y) / 2
                path.move(to: from); path.addCurve(to: to, control1: CGPoint(x: from.x, y: half), control2: CGPoint(x: to.x, y: half))
            } else {
                // Out along the channel beside Pulsar, down this column's own lane, into the side.
                let x = left + lane / 2, to = CGPoint(x: dot.minX, y: dot.midY), channel = over ? top - gap / 2 - 2 : top + pulsarHeight + gap / 2 - 2
                let way: CGFloat = over ? -1 : 1, bend: CGFloat = x < midX ? 1 : -1
                path.move(to: CGPoint(x: midX, y: over ? hub.y - 34 : edgeY))
                path.addQuadCurve(to: CGPoint(x: midX - bend * 14, y: channel), control: CGPoint(x: midX, y: channel))
                path.addLine(to: CGPoint(x: x + bend * 12, y: channel))
                path.addQuadCurve(to: CGPoint(x: x, y: channel + way * 12), control: CGPoint(x: x, y: channel))
                path.addLine(to: CGPoint(x: x, y: to.y - way * 10))
                path.addQuadCurve(to: CGPoint(x: to.x, y: to.y), control: CGPoint(x: x, y: to.y))
            }
            result.blocks.append(Block(job: job, box: box, dot: dot, cells: made, collapsed: collapsed, more: more, hidden: hidden,
                gutter: path, feeders: feeders, frame: CGRect(x: left, y: y, width: width, height: tall)))
        }
        var y = top
        for (r, row) in above.enumerated() {
            let tall = rowHeight(row); y -= gap + 14 + tall
            for (c, job) in row.enumerated() { place(job, column: c, of: row.count, row: r, rows: above.count, y: y, tall: tall, over: true) }
        }
        y = top + pulsarHeight
        for (r, row) in below.enumerated() {
            y += gap + 14
            for (c, job) in row.enumerated() { place(job, column: c, of: row.count, row: r, rows: below.count, y: y, tall: rowHeight(row), over: false) }
            y += rowHeight(row)
        }
        if let own {
            // Beside him, so no line to a job has to pass them.
            let from = midX + 76, room = size.width - margin - from, named = own.agents.count <= Int(room / 84)
            var made: [Cell] = [], more: CGRect?, hidden = 0
            let collapsed = !named
            if named { made = cells(own, centre: from + room / 2, top: top + 16, room: room, collapsed: false).0 }
            else {
                let shown = min(own.agents.count, max(1, Int((room - 54) / 34)))
                hidden = own.agents.count - shown
                made = own.agents.prefix(shown).enumerated().map { i, id in
                    let face = CGRect(x: from + CGFloat(i) * 34, y: hub.y - 15, width: 30, height: 30)
                    return Cell(id: id, frame: face, face: face)
                }
                more = CGRect(x: from + CGFloat(shown) * 34, y: hub.y - 8, width: 54, height: 16)
            }
            let feeders = CGMutablePath(); feeders.move(to: CGPoint(x: hub.x + 34, y: hub.y)); feeders.addLine(to: CGPoint(x: (made.first?.face.minX ?? hub.x + 60) - 4, y: hub.y))
            result.blocks.append(Block(job: own, box: .zero, dot: .zero, cells: made, collapsed: collapsed, more: more, hidden: hidden,
                gutter: CGMutablePath(), feeders: feeders, frame: CGRect(x: midX + 78, y: top, width: room, height: pulsarHeight)))
        }
        return result
    }

    /// Agents sit under their job; the ones another agent started are counted on that agent.
    static func jobs(_ rows: [LiveSession], isSeat: (LiveSession) -> Bool) -> [Job] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var agents: [String: [String]] = [:], order: [String] = [], own: [String] = [], nested: [String: Int] = [:]
        for row in rows.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
            if isSeat(row) { continue }
            if !row.isAgent { order.append(row.id); continue }
            // The outermost running agent above this one, if another agent started it.
            var top = row, parent = row.parentId, seen: Set<String> = [row.id], owner: String?
            while let id = parent, seen.insert(id).inserted, let step = byID[id] {
                if isSeat(step) { break }
                if !step.isAgent { owner = id; break }
                top = step; parent = step.parentId
            }
            if top.id != row.id { nested[top.id, default: 0] += 1 }
            else if let owner { agents[owner, default: []].append(row.id) } else { own.append(row.id) }
        }
        func counts(_ ids: [String]) -> [String: Int] { Dictionary(uniqueKeysWithValues: ids.compactMap { id in nested[id].map { (id, $0) } }) }
        return (own.isEmpty ? [] : [Job(id: LiveMapGraph.centreID, agents: own, nested: counts(own), headless: true)])
            + order.map { Job(id: $0, agents: agents[$0] ?? [], nested: counts(agents[$0] ?? [])) }
    }
}

struct StackedMapView: View {
    let rows: [LiveSession]
    let byID: [String: LiveSession]
    let portraits: [String: Image]
    let size: CGSize
    let stale: Bool
    let isSeat: (LiveSession) -> Bool
    let ask: (LiveSession) -> Void
    var key: (NSEvent) -> Bool = { _ in false }
    @State private var cache = Cache()
    @State private var selected: String?

    /// Recomputed only when the set of work or the panel's size changes.
    final class Cache {
        private var key: ([StackedMapLayout.Job], CGSize)?
        private var value = StackedMapLayout()
        private(set) var computations = 0
        func layout(_ jobs: [StackedMapLayout.Job], _ size: CGSize) -> StackedMapLayout {
            if let key, key.0 == jobs, key.1 == size { return value }
            key = (jobs, size); computations += 1
            value = .make(jobs: jobs, size: size)
            return value
        }
    }
    var body: some View {
        let layout = cache.layout(StackedMapLayout.jobs(rows, isSeat: isSeat), size)
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    ForEach(layout.blocks, id: \.job.id) { block in
                        if !block.job.headless {
                            Circle().fill(RadialGradient(colors: [tint.opacity(dark ? 0.16 : 0.13), tint.opacity(0.05), tint.opacity(0)], center: .center, startRadius: 0, endRadius: 80))
                                .frame(width: 160, height: 160).offset(x: block.dot.midX - 80, y: block.dot.midY - 80).allowsHitTesting(false)
                        }
                    }
                    Circle().fill(RadialGradient(colors: [warm.opacity(dark ? 0.20 : 0.15), warm.opacity(0.06), warm.opacity(0)], center: .center, startRadius: 0, endRadius: 110))
                        .frame(width: 220, height: 220).offset(x: layout.pulsar.midX - 110, y: layout.pulsar.minY + 32 - 110).allowsHitTesting(false)
                    ForEach(layout.blocks, id: \.job.id) { block in
                        Path(block.gutter).stroke(line, lineWidth: 1.2)
                        Path(block.feeders).stroke(line, lineWidth: 1.1)
                    }
                    pulsar(layout.pulsar).id("pulsar")
                    ForEach(layout.blocks, id: \.job.id) { block in
                        if !block.job.headless, let row = byID[block.job.id] { box(row, block.box) }
                        ForEach(block.cells, id: \.id) { cell in
                            if let row = byID[cell.id] { agent(row, cell, named: !block.collapsed, nested: block.job.nested[cell.id] ?? 0) }
                        }
                        if let more = block.more {
                            Text(plural(block.job.agents.count, "agent"))
                                .font(.system(size: 11, weight: .medium)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                                .frame(width: more.width - 4, height: more.height, alignment: .leading).offset(x: more.minX + 4, y: more.minY)
                        }
                    }
                }.frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
            }
            .scrollIndicators(layout.size.height > size.height + 1 ? .automatic : .hidden)
            .scrollBounceBehavior(.basedOnSize)
            .onAppear {
                scroll.scrollTo("pulsar", anchor: .center)
                LocalEvents.shared.record("map.render", surface: "map", props: ["nodes": rows.count + 1], sampleEvery: 1)
            }
            .onChange(of: layout) { old, new in if old.size.height != new.size.height { scroll.scrollTo("pulsar", anchor: .center) } }
            if layout.size.height > size.height + 1 {
                // Its own strip, so the cue never sits on a face.
                Image(systemName: "chevron.compact.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                    .frame(maxWidth: .infinity).frame(height: 16).accessibilityHidden(true)
            }
            }
        }
        // The map's one keyboard and background-click surface, as in the idle map.
        .background(LiveMapInput(hit: { _ in false }, select: { _ in selected = nil }, fit: {}, pan: { _ in }, zoom: { _, _ in },
            coast: { _ in }, key: key, focusChanged: { _ in }).accessibilityHidden(true))
        .accessibilityElement(children: .contain).accessibilityLabel("Live map")
    }
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    /// The approved concept's accents: work is teal, Pulsar's halo is warm, lines stay quiet.
    private var tint: Color { DesignTokens.success }
    private var warm: Color { DesignTokens.warning }
    private var line: Color { DesignTokens.textSecondary.opacity(0.45) }
    private var track: Color { DesignTokens.textSecondary.opacity(0.25) }
    private func face(_ category: String, _ frame: CGRect, ring: Color) -> some View {
        ZStack {
            Circle().fill(DesignTokens.raised)
            if let image = portraits[category] { image.resizable().scaledToFill().clipShape(Circle()) }
            Circle().strokeBorder(ring, lineWidth: 1.5)
        }.frame(width: frame.width, height: frame.height)
    }
    private func pulsar(_ frame: CGRect) -> some View {
        let jobs = rows.filter { !$0.isAgent && !isSeat($0) }.count
        return VStack(spacing: 2) {
            face("pulsar", CGRect(x: 0, y: 0, width: 64, height: 64), ring: track)
                .background { ZStack { Circle().stroke(warm.opacity(0.35), lineWidth: 1).frame(width: 72, height: 72); Circle().stroke(warm.opacity(0.18), lineWidth: 1).frame(width: 80, height: 80) } }
                .padding(.bottom, 9)
            Text(AgentPresentation.shared.personasEnabled ? "Pulsar" : DroneRegistry.role(for: "pulsar")).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            if jobs > 0 { Text("Orchestrating " + plural(jobs, "job")).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1) }
            else if rows.isEmpty { Text("Idle").font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary) }
        }.frame(width: frame.width, height: frame.height, alignment: .top).offset(x: frame.minX, y: frame.minY)
    }
    private func words(_ row: LiveSession) -> String {
        if stale { return "Late" }
        let state = row.activity(now: Date())
        let label = row.mapLabel(state)
        if state != .working || label != "Working" { return label }
        if let quiet = row.quietLabel(now: Date()) { return quiet }
        let own = UserFacingText.line(row.isAgent ? SessionTitle.plain(String((row.taskBrief ?? row.title).split(separator: "\n").first ?? "")) : row.status)
        return own.isEmpty || own == "Thinking" || own == "Agent" ? label : own
    }
    private func box(_ row: LiveSession, _ frame: CGRect) -> some View {
        EventButton(id: "StackedMap.job", surface: "map") { selected = row.id } label: {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(DesignTokens.raised)
                    Circle().strokeBorder(track, lineWidth: 1.2)
                    Circle().fill(tint).frame(width: 9, height: 9)
                }.frame(width: StackedMapLayout.dotSize, height: StackedMapLayout.dotSize)
                VStack(alignment: .leading, spacing: 1) {
                    Text(LiveMapGraph.title(row)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Text(words(row)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).truncationMode(.tail)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(width: frame.width, height: frame.height).contentShape(Rectangle())
        }.buttonStyle(StackedNodeStyle()).popover(isPresented: shows(row.id)) { detail(row) }
            .offset(x: frame.minX, y: frame.minY)
    }
    private func agent(_ row: LiveSession, _ cell: StackedMapLayout.Cell, named: Bool, nested: Int) -> some View {
        EventButton(id: "StackedMap.agent", surface: "map") { selected = row.id } label: {
            VStack(spacing: 2) {
                face(row.castCategory, cell.face, ring: row.hasPendingAttention || row.state == .waiting_on_user ? DesignTokens.warning : track)
                    .overlay(alignment: .topTrailing) {
                        if nested > 0 {
                            Text("+\(nested)").font(.system(size: 11, weight: .semibold)).monospacedDigit().padding(.horizontal, 4)
                                .background(DesignTokens.raised, in: Capsule()).overlay(Capsule().strokeBorder(track))
                                .offset(x: 8, y: -4).help(plural(nested, "agent") + " started by this one")
                        }
                    }
                if named {
                    Text(DroneRegistry.speaker(for: row.castCategory).name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    Text(words(row)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).truncationMode(.tail)
                }
            }.frame(width: cell.frame.width - (named ? 6 : 0), height: cell.frame.height, alignment: .top).contentShape(Rectangle())
        }.buttonStyle(StackedNodeStyle()).help(LiveMapGraph.title(row)).accessibilityLabel(LiveMapGraph.title(row) + ". " + words(row) + (nested > 0 ? ". " + plural(nested, "agent") + " started by this one" : ""))
            .opacity(row.quietLabel(now: Date()) == nil ? 1 : 0.55)
            .popover(isPresented: shows(row.id)) { detail(row) }
            .offset(x: cell.frame.minX + (named ? 3 : 0), y: cell.frame.minY)
    }
    private func shows(_ id: String) -> Binding<Bool> {
        Binding(get: { selected == id }, set: { if !$0, selected == id { selected = nil } })
    }
    private func detail(_ row: LiveSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) { FaceView(category: row.castCategory, size: 32); Text(LiveMapGraph.title(row)).font(.headline).lineLimit(2) }
            Text(UserFacingText.line(row.status)).font(.callout).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            LiveMapStateLabel(activity: row.activity(now: Date(), stale: stale), label: row.mapLabel(row.activity(now: Date(), stale: stale)))
            EventButton(id: "StackedMap.ask_orchestrator", surface: "map", "Ask Orchestrator") { selected = nil; ask(row) }.buttonStyle(SecondaryButtonStyle())
        }.padding(16).frame(width: 268)
    }
}

private struct StackedNodeStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : hovering ? 0.85 : 1).onHover { hovering = $0 }
    }
}
