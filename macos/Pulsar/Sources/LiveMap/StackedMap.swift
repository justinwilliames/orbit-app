import SwiftUI

/// The live map: Pulsar, the jobs around him and the agents beyond them, drawn from one layout.
struct StackedMapView: View, Equatable {
    let rows: [LiveSession]
    let byID: [String: LiveSession]
    let portraits: [String: Image]
    let size: CGSize
    let stale: Bool
    let isSeat: (LiveSession) -> Bool
    let ask: (LiveSession) -> Void
    var key: (NSEvent) -> Bool = { _ in false }
    /// The map is shown and nothing lies over it.
    var interactive = true
    /// Keys the zoom passes on from anywhere inside the map. Tab and Return stay with the buttons.
    var zoomKey: (NSEvent) -> Bool = { _ in false }
    /// The strip under the map that holds the zoom controls, so they never sit on the work.
    static let controlsHeight: CGFloat = 34
    @StateObject private var zoom = MapZoomModel()
    /// What was last read, handed over with the rows drawn from it.
    var reading = MapReading()
    /// Node id of whoever is speaking.
    var speaker: String?
    /// Whose face talks, and what it talks with. Set only while a line is playing.
    var voice: DashboardViewModel?
    var talking: String?
    /// What the closures above answer from. Compared last, and only when all else is the same.
    var metadata = AgentMapSnapshot()
    var flow = RoutingFlowSnapshot()
    var waiting: Set<String> = []
    /// Mission id to title, from the Missions board: names the arcs the map groups work into.
    var missionTitles: [String: String] = [:]
    /// Pictures only: where the map is dragged to once it has settled. Zero in the app.
    var startPan: CGSize = .zero
    private let theme = ThemeStore.shared.selected
    private let personas = AgentPresentation.shared.personasEnabled
    /// Words age by the minute, so no drawing is kept past its ten seconds.
    private let moment = Int(Date().timeIntervalSince1970 / 10)
    @State private var feed = MapFeed()
    @State private var events: [MapEvent] = []
    @State private var cache = Cache()
    @State private var selected: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Settings > Appearance > Interface size: the layout and every label on it follow it.
    /// Read through Observation, so the map redraws when it changes even where no ancestor
    /// injects the environment value.
    private var interfaceScale: Double { InterfaceScale.current }
    private func pt(_ points: CGFloat) -> CGFloat { InterfaceScale.scaled(points, by: interfaceScale) }

    /// Recomputed only when the set of work or the panel's size changes. It also remembers who
    /// sits where, so one coming or going moves nobody else.
    final class Cache {
        private var key: ([StackedMapLayout.Job], CGSize, Double, [StackedMapLayout.Sector])?
        private var value = StackedMapLayout()
        private(set) var computations = 0
        /// Each line's points, worked out with the layout.
        private(set) var lines: [String: [CGPoint]] = [:]
        func layout(_ jobs: [StackedMapLayout.Job], _ size: CGSize, scale: Double = 1, sectors: [StackedMapLayout.Sector] = []) -> StackedMapLayout {
            if let key, key.0 == jobs, key.1 == size, key.2 == scale, key.3 == sectors { return value }
            key = (jobs, size, scale, sectors); computations += 1
            value = .make(jobs: jobs, size: size, seats: value.seats, scale: scale, sectors: sectors)
            lines = Dictionary(value.geometry.edges.map { ($0.id, MapLayoutPath.points($0.path, MapLayoutCurve.samples)) }, uniquingKeysWith: { first, _ in first })
            return value
        }
    }
    /// Under Reduce Motion a node given another place is a new view there: it fades, it never slides.
    private func identity(_ item: StackedMapLayout.Item, _ layout: StackedMapLayout) -> String { reduceMotion ? "\(item.id)@\(item.place)/\(layout.rows)\(layout.bare)" : item.id }

    var body: some View {
        let jobs = StackedMapLayout.jobs(rows, isSeat: isSeat, working: busy)
        let layout = cache.layout(jobs, size, scale: interfaceScale, sectors: sectors(jobs))
        VStack(spacing: 0) {
            MapZoomStage(model: zoom, geometry: layout.geometry, enabled: interactive, controls: false,
                focused: { _ in selected = nil },
                key: { event in
                    if event.keyCode == 53, selected != nil { selected = nil; return true }
                    return zoomKey(event)
                }) { drawing(layout, jobs: jobs) }
            .frame(width: size.width, height: size.height)
            .overlay {
                // Over the stage, not scaled by it: SwiftUI's scale turns a hosted layer upside down
                // and blurs its shapes. It takes the same viewport and moves with the map.
                MapMotionLayer(geometry: layout.geometry, categories: Dictionary(rows.map { ($0.id, Self.drone($0)) }, uniquingKeysWith: { first, _ in first }), viewport: zoom.state.updated(geometry: layout.geometry, size: size).viewport,
                    events: events, speaker: speaker, visible: reading.visible, reduceMotion: reduceMotion)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: reading, initial: true) { _, next in
                let recent = feed.read(next, geometry: layout.geometry, now: Date())
                if recent != events { events = recent }
            }
            // The map's one keyboard and background-click surface, as in the idle map.
            .background(LiveMapInput(hit: { _ in false }, select: { _ in selected = nil }, fit: {}, pan: { _ in }, zoom: { _, _ in },
                coast: { _ in }, key: key, focusChanged: { _ in }).accessibilityHidden(true))
            .background {
                // The concept's lift: a little light in the middle of the panel, over the theme's own surface.
                if dark { EllipticalGradient(colors: [tint.opacity(0.06), .clear], center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5).allowsHitTesting(false) }
            }
            MapZoomControls(model: zoom).disabled(!interactive).padding(.trailing, DesignTokens.Space.sm)
                .frame(width: size.width, height: Self.controlsHeight, alignment: .topTrailing)
                .overlay(alignment: .top) {
                    if zoom.state.updated(geometry: layout.geometry, size: size).hasMoreBelow {
                        Image(systemName: "chevron.compact.down").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
                            .frame(height: 12).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        .onAppear { LocalEvents.shared.record("map.render", surface: "map", props: ["nodes": rows.count + 1], sampleEvery: 1) }
        .task {
            guard startPan != .zero else { return }
            try? await SafeSleep.sleep(.milliseconds(300)); zoom.pan(by: startPan)
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Live map")
    }
    /// One change reaches the map twice: with the panel's snapshot, then with the rows read from it.
    /// The first changes nothing here, and drawing every node again is what it would cost.
    static func == (a: Self, b: Self) -> Bool {
        a.moment == b.moment && a.reading == b.reading && a.size == b.size && a.stale == b.stale && a.interactive == b.interactive
            && a.speaker == b.speaker && a.talking == b.talking && a.theme == b.theme && a.personas == b.personas && a.portraits.count == b.portraits.count
            && a.rows == b.rows && a.waiting == b.waiting && a.missionTitles == b.missionTitles && a.flow == b.flow && a.metadata == b.metadata
    }
    /// Who waits on the person: an open question, or the inbox's own list.
    private var urgent: Set<String> { Set(rows.filter { $0.hasOpenQuestion || waiting.contains($0.id) }.map(\.id)) }
    private func sectors(_ jobs: [StackedMapLayout.Job]) -> [StackedMapLayout.Sector] {
        MapSectors.make(jobs, rows: rows, missions: missionTitles, urgent: urgent)
    }
    private func drawing(_ layout: StackedMapLayout, jobs: [StackedMapLayout.Job]) -> some View {
        let places = Dictionary(layout.items.map { ($0.id, $0.place) }, uniquingKeysWith: { first, _ in first })
        let now = Date(), statuses = statuses(now: now)
        let quiet = Set(rows.filter { stale || statuses[$0.id]?.isActive != true }.map(\.id))
        let leads: [String: Int] = statuses.reduce(into: [:]) { if case .waitingOnHelpers(let n) = $1.value { $0[$1.key] = n } }
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(layout.items.filter { $0.style != .tiny }, id: \.id) { item in glow(item, quiet: quiet.contains(item.id)) }
            ForEach(layout.geometry.edges, id: \.id) { edge in
                stroke(edge, still: quiet.contains(edge.to), nested: edge.from != MapGeometry.pulsarID, colour: colour(of: edge.to),
                       pulse: stale || statuses[edge.to]?.isGrey(now: now) != false ? nil : leads[edge.from])
                    .id(reduceMotion ? "\(edge.id)@\(places[edge.from] ?? "")>\(places[edge.to] ?? "")/\(layout.rows)\(layout.bare)" : edge.id).transition(.opacity)
            }
            ForEach(layout.labels, id: \.key) { label in sectorLabel(label) }
            ForEach(layout.items, id: \.id) { item in
                node(item, jobs, layout, statuses: statuses, now: now).id(identity(item, layout)).transition(.opacity)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        // Ease only when the work changes; a resize follows the pointer.
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .easeInOut(duration: 0.45), value: jobs)
    }
    @ViewBuilder private func node(_ item: StackedMapLayout.Item, _ jobs: [StackedMapLayout.Job], _ layout: StackedMapLayout,
                                   statuses: [String: AgentMapStatus], now: Date) -> some View {
        switch item.style {
        case .pulsar:
            // His own seat is him: its work is his line, and it is not counted beside him.
            let seat = rows.first(where: isSeat)
            // What he is doing, never the count: the count shows top right (10 Dec 2026).
            pulsar(item.node.frame, count: nil, activity: Self.hubLine(seat: seat, sectors: layout.labels.map(\.title)))
        case .job: if let row = byID[item.id] { box(row, item, status: statuses[row.id] ?? .idle, now: now) }
        case .agent, .compact, .named, .small, .tiny: if let row = byID[item.id] { agent(row, item, status: statuses[row.id] ?? .idle, now: now) }
        }
    }
    /// Light behind whoever is working. Further from Pulsar, less of it.
    @ViewBuilder private func glow(_ item: StackedMapLayout.Item, quiet: Bool) -> some View {
        let pulsar = item.style == .pulsar, colour = colour(of: item.id)
        let radius: CGFloat = pt(pulsar ? 125 : item.style == .job ? 95 : item.style == .agent ? 52 : item.style == .compact || item.style == .named ? 40 : 30)
        let strength: Double = pulsar ? (dark ? 0.22 : 0.17) : item.style == .job ? (dark ? 0.17 : 0.13) : (dark ? 0.20 : 0.13)
        if !quiet {
            Circle().fill(RadialGradient(colors: [colour.opacity(strength), colour.opacity(strength * 0.35), colour.opacity(0)], center: .center, startRadius: 0, endRadius: radius))
                .frame(width: radius * 2, height: radius * 2).offset(x: item.node.centre.x - radius, y: item.node.centre.y - radius)
                .allowsHitTesting(false).accessibilityHidden(true).transition(.opacity)
        }
    }
    private func stroke(_ edge: MapGeometry.Edge, still: Bool, nested: Bool, colour tint: Color, pulse: Int? = nil) -> some View {
        let shape = MapLayoutCurve(points: cache.lines[edge.id] ?? [])
        // Faded in the colour: a faded layer is drawn aside and blended, and there can be hundreds.
        let dim = (still ? 0.6 : 1) * (nested ? 0.8 : 1)
        return ZStack(alignment: .topLeading) {
            if !still { shape.stroke(tint.opacity((dark ? 0.10 : 0.08) * dim), style: StrokeStyle(lineWidth: 5, lineCap: .round)) }
            // A lead's own helpers hang off it on a thinner, dashed line (10 Dec 2026: "clear nesting").
            shape.stroke(line.opacity(dim), style: StrokeStyle(lineWidth: nested ? 1 : 1.4, lineCap: .round, dash: nested ? [3, 3] : []))
            if !still { shape.stroke(tint.opacity((nested ? 0.38 : 0.28) * dim), style: StrokeStyle(lineWidth: 1, lineCap: .round)) }
            // A lead waiting on this helper: the line to it stays lit and pulses when its helpers change.
            if let pulse { AgentEdgePulse(shape: shape, colour: tint, width: DesignTokens.MapStatus.ringWidth, trigger: pulse) }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    /// Identity accents follow the cast; connectors use quiet theme ink.
    private var tint: Color { droneColor(for: "pulsar") }
    private var warm: Color { droneColor(for: "pulsar") }
    private var line: Color { DesignTokens.textSecondary.opacity(dark ? 0.34 : 0.40) }
    private var track: Color { DesignTokens.textSecondary.opacity(0.28) }
    /// Fading is folded into each part, as for the lines.
    private func face(_ category: String, _ frame: CGRect, ring: Color, dim: Double = 1, talks: Bool = false) -> some View {
        ZStack {
            // A faded portrait covers its own backing, which would show through it.
            if dim == 1 || portraits[category] == nil { Circle().fill(DesignTokens.raised.opacity(dim)) }
            if let image = portraits[category] { image.resizable().scaledToFill().clipShape(Circle()).opacity(dim) }
            if talks, !reduceMotion, personas, let voice { TalkingPortrait(viewModel: voice, category: category).clipShape(Circle()) }
            Circle().strokeBorder(ring.opacity(dim), lineWidth: DesignTokens.portraitRing)
        }.frame(width: frame.width, height: frame.height)
    }
    /// He says what his own seat is doing, then how many are drawn around him.
    private func pulsar(_ frame: CGRect, count: String?, activity: String? = nil) -> some View {
        VStack(spacing: 2) {
            face("pulsar", CGRect(x: 0, y: 0, width: pt(64), height: pt(64)), ring: droneColor(for: "pulsar"), talks: talking == MapGeometry.pulsarID)
                .background { ZStack { Circle().stroke(warm.opacity(0.35), lineWidth: 1).frame(width: pt(72), height: pt(72)); Circle().stroke(warm.opacity(0.18), lineWidth: 1).frame(width: pt(80), height: pt(80)) } }
                .padding(.top, pt(8)).padding(.bottom, pt(9))
            // His lines leave from his ring, so the ones heading down pass under these words.
            VStack(spacing: 2) {
                Text(AgentPresentation.shared.personasEnabled ? "Pulsar" : DroneRegistry.role(for: "pulsar")).font(.system(size: pt(13), weight: .semibold)).lineLimit(1)
                if let activity { Text(UserFacingText.line(activity)).font(.system(size: pt(11))).foregroundStyle(DesignTokens.textSecondary).lineLimit(2).truncationMode(.tail).multilineTextAlignment(.center) }
                if let count { Text(count).font(.system(size: pt(11))).foregroundStyle(DesignTokens.textSecondary).lineLimit(1) }
                else if rows.isEmpty { Text("Idle").font(.system(size: pt(11))).foregroundStyle(DesignTokens.textSecondary) }
            }
            .padding(.horizontal, pt(6)).padding(.vertical, pt(2))
            .background(DesignTokens.surface.opacity(0.9), in: RoundedRectangle(cornerRadius: pt(6), style: .continuous))
        }.frame(width: frame.width, height: frame.height, alignment: .top)
            .padding(.leading, frame.minX).padding(.top, frame.minY)
    }
    /// Pulsar's line: his own seat's last action, else the missions he is coordinating.
    static func hubLine(seat: LiveSession?, sectors: [String]) -> String? {
        if let action = seat?.lastAction?.trimmingCharacters(in: .whitespacesAndNewlines), !action.isEmpty,
           !action.lowercased().hasPrefix("waiting on") { return action }
        let names = sectors.filter { !$0.isEmpty && $0 != MapSectors.otherTitle }
        guard !names.isEmpty else { return seat == nil ? nil : "Coordinating" }
        return "Coordinating " + names.prefix(2).joined(separator: ", ") + (names.count > 2 ? " and more" : "")
    }
    private func sectorLabel(_ label: StackedMapLayout.SectorLabel) -> some View {
        Text(label.title).font(.system(size: pt(11), weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .foregroundStyle(label.urgent ? DesignTokens.warning : DesignTokens.textSecondary)
            .frame(width: label.frame.width, height: label.frame.height)
            .background(DesignTokens.surface.opacity(0.85), in: Capsule())
            .overlay(Capsule().strokeBorder((label.urgent ? DesignTokens.warning : DesignTokens.border).opacity(0.6), lineWidth: 0.5))
            .offset(x: label.frame.minX, y: label.frame.minY)
            .accessibilityLabel("Mission: " + label.title)
    }
    private func words(_ row: LiveSession) -> String {
        row.activityLine(state(row), now: Date())
    }
    /// Words beside the face line up against it; words above or below it are centred on it.
    private static func alignment(_ item: StackedMapLayout.Item) -> (HorizontalAlignment, Alignment) {
        let words = item.words, centre = item.node.centre
        if words.minX >= centre.x { return (.leading, item.above ? .bottomLeading : .leading) }
        if words.maxX <= centre.x { return (.trailing, .trailing) }
        return (.center, item.above ? .bottom : .top)
    }
    /// A face at its centre and its words in their own box: the same card for sessions and agents.
    private func card<Words: View>(_ row: LiveSession, _ item: StackedMapLayout.Item, dim: Double, status: AgentMapStatus, @ViewBuilder words: () -> Words) -> some View {
        let frame = item.node.frame, r = item.node.radius
        // Speaking is the talking face itself; the ring and badge keep what it was doing, so a line
        // leaves the node exactly as it found it.
        let marks = status == .speaking ? statusIgnoringSpeech(row) : status
        return ZStack(alignment: .topLeading) {
            face(Self.drone(row), CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r), ring: ring(row), dim: dim, talks: talking == row.id)
                // The state: a second ring outside the cast keyline, and a glyph at the corner.
                .overlay { AgentStatusRing(status: marks, cast: ring(row), diameter: 2 * r, scale: pt) }
                .overlay(alignment: .topTrailing) {
                    ZStack { waitingDot(marks); AgentStatusBadge(status: marks, cast: ring(row), scale: pt) }
                        .offset(x: pt(DesignTokens.MapStatus.ringGap), y: -pt(DesignTokens.MapStatus.ringGap))
                }
                // Under the face, or over it when the words hang below, so the badge never sits on them.
                .overlay(alignment: Self.alignment(item).1 == .top ? .top : .bottom) { badge(row).offset(y: Self.alignment(item).1 == .top ? -pt(7) : pt(7)) }
                .offset(x: item.node.centre.x - r - frame.minX, y: item.node.centre.y - r - frame.minY)
            words().opacity(dim).frame(width: item.words.width, height: item.words.height, alignment: Self.alignment(item).1)
                .offset(x: item.words.minX - frame.minX, y: item.words.minY - frame.minY)
        }.frame(width: frame.width, height: frame.height, alignment: .topLeading).contentShape(Rectangle())
    }
    private func box(_ row: LiveSession, _ item: StackedMapLayout.Item, status: AgentMapStatus, now: Date) -> some View {
        let dim = grey(status, now: now) ? DesignTokens.MapStatus.greyOpacity : 1, align = Self.alignment(item).0
        let line = statusWords(status, own: words(row), now: now)
        return EventButton(id: "StackedMap.job", surface: "map") { selected = row.id } label: {
            card(row, item, dim: dim, status: status) {
                VStack(alignment: align, spacing: 1) {
                    Text(Self.label(row)).font(.system(size: pt(12.5), weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    Text(line).font(.system(size: pt(11))).foregroundStyle(DesignTokens.textSecondary).lineLimit(2).truncationMode(.tail)
                }.multilineTextAlignment(align == .trailing ? .trailing : align == .center ? .center : .leading)
            }
        }.buttonStyle(StackedNodeStyle()).help(LiveMapGraph.title(row) + ". " + line)
            .accessibilityLabel(LiveMapGraph.title(row) + ". " + status.spoken(now: now) + ". " + line)
            .popover(isPresented: shows(row.id)) { detail(row) }
            .offset(x: item.node.frame.minX, y: item.node.frame.minY)
    }
    /// Working now, by the same rule as the words under the name.
    private func state(_ row: LiveSession) -> LiveSession.Activity {
        AgentBreakdown.activity(row, now: Date(), stale: stale, waiting: waiting.contains(row.id))
    }
    /// Working now, for where the layout seats a job. How a node looks follows `statuses(now:)`.
    private func busy(_ row: LiveSession) -> Bool {
        guard !stale, row.quietLabel(now: Date()) == nil else { return false }
        // An agent mid-turn writes nothing for minutes while a tool runs. It is not idle.
        return state(row) == .working
    }
    /// Each row's map state, worked out once per drawing. Justin, 11 Dec 2026: grey only when idle or dead.
    private func statuses(now: Date) -> [String: AgentMapStatus] {
        let helpers = AgentMapStatus.liveHelpers(rows, now: now)
        let blocked = Set(metadata.requestNodes.filter { $0.state == .blocked }.flatMap { [$0.id] + $0.cliIds })
        return Dictionary(rows.map { row in
            (row.id, AgentMapStatus.of(row, helpers: helpers[row.id] ?? 0, needsYou: waiting.contains(row.id),
                                       blocked: blocked.contains(row.id) || row.cliSessionId.map(blocked.contains) == true,
                                       speaking: talking == row.id, now: now))
        }, uniquingKeysWith: { first, _ in first })
    }
    /// The state's own words where it has them. Where the row has no reason of its own, the state names
    /// it, so a working or waiting node never reads "Idle"; a truly idle one keeps the plain no-reason line.
    private func statusWords(_ status: AgentMapStatus, own: String, now: Date) -> String {
        if let words = status.label(now: now) { return words }
        return own == MapPresence.noReason && status != .idle ? status.spoken(now: now) : own
    }
    private func statusIgnoringSpeech(_ row: LiveSession) -> AgentMapStatus {
        let now = Date()
        return AgentMapStatus.of(row, helpers: AgentMapStatus.liveHelpers(rows, now: now)[row.id] ?? 0, needsYou: false, blocked: false, speaking: false, now: now)
    }
    /// Grey is for idle, stopped and long-done rows only; a stale map greys all but who needs you.
    private func grey(_ status: AgentMapStatus, now: Date) -> Bool {
        stale ? status != .needsYou : status.isGrey(now: now)
    }
    /// The drone a row is drawn as: its seat's, else the one cast for its work. The popover agrees.
    static func drone(_ row: LiveSession) -> String { row.castSeat ?? row.castCategory }
    /// A drone's colour is its cast colour on every surface. State shows in the words and the dot, never here.
    private func ring(_ row: LiveSession) -> Color { droneColor(for: Self.drone(row)) }
    /// "Name · title", naming the drone once: an agent's title already starts with its name.
    static func label(_ row: LiveSession) -> String {
        LiveMapGraph.title(row)
    }
    private func colour(of id: String) -> Color {
        id == MapGeometry.pulsarID ? droneColor(for: "pulsar") : byID[id].map(ring) ?? tint
    }
    /// What a node that is not working waits on, in a word under its face, so waiting never reads as
    /// switched off. "needs you" is warning-coloured and keeps the node at full strength.
    @ViewBuilder private func badge(_ row: LiveSession) -> some View {
        if let badge = MapWaitBadge.of(row, waitingOnYou: waiting.contains(row.id), working: !stale && state(row) == .working) {
            Text(badge.rawValue).font(.system(size: pt(8.5), weight: .semibold)).lineLimit(1).fixedSize()
                .foregroundStyle(badge == .you ? DesignTokens.surface : DesignTokens.textSecondary)
                .padding(.horizontal, pt(4)).padding(.vertical, pt(1))
                .background(badge == .you ? DesignTokens.warning : DesignTokens.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(badge == .you ? Color.clear : DesignTokens.border, lineWidth: 0.5))
                .accessibilityLabel("Waiting on: " + badge.rawValue)
        }
    }
    /// Waiting on the user: a warning badge at the corner, apart from the cast ring. It bounces once.
    @ViewBuilder private func waitingDot(_ status: AgentMapStatus) -> some View {
        if status == .needsYou {
            ZStack { Circle().fill(DesignTokens.warning); AgentNeedsYouGlyph(scale: pt) }
                .frame(width: pt(DesignTokens.MapStatus.badge), height: pt(DesignTokens.MapStatus.badge))
                .overlay { Circle().strokeBorder(DesignTokens.surface, lineWidth: DesignTokens.Layout.border) }
                .accessibilityLabel("Waiting on you")
        }
    }
    struct AgentLabel: Equatable {
        var role: String
        var title: String
        var activity: String
        var fullTitle: String? = nil
        var spoken: String { role + ". " + (fullTitle ?? title) + ". " + activity }
    }
    static func agentLabel(_ row: LiveSession, activity: LiveSession.Activity? = nil) -> AgentLabel {
        let title = row.isAgent ? row.agentTaskTitle : row.displayTitle
        return AgentLabel(role: DroneRegistry.speaker(for: drone(row)).name, title: title,
                          activity: row.activityLine(activity ?? row.activity(now: Date()), now: Date()), fullTitle: row.isAgent ? row.taskBrief : row.displayTitle)
    }
    private func agent(_ row: LiveSession, _ item: StackedMapLayout.Item, status: AgentMapStatus, now: Date) -> some View {
        let dim = grey(status, now: now) ? DesignTokens.MapStatus.greyOpacity : 1, align = Self.alignment(item).0
        var label = Self.agentLabel(row, activity: state(row))
        label.activity = statusWords(status, own: label.activity, now: now)
        // The task first, on up to two lines; then what it is doing now, smaller. The drone's name is
        // in the tooltip: its face and colour already say who it is (10 Dec 2026: "lead with the task").
        return EventButton(id: "StackedMap.agent", surface: "map") { selected = row.id } label: {
            card(row, item, dim: dim, status: status) {
                VStack(alignment: align, spacing: 1) {
                    Text(Self.mapTask(row)).font(.system(size: pt(11), weight: .medium)).lineLimit(2).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(label.activity).font(.system(size: pt(10))).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).truncationMode(.tail)
                }.multilineTextAlignment(align == .trailing ? .trailing : align == .center ? .center : .leading)
            }
        }.buttonStyle(StackedNodeStyle()).help(label.spoken).accessibilityLabel(label.spoken + ". " + status.spoken(now: now))
            .popover(isPresented: shows(row.id)) { detail(row) }
            .offset(x: item.node.frame.minX, y: item.node.frame.minY)
    }

    private func shows(_ id: String) -> Binding<Bool> {
        Binding(get: { selected == id }, set: { if !$0, selected == id { selected = nil } })
    }
    static func runTime(_ start: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(start)) / 60)
        if minutes < 1 { return "running under a minute" }
        return minutes < 120 ? "running \(minutes) min" : "running \(minutes / 60) h \(minutes % 60) min"
    }
    /// The whole task, never cut short: only the small label on the map is truncated.
    /// The task as the map shows it: whole words, up to two lines' worth.
    static func mapTask(_ row: LiveSession) -> String {
        let task = row.isAgent ? (row.taskBrief ?? row.title) : row.displayTitle
        let text = DroneRegistry.strippingName(UserFacingText.task(task.split(whereSeparator: \.isWhitespace).joined(separator: " ")))
        return SessionStatusSentence.shortened(text, limit: 46)
    }
    static func fullTask(_ row: LiveSession) -> String {
        let task = row.isAgent ? (row.taskBrief ?? row.title) : row.displayTitle
        return DroneRegistry.strippingName(UserFacingText.task(task))
    }
    /// Click detail (8 Dec 2026): name, the full task, what it is doing now in plain words,
    /// who started it and for how long, and its own agents with their states. Status shows once.
    private func detail(_ row: LiveSession) -> some View {
        let parent = row.parentId.flatMap { byID[$0] }
        let children = rows.filter { $0.parentId == row.id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FaceView(category: Self.drone(row), size: 32)
                Text(DroneRegistry.speaker(for: Self.drone(row)).name).font(.headline)
            }
            ScrollView {
                Text(Self.fullTask(row)).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(maxHeight: 180)
            LiveMapStateLabel(activity: state(row), label: "Now: " + words(row))
            Text([parent.map { "Started by " + DroneRegistry.speaker(for: Self.drone($0)).name }, Self.runTime(row.startedAt, now: Date())]
                .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if !children.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(children, id: \.id) { child in
                        HStack(spacing: 6) {
                            FaceView(category: Self.drone(child), size: 16)
                            Text(DroneRegistry.speaker(for: Self.drone(child)).name).font(.caption.weight(.semibold))
                            Text(words(child)).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                        }
                    }
                }
            }
            EventButton(id: "StackedMap.ask_orchestrator", surface: "map", "Ask Pulsar") { selected = nil; ask(row) }.buttonStyle(SecondaryButtonStyle())
        }.padding(16).frame(width: 320)
    }
}

private struct StackedNodeStyle: ButtonStyle {
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : hovering ? 0.85 : 1).onHover { hovering = $0 }
    }
}

/// A line that can ease from one place to another: always the same number of points.
struct MapLayoutCurve: Shape {
    static let samples = 32
    var points: [CGPoint]
    var animatableData: MapLayoutVector {
        get { MapLayoutVector(values: points.flatMap { [Double($0.x), Double($0.y)] }) }
        set { points = stride(from: 0, to: newValue.values.count - 1, by: 2).map { CGPoint(x: newValue.values[$0], y: newValue.values[$0 + 1]) } }
    }
    func path(in rect: CGRect) -> Path {
        Path { path in
            guard let first = points.first, let last = points.last, points.count > 2 else { return }
            path.move(to: first)
            for i in 1..<(points.count - 1) {
                path.addQuadCurve(to: CGPoint(x: (points[i].x + points[i + 1].x) / 2, y: (points[i].y + points[i + 1].y) / 2), control: points[i])
            }
            path.addLine(to: last)
        }
    }
}
struct MapLayoutVector: VectorArithmetic {
    var values: [Double]
    static var zero: Self { Self(values: []) }
    private static func join(_ a: Self, _ b: Self, _ sign: Double) -> Self {
        if a.values.isEmpty { return Self(values: b.values.map { $0 * sign }) }
        if b.values.isEmpty { return a }
        return Self(values: zip(a.values, b.values).map { $0 + sign * $1 })
    }
    static func + (a: Self, b: Self) -> Self { join(a, b, 1) }
    static func - (a: Self, b: Self) -> Self { join(a, b, -1) }
    mutating func scale(by factor: Double) { values = values.map { $0 * factor } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}
