import SwiftUI

/// The approved concept's narrow arrangement: Pulsar centred, jobs stacked around him, each
/// job's agents as small round faces beneath it. Pure arithmetic over fixed-height cells, so
/// nothing can overlap or leave the width, and a still map has nothing to recompute.
struct StackedMapLayout: Equatable {
    struct Job: Equatable, Sendable {
        var id: String
        var agents: [String]
        /// Agents the Orchestrator started itself hang straight off Pulsar.
        var headless = false
    }
    struct Cell: Equatable { var id: String; var frame: CGRect; var face: CGRect }
    struct Block: Equatable {
        var job: Job
        var box: CGRect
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
    var solids: [CGRect] { blocks.flatMap { [$0.box].filter { !$0.isEmpty } + $0.cells.map(\.frame) + ($0.more.map { [$0] } ?? []) } + [pulsar] }

    static let margin: CGFloat = 12, gutter: CGFloat = 20, gap: CGFloat = 22
    static let pulsarHeight: CGFloat = 112, boxHeight: CGFloat = 40, cellHeight: CGFloat = 78, stripHeight: CGFloat = 34, drop: CGFloat = 16

    /// One function for every size: a single column below two columns' width, a grid above.
    static func make(jobs: [Job], size: CGSize) -> Self {
        let columns = max(1, min(4, Int((size.width - 2 * margin) / columnWidth)))
        return columns < 2 ? column(jobs: jobs, size: size) : grid(jobs: jobs, size: size, columns: columns)
    }
    static let columnWidth: CGFloat = 330

    /// Wide: up to `columns` jobs side by side, above and below Pulsar. Jobs above put their
    /// agents on the outer side, so a line never has to cross a label to reach its job.
    private static func grid(jobs: [Job], size: CGSize, columns: Int) -> Self {
        let own = jobs.first(where: \.headless), others = jobs.filter { !$0.headless }
        // One row each side needs no lanes and can spread across the whole width.
        let single = others.count <= 2 * columns, across = single ? max(2, (others.count + 1) / 2) : columns
        let lane: CGFloat = single ? 0 : 24, width = (size.width - 2 * margin) / CGFloat(across), inner = width - lane - 16
        let perRow = max(2, Int(inner / 84))
        var shut = Set(others.filter { $0.agents.count > perRow }.map(\.id))
        func height(_ job: Job) -> CGFloat { boxHeight + (job.agents.isEmpty ? 0 : drop + (shut.contains(job.id) ? stripHeight : cellHeight)) }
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
        func cells(_ job: Job, centre: CGFloat, top rowTop: CGFloat, room inner: CGFloat, collapsed: Bool) -> ([Cell], CGRect?, Int) {
            if collapsed {
                let shown = min(max(1, Int((inner / 2 - 64) / 17)), job.agents.count), hidden = job.agents.count - shown
                let left = centre - CGFloat(shown) * 17
                let faces = job.agents.prefix(shown).enumerated().map { i, id in
                    CGRect(x: left + CGFloat(i) * 34, y: rowTop + 2, width: 30, height: 30)
                }
                return (zip(job.agents, faces).map { Cell(id: $0, frame: $1, face: $1) },
                        CGRect(x: left + CGFloat(shown) * 34, y: rowTop + 9, width: 64, height: 16), hidden)
            }
            let cell = min(120, inner / CGFloat(max(1, job.agents.count))), left = centre - cell * CGFloat(job.agents.count) / 2
            return (job.agents.enumerated().map { i, id in
                let frame = CGRect(x: left + CGFloat(i) * cell, y: rowTop, width: cell, height: cellHeight)
                return Cell(id: id, frame: frame, face: CGRect(x: frame.midX - 18, y: rowTop, width: 36, height: 36))
            }, nil, 0)
        }
        func place(_ job: Job, column: Int, of count: Int, row: Int, rows: Int, y: CGFloat, tall: CGFloat, over: Bool) {
            // A lone row is centred under Pulsar; stacked rows keep the grid so lanes stay clear.
            let shift = rows == 1 && single ? (CGFloat(across - count) / 2) * width : 0
            let left = margin + shift + CGFloat(column) * width, centre = left + lane + (width - lane) / 2
            let collapsed = shut.contains(job.id) && !job.agents.isEmpty
            let agentHeight = job.agents.isEmpty ? 0 : (collapsed ? stripHeight : cellHeight)
            let boxWidth = min(inner, 260)
            let boxY = over ? y + tall - boxHeight : y
            let box = CGRect(x: centre - boxWidth / 2, y: boxY, width: boxWidth, height: boxHeight)
            let rowTop = over ? boxY - drop - agentHeight : box.maxY + drop
            let (made, more, hidden) = cells(job, centre: centre, top: rowTop, room: inner, collapsed: collapsed)
            let feeders = CGMutablePath()
            if !job.agents.isEmpty {
                // Over a job the line stops under the label, never through it.
                let start = CGPoint(x: centre, y: over ? box.minY : box.maxY), meet = over ? rowTop + agentHeight + 2 : rowTop
                if collapsed { feeders.move(to: start); feeders.addLine(to: CGPoint(x: centre, y: meet)) }
                else {
                    for cell in made {
                        feeders.move(to: start)
                        feeders.addCurve(to: CGPoint(x: cell.face.midX, y: meet), control1: CGPoint(x: start.x, y: meet), control2: CGPoint(x: cell.face.midX, y: start.y))
                    }
                }
            }
            let path = CGMutablePath(), edgeY = over ? top - 6 : top + pulsarHeight + 2
            if row == 0 {
                let from = CGPoint(x: midX, y: over ? hub.y - 34 : edgeY), to = CGPoint(x: centre, y: over ? box.maxY : box.minY)
                let half = (from.y + to.y) / 2
                path.move(to: from); path.addCurve(to: to, control1: CGPoint(x: from.x, y: half), control2: CGPoint(x: to.x, y: half))
            } else {
                // Out along the channel beside Pulsar, down this column's own lane, into the side.
                let x = left + lane / 2, to = CGPoint(x: box.minX, y: box.midY), channel = over ? top - gap / 2 - 2 : top + pulsarHeight + gap / 2 - 2
                let way: CGFloat = over ? -1 : 1, bend: CGFloat = x < midX ? 1 : -1
                path.move(to: CGPoint(x: midX, y: over ? hub.y - 34 : edgeY))
                path.addQuadCurve(to: CGPoint(x: midX - bend * 14, y: channel), control: CGPoint(x: midX, y: channel))
                path.addLine(to: CGPoint(x: x + bend * 12, y: channel))
                path.addQuadCurve(to: CGPoint(x: x, y: channel + way * 12), control: CGPoint(x: x, y: channel))
                path.addLine(to: CGPoint(x: x, y: to.y - way * 10))
                path.addQuadCurve(to: CGPoint(x: to.x, y: to.y), control: CGPoint(x: x, y: to.y))
            }
            result.blocks.append(Block(job: job, box: box, cells: made, collapsed: collapsed, more: more, hidden: hidden,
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
            let room = size.width - margin - (midX + 90), collapsed = own.agents.count > max(1, Int(room / 84))
            let (made, more, hidden) = cells(own, centre: midX + 90 + room / 2, top: top + 16, room: room, collapsed: collapsed)
            let feeders = CGMutablePath(); feeders.move(to: CGPoint(x: hub.x + 34, y: hub.y)); feeders.addLine(to: CGPoint(x: (made.first?.face.minX ?? hub.x + 60) - 4, y: hub.y))
            result.blocks.append(Block(job: own, box: .zero, cells: made, collapsed: collapsed, more: more, hidden: hidden,
                gutter: CGMutablePath(), feeders: feeders, frame: CGRect(x: midX + 90, y: top, width: room, height: pulsarHeight)))
        }
        return result
    }

    private static func column(jobs: [Job], size: CGSize) -> Self {
        func height(_ job: Job, _ collapsed: Bool) -> CGFloat {
            (job.headless ? 0 : boxHeight) + (job.agents.isEmpty ? 0 : drop + (collapsed ? stripHeight : cellHeight))
        }
        let inner = max(160, size.width - 2 * (margin + gutter))
        let columns = max(2, Int(inner / 84))
        // A row of names only when they all fit on it; otherwise faces and a count.
        func over(_ job: Job) -> Bool { job.agents.count > columns }
        func total(_ jobs: [Job], _ collapse: (Job) -> Bool) -> CGFloat { jobs.reduce(0) { $0 + height($1, collapse($1)) + gap } }
        var shut = Set(jobs.filter(over).map(\.id))
        if pulsarHeight + total(jobs, { shut.contains($0.id) }) > size.height {
            // Largest first: the fewest jobs lose their names.
            for job in jobs.filter({ !$0.agents.isEmpty }).sorted(by: { ($0.agents.count, $0.id) > ($1.agents.count, $1.id) }) {
                shut.insert(job.id)
                if pulsarHeight + total(jobs, { shut.contains($0.id) }) <= size.height { break }
            }
        }
        // Agents of his own sit right under him; jobs alternate below and above.
        var above: [Job] = [], below: [Job] = jobs.filter(\.headless)
        for job in jobs where !job.headless {
            let a = total(above) { shut.contains($0.id) }, b = total(below) { shut.contains($0.id) }
            if a < b { above.append(job) } else { below.append(job) }
        }
        let up = total(above) { shut.contains($0.id) }, down = total(below) { shut.contains($0.id) }
        let natural = up + pulsarHeight + down
        // Vertically centred on Pulsar while that fits; otherwise the content scrolls.
        let centred = 2 * max(up, down) + pulsarHeight <= size.height
        let contentHeight = max(size.height, natural)
        let top = centred ? (size.height - pulsarHeight) / 2 : up + max(0, (size.height - natural) / 2)
        let midX = size.width / 2
        var result = Self(size: CGSize(width: size.width, height: contentHeight),
            pulsar: CGRect(x: midX - 70, y: top, width: 140, height: pulsarHeight))
        let hub = CGPoint(x: midX, y: top + 34)
        func place(_ job: Job, y: CGFloat, side: CGFloat) {
            let collapsed = shut.contains(job.id) && !job.agents.isEmpty, tall = height(job, collapsed)
            let boxWidth = min(inner, 260)
            let box = job.headless ? .zero : CGRect(x: midX - boxWidth / 2, y: y, width: boxWidth, height: boxHeight)
            let rowTop = (job.headless ? y : box.maxY) + (job.agents.isEmpty ? 0 : drop)
            var cells: [Cell] = [], more: CGRect?, hidden = 0
            let feeders = CGMutablePath()
            let source = CGPoint(x: midX, y: job.headless ? top + pulsarHeight : box.maxY)
            if collapsed {
                let room = max(1, Int((inner / 2 - 64) / 17)), shown = min(room, job.agents.count)
                hidden = job.agents.count - shown
                let label: CGFloat = 64, left = midX - CGFloat(shown) * 17
                for (i, id) in job.agents.prefix(shown).enumerated() {
                    let face = CGRect(x: left + CGFloat(i) * 34, y: rowTop + 2, width: 30, height: 30)
                    cells.append(Cell(id: id, frame: face, face: face))
                }
                more = CGRect(x: left + CGFloat(shown) * 34, y: rowTop + 9, width: label, height: 16)
                feeders.move(to: source); feeders.addLine(to: CGPoint(x: midX, y: rowTop))
            } else {
                let cell = min(120, inner / CGFloat(max(1, job.agents.count))), left = midX - cell * CGFloat(job.agents.count) / 2
                for (i, id) in job.agents.enumerated() {
                    let frame = CGRect(x: left + CGFloat(i) * cell, y: rowTop, width: cell, height: cellHeight)
                    let face = CGRect(x: frame.midX - 18, y: rowTop, width: 36, height: 36)
                    cells.append(Cell(id: id, frame: frame, face: face))
                    feeders.move(to: source)
                    feeders.addCurve(to: CGPoint(x: face.midX, y: rowTop), control1: CGPoint(x: source.x, y: rowTop), control2: CGPoint(x: face.midX, y: source.y))
                }
            }
            let path = CGMutablePath()
            if !job.headless {
                // Down the side, clear of every box and label in between.
                let edge = side < 0 ? margin + gutter / 2 : size.width - margin - gutter / 2
                let end = CGPoint(x: side < 0 ? box.minX : box.maxX, y: box.midY), start = CGPoint(x: hub.x + side * 30, y: hub.y)
                let bend: CGFloat = (end.y > start.y ? 1 : -1) * min(26, abs(end.y - start.y) / 2)
                path.move(to: start)
                path.addCurve(to: CGPoint(x: edge, y: start.y + bend), control1: CGPoint(x: edge, y: start.y), control2: CGPoint(x: edge, y: start.y))
                path.addLine(to: CGPoint(x: edge, y: end.y - bend))
                path.addCurve(to: end, control1: CGPoint(x: edge, y: end.y), control2: CGPoint(x: edge, y: end.y))
            }
            result.blocks.append(Block(job: job, box: box, cells: cells, collapsed: collapsed, more: more, hidden: hidden,
                gutter: path, feeders: feeders, frame: CGRect(x: 0, y: y, width: size.width, height: tall)))
        }
        var y = top
        for (i, job) in above.enumerated() { y -= gap + height(job, shut.contains(job.id)); place(job, y: y, side: i % 2 == 0 ? -1 : 1) }
        y = top + pulsarHeight + gap
        for (i, job) in below.enumerated() {
            // Pulsar's own agents need no gap line of their own.
            place(job, y: y, side: i % 2 == 0 ? 1 : -1); y += height(job, shut.contains(job.id)) + gap
        }
        return result
    }

    /// Every agent belongs to its nearest job on the map, however deeply it is nested.
    static func jobs(_ rows: [LiveSession], isSeat: (LiveSession) -> Bool) -> [Job] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var agents: [String: [String]] = [:], order: [String] = [], own: [String] = []
        for row in rows.sorted(by: { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }) {
            if isSeat(row) { continue }
            if !row.isAgent { order.append(row.id); continue }
            var parent = row.parentId, seen: Set<String> = [row.id], owner: String?
            while let id = parent, seen.insert(id).inserted, let step = byID[id] {
                if isSeat(step) { break }
                if !step.isAgent { owner = id; break }
                parent = step.parentId
            }
            if let owner { agents[owner, default: []].append(row.id) } else { own.append(row.id) }
        }
        return (own.isEmpty ? [] : [Job(id: LiveMapGraph.centreID, agents: own, headless: true)]) + order.map { Job(id: $0, agents: agents[$0] ?? []) }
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
            ScrollView(.vertical) {
                ZStack(alignment: .topLeading) {
                    ForEach(layout.blocks, id: \.job.id) { block in
                        Path(block.gutter).stroke(DesignTokens.textSecondary.opacity(0.45), lineWidth: 1.2)
                        Path(block.feeders).stroke(DesignTokens.textSecondary.opacity(0.35), lineWidth: 1)
                    }
                    pulsar(layout.pulsar).id("pulsar")
                    ForEach(layout.blocks, id: \.job.id) { block in
                        if !block.job.headless, let row = byID[block.job.id] { box(row, block.box) }
                        ForEach(block.cells, id: \.id) { cell in
                            if let row = byID[cell.id] { agent(row, cell, named: !block.collapsed) }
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
            .overlay(alignment: .bottom) {
                if layout.size.height > size.height + 1 {
                    Image(systemName: "chevron.compact.down").font(.system(size: 16, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                        .frame(maxWidth: .infinity).frame(height: 22)
                        .background(LinearGradient(colors: [DesignTokens.surfaceAlt.opacity(0), DesignTokens.surfaceAlt], startPoint: .top, endPoint: .bottom))
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onAppear {
                scroll.scrollTo("pulsar", anchor: .center)
                LocalEvents.shared.record("map.render", surface: "map", props: ["nodes": rows.count + 1], sampleEvery: 1)
            }
            .onChange(of: layout) { old, new in if old.size.height != new.size.height { scroll.scrollTo("pulsar", anchor: .center) } }
        }
        // The map's one keyboard and background-click surface, as in the idle map.
        .background(LiveMapInput(hit: { _ in false }, select: { _ in selected = nil }, fit: {}, pan: { _ in }, zoom: { _, _ in },
            coast: { _ in }, key: key, focusChanged: { _ in }).accessibilityHidden(true))
        .accessibilityElement(children: .contain).accessibilityLabel("Live map")
    }
    private func face(_ category: String, _ frame: CGRect, ring: Color) -> some View {
        ZStack {
            Circle().fill(DesignTokens.raised)
            if let image = portraits[category] { image.resizable().scaledToFill().clipShape(Circle()) }
            Circle().strokeBorder(ring, lineWidth: frame.width > 50 ? 2 : 1.5)
        }.frame(width: frame.width, height: frame.height)
    }
    private func pulsar(_ frame: CGRect) -> some View {
        let jobs = rows.filter { !$0.isAgent && !isSeat($0) }.count
        return VStack(spacing: 3) {
            face("pulsar", CGRect(x: 0, y: 0, width: 64, height: 64), ring: droneColor(for: "pulsar"))
            Text(AgentPresentation.shared.personasEnabled ? "Pulsar" : DroneRegistry.role(for: "pulsar")).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            if jobs > 0 { Text("Orchestrating " + plural(jobs, "job")).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1) }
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
            VStack(spacing: 1) {
                Text(LiveMapGraph.title(row)).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                Text(words(row)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).truncationMode(.tail)
            }.padding(.horizontal, 12).frame(width: frame.width, height: frame.height)
                .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DesignTokens.border))
                .contentShape(Rectangle())
        }.buttonStyle(StackedNodeStyle()).popover(isPresented: shows(row.id)) { detail(row) }
            .offset(x: frame.minX, y: frame.minY)
    }
    private func agent(_ row: LiveSession, _ cell: StackedMapLayout.Cell, named: Bool) -> some View {
        EventButton(id: "StackedMap.agent", surface: "map") { selected = row.id } label: {
            VStack(spacing: 2) {
                face(row.castCategory, cell.face, ring: droneColor(for: row.castCategory))
                if named {
                    Text(DroneRegistry.speaker(for: row.castCategory).name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    Text(words(row)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).truncationMode(.tail)
                }
            }.frame(width: cell.frame.width - (named ? 6 : 0), height: cell.frame.height, alignment: .top).contentShape(Rectangle())
        }.buttonStyle(StackedNodeStyle()).help(LiveMapGraph.title(row)).accessibilityLabel(LiveMapGraph.title(row) + ". " + words(row))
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
