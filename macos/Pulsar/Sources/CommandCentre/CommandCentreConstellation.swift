import AppKit
import SwiftUI

/// Prepared when membership/size changes, outside the animation clock.
struct CommandCentreGeometry {
    struct Route {
        let from: CGPoint
        let to: CGPoint
        let control1: CGPoint
        let control2: CGPoint
        let path: Path

        init(from: CGPoint, to: CGPoint) {
            self.from = from; self.to = to
            control1 = CGPoint(x: from.x + (to.x - from.x) / 3, y: from.y + (to.y - from.y) / 3)
            control2 = CGPoint(x: from.x + (to.x - from.x) * 2 / 3, y: from.y + (to.y - from.y) * 2 / 3)
            var path = Path(); path.move(to: from); path.addLine(to: to)
            self.path = path
        }

        /// Shared by routes and their packets/comets; future flights use this planner too.
        /// Leave the core sideways/downward, then bend around the command keep-outs.
        init(from: CGPoint, to: CGPoint, keepOuts: [CGRect], bounds: CGRect? = nil) {
            self.from = from; self.to = to
            let side: CGFloat = to.x >= from.x ? 1 : -1
            let clearance = keepOuts.map { max(abs($0.minX - from.x), abs($0.maxX - from.x)) }.max() ?? 0
            var first = CGPoint(x: from.x + side * (clearance + 24), y: from.y + 40)
            var second = CGPoint(x: from.x + side * max(clearance + 24, abs(to.x - from.x)),
                                 y: max(from.y + 40, to.y + 40))
            // Push control points beyond each circle's outward tangent. The resulting
            // curve bows away from the command layer, including upper side destinations.
            for circle in keepOuts {
                let edge = side > 0 ? circle.maxX + 24 : circle.minX - 24
                first.x = side > 0 ? max(first.x, edge) : min(first.x, edge)
                second.x = side > 0 ? max(second.x, edge) : min(second.x, edge)
                first.y = max(first.y, circle.maxY + 24)
                second.y = max(second.y, circle.maxY + 24)
            }
            if let bounds {
                first.x = min(bounds.maxX, max(bounds.minX, first.x))
                first.y = min(bounds.maxY, max(bounds.minY, first.y))
                second.x = min(bounds.maxX, max(bounds.minX, second.x))
                second.y = min(bounds.maxY, max(bounds.minY, second.y))
            }
            control1 = first; control2 = second
            var path = Path(); path.move(to: from)
            path.addCurve(to: to, control1: first, control2: second)
            self.path = path
        }
        func point(_ t: Double) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u*u*u*from.x + 3*u*u*t*control1.x + 3*u*t*t*control2.x + t*t*t*to.x,
                           y: u*u*u*from.y + 3*u*u*t*control1.y + 3*u*t*t*control2.y + t*t*t*to.y)
        }
    }
    struct Packet {
        let route: Route
        let offset: Double
        let incoming: Bool
        let real: Bool
    }
    static let droneLimit = 16
    static let nodeLimit = 12
    static let packetLimit = 24
    let centre: CGPoint
    let orchestrator: CGPoint
    static let nodeRadius: CGFloat = 28
    static let keepOutRadius: CGFloat = nodeRadius + 16
    let commandLink: Path
    let topNodeFrames: [CGRect]
    let keepOuts: [CGRect]
    let points: [CGPoint]
    let routes: [Route]
    let packets: [Packet]
    private let packetPool: [Packet]
    let outerRadius: CGFloat
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    let bounds: CGRect
    let cardFrames: [CGRect]
    let satellites: [CommandCentreSatellite]
    let routedIDs: Set<String>

    /// Dense trees grow a scrollable canvas so faces retain their readable diameter.
    static func canvasSize(_ viewport: CGSize, children: [String: [SessionSource]]) -> CGSize {
        let heads = children.values.reduce(0) { $0 + min(5, $1.count) }
        guard heads > 12 else { return viewport }
        return CGSize(width: max(viewport.width, 1280), height: max(viewport.height, 900))
    }

    init(size: CGSize, targets: [SessionSource], hops: [RoutingHop], children: [String: [SessionSource]] = [:], drones: [Drone] = [], orchestratorSeat: SessionSource? = nil, routerSeat: SessionSource? = nil) {
        let size = Self.canvasSize(size, children: children)
        centre = CGPoint(x: size.width / 2, y: size.height / 2)
        bounds = CGRect(origin: .zero, size: size).insetBy(dx: 14, dy: 14)
        let layout = CommandCentreCardLayout(size: size, count: min(Self.nodeLimit, targets.count))
        let commandY = centre.y - min(size.width, size.height) * 0.22
        orchestrator = CGPoint(x: centre.x, y: commandY)
        topNodeFrames = [orchestrator].map {
            CGRect(x: $0.x - Self.nodeRadius, y: $0.y - Self.nodeRadius,
                   width: Self.nodeRadius * 2, height: Self.nodeRadius * 2)
        }
        keepOuts = topNodeFrames.map { $0.insetBy(dx: -16, dy: -16) }
        var link = Path()
        link.move(to: CGPoint(x: centre.x, y: commandY + Self.nodeRadius))
        link.addLine(to: CGPoint(x: centre.x, y: centre.y - 48))
        commandLink = link
        outerRadius = layout.radius
        cardWidth = layout.cardSize.width
        cardHeight = layout.cardSize.height
        cardFrames = layout.frames
        points = layout.frames.map { CGPoint(x: $0.midX, y: $0.midY) }
        let centre = self.centre
        let keepOuts = self.keepOuts
        let bounds = self.bounds
        let routes = points.map { Route(from: centre, to: $0, keepOuts: keepOuts, bounds: bounds) }
        self.routes = routes
        routedIDs = Set(hops.compactMap(\.partyID))
        let ringPoints = (0..<360).map { step in
            let angle = Double(step) * .pi / 180
            return CGPoint(x: centre.x + cos(angle) * layout.radius, y: centre.y + sin(angle) * layout.radius)
        }
        let fixedParents = [(orchestratorSeat, orchestrator, CGFloat(28)), (routerSeat, centre, CGFloat(48))]
            .compactMap { source, point, radius -> (SessionSource, CGRect)? in
                guard let source, children[source.id]?.isEmpty == false else { return nil }
                return (source, CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            }
        satellites = CommandCentreSatellite.layout(targets: Array(targets.prefix(cardFrames.count)) + fixedParents.map { $0.0 }, children: children,
            cards: cardFrames + fixedParents.map { $0.1 },
            routes: routes + fixedParents.map { Route(from: centre, to: CGPoint(x: $0.1.midX, y: $0.1.midY)) }, pathPoints: ringPoints, keepOuts: keepOuts + [
                CGRect(x: centre.x - 88, y: centre.y - 88, width: 176, height: 176),
                CommandCentreCardLayout.controlFrame(size: size, expanded: true)],
            bounds: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, bounds.height - 16)),
            droneSessions: Set(drones.compactMap(\.sessionID)))
        var packets: [Packet] = []
        // Ambient packets are illustrative; real messages are one-shot events.
        for (index, route) in routes.enumerated() {
            packets.append(Packet(route: route, offset: Double(index) * 0.17, incoming: index % 2 == 1, real: false))
        }
        for (index, satellite) in satellites.enumerated() {
            // Both directions share one short parent/child connection.
            packets.append(Packet(route: satellite.route, offset: Double(index) * 0.23, incoming: false, real: false))
            packets.append(Packet(route: satellite.route, offset: Double(index) * 0.23 + 0.5, incoming: true, real: false))
        }
        self.packets = Array(packets.prefix(Self.packetLimit))
        packetPool = packets
    }
    /// Rotate the bounded visible set so dense maps animate every connection.
    func ambientPackets(at time: TimeInterval, limit: Int) -> [Packet] {
        guard !packetPool.isEmpty else { return [] }
        let start = Int(max(0, time) / 2.4) * Self.packetLimit % packetPool.count
        return (0..<min(max(0, limit), packetPool.count)).map { packetPool[(start + $0) % packetPool.count] }
    }
    func cluster(sessionID: String?, targets: [SessionSource], count: Int, visibleCount: Int = 4) -> CommandCentreDroneCluster {
        let anchor: CGPoint
        if let sessionID, let satellite = satellites.first(where: { $0.sessionIDs.contains(sessionID) }) {
            return CommandCentreDroneCluster(anchor: satellite.point, count: count, visibleCount: visibleCount, satellite: true)
        } else if let sessionID, let index = targets.prefix(points.count).firstIndex(where: { $0.id == sessionID }) {
            anchor = CGPoint(x: cardFrames[index].midX, y: cardFrames[index].minY - 18)
        } else {
            anchor = CGPoint(x: centre.x, y: centre.y + 78)
        }
        return CommandCentreDroneCluster(anchor: anchor, count: count, visibleCount: visibleCount)
    }
    func flightRoute(to point: CGPoint) -> Route {
        Route(from: centre, to: point, keepOuts: keepOuts, bounds: bounds)
    }
}

struct CommandCentreConstellation: View {
    @ObservedObject private var inbox = AnswerInbox.shared
    @ObservedObject private var inboxSessions = LiveSessionStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    let snapshot: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    let visible: Bool
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
    @State private var healthFocusedSession: String?
    @State private var showsList = false
    @State private var highlighting = false
    @State private var highlightGeneration = UUID()
    @ObservedObject private var liveSessions = LiveSessionStore.shared
    @ObservedObject private var activity = CommandCentreActivityStore.shared
    private var playback: CommandCentrePlayback { activity.playback }

    var body: some View {
        let topology = CommandCentreSessionTopology(snapshot: snapshot, metadata: metadata)
        let targets = topology.targets
        let titles = CommandCentreTitles.labels(for: targets)
        let details = Dictionary((metadata.requestNodes + metadata.seatNodes).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        GeometryReader { proxy in
            let canvasSize = CommandCentreGeometry.canvasSize(proxy.size, children: topology.children)
            let geometry = CommandCentreGeometry(size: canvasSize, targets: targets, hops: snapshot.hops, children: topology.children, drones: metadata.drones, orchestratorSeat: snapshot.team, routerSeat: snapshot.seat)
            let unmappedChildren = topology.children.values.reduce(0) { $0 + $1.count } - geometry.satellites.reduce(0) { $0 + $1.sessionIDs.count }
            let flights = !visible || playback.flights.isEmpty ? metadata.drones.map { CommandCentrePlayback.Flight(drone: $0, started: -1) }
                : playback.activeFlights(at: playback.time(at: Date()))
            let swarm = CommandCentreSwarmLayout(geometry: geometry, targets: targets, flights: flights)
            let traffic = CommandCentreTrafficLayout(events: playback.events, geometry: geometry, targets: targets, swarm: swarm)
            ScrollViewReader { healthProxy in
            ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topTrailing) {
                Canvas { context, _ in
                    let radius = geometry.outerRadius
                    context.stroke(Path(ellipseIn: CGRect(x: geometry.centre.x - radius, y: geometry.centre.y - radius, width: radius * 2, height: radius * 2)), with: .color(DesignTokens.accent.opacity(0.1)), lineWidth: 1)
                    CommandCentreActivityRenderer.connection(geometry.commandLink, context: &context, real: true)
                    for (index, route) in geometry.routes.enumerated() {
                        CommandCentreActivityRenderer.connection(route.path, context: &context, real: geometry.routedIDs.contains(targets[index].id))
                    }
                    for satellite in geometry.satellites {
                        CommandCentreActivityRenderer.connection(satellite.route.path, context: &context,
                            real: !geometry.routedIDs.isDisjoint(with: satellite.sessionIDs))
                    }
                }.accessibilityHidden(true)
                let now = Date()
                let time = playback.time(at: now)
                let remaining = max(playback.events.map { $0.started + 1.2 - time }.max() ?? 0,
                    playback.flights.values.filter(\.returning).map { $0.started + CommandCentrePlayback.flightDuration - time }.max() ?? 0)
                let active = visible && (!reduceMotion || highlighting) && (!metadata.drones.isEmpty || remaining > 0)
                TimelineView(VisibilityTimelineSchedule(active: active, interval: 1.0 / 12,
                    until: metadata.drones.isEmpty ? now.addingTimeInterval(max(0, remaining)) : nil)) { timeline in
                    ZStack {
                        satelliteNodes(geometry, details: details, time: playback.time(at: timeline.date))
                        Canvas { context, _ in
                            let time = playback.time(at: timeline.date)
                            let orbitTime = reduceMotion ? 0 : time
                            let orbitRadius: CGFloat = 48 * 1.6
                            var core = context
                            core.translateBy(x: geometry.centre.x, y: geometry.centre.y)
                            core.rotate(by: .degrees(orbitTime.truncatingRemainder(dividingBy: 60) * 6))
                            core.stroke(Path(ellipseIn: CGRect(x: -orbitRadius, y: -orbitRadius, width: orbitRadius * 2, height: orbitRadius * 2)), with: .color(DesignTokens.accent.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [3, 7]))
                            let glowRadius: CGFloat = 48 * 2.5
                            context.fill(Path(ellipseIn: CGRect(x: geometry.centre.x - glowRadius, y: geometry.centre.y - glowRadius, width: glowRadius * 2, height: glowRadius * 2)), with: .radialGradient(Gradient(colors: [DesignTokens.accent.opacity(0.24), .clear]), center: geometry.centre, startRadius: 20, endRadius: glowRadius))
                            if !reduceMotion {
                                for packet in geometry.ambientPackets(at: time, limit: CommandCentreGeometry.packetLimit - traffic.activeCount(at: time)) {
                                    let phase = (time / 2.4 + packet.offset).truncatingRemainder(dividingBy: 1)
                                    let point = packet.route.point(packet.incoming ? 1 - phase : phase)
                                    let diameter: CGFloat = 7
                                    let previous = packet.route.point(packet.incoming ? min(1, 1 - phase + 0.01) : max(0, phase - 0.01))
                                    let dx = previous.x - point.x, dy = previous.y - point.y
                                    let length = max(0.001, hypot(dx, dy))
                                    var trail = Path()
                                    trail.move(to: point)
                                    trail.addLine(to: CGPoint(x: point.x + dx / length * 12, y: point.y + dy / length * 12))
                                    context.stroke(trail, with: .color(DesignTokens.accent.opacity(0.55)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                    context.fill(Path(ellipseIn: CGRect(x: point.x - diameter/2, y: point.y - diameter/2, width: diameter, height: diameter)), with: .color(DesignTokens.accent.opacity(packet.real ? 1 : 0.7)))
                                }
                            }
                            CommandCentreActivityRenderer.draw(context: &context, geometry: geometry, swarm: swarm,
                                                     traffic: traffic, time: time, reduceMotion: reduceMotion)
                        }
                        .accessibilityHidden(true).allowsHitTesting(false)
                        ForEach(swarm.sprites, id: \.flight.drone.id) { sprite in
                            FaceView(category: DroneRegistry.assignedCategory(id: sprite.flight.drone.id, explicit: sprite.flight.drone.category), size: DesignTokens.FaceSize.nearest(sprite.diameter))
                                .position(sprite.position(at: playback.time(at: timeline.date), reduceMotion: reduceMotion))
                                .opacity(sprite.opacity(at: playback.time(at: timeline.date), reduceMotion: reduceMotion))
                                .allowsHitTesting(false)
                        }
                    }
                }.zIndex(1)
                CommandCentreMark(size: 96)
                    .position(geometry.centre).zIndex(2)
                ForEach(Array(targets.prefix(geometry.points.count).enumerated()), id: \.element.id) { index, source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.openRef) } } label: {
                        CommandCentreSessionCard(source: cardSource(source), status: source.status ?? status(details[source.id]),
                                       size: CGSize(width: geometry.cardWidth, height: geometry.cardHeight), displayTitle: titles[source.id], clockActive: visible)
                    }.buttonStyle(GhostButtonStyle())
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(healthFocusedSession == source.id ? DesignTokens.accent : .clear, lineWidth: 3))
                        .id(source.id).position(geometry.points[index]).zIndex(2)
                        .accessibilityLabel(accessibilityLabel(source))
                }
                seat("Orchestrator", drone: "pulsar").position(geometry.orchestrator).zIndex(10)
                VStack(alignment: .trailing, spacing: 8) {
                    CommandCentreListControl(expanded: showsList) { showsList.toggle() }
                    if targets.count > geometry.points.count {
                        Button("+\(targets.count - geometry.points.count) more") { showsList = true }.buttonStyle(SecondaryButtonStyle())
                    }
                    if unmappedChildren > 0 {
                        Button("+\(unmappedChildren) sub-sessions") { showsList = true }.buttonStyle(SecondaryButtonStyle())
                    }
                    if showsList || voiceOver { routingList(targets.flatMap { [$0] + (topology.children[$0.id] ?? []) } + [snapshot.team?.id, snapshot.seat?.id].compactMap { $0 }.flatMap { topology.children[$0] ?? [] }, details: details).frame(width: min(320, proxy.size.width - 32), height: min(440, proxy.size.height - 96)) }
                }.fixedSize(horizontal: true, vertical: false)
                    .padding(CommandCentreCardLayout.edgeInset).zIndex(20)
            }.frame(width: canvasSize.width, height: canvasSize.height, alignment: .topTrailing)
            }.defaultScrollAnchor(.center)
            .onReceive(NotificationCenter.default.publisher(for: SystemHealthModel.focusSession)) { note in
                guard let id = note.object as? String else { return }
                healthFocusedSession = id; showsList = true
                healthProxy.scrollTo(id, anchor: .center)
            }
            }
        }.background(DesignTokens.surfaceAlt)
        .overlay(alignment: .bottomLeading) {
            Text(snapshot.countLabel + " · " + liveSessions.freshnessLabel)
                .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(DesignTokens.surfaceAlt).allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Session map").font(.headline)
                if snapshot.sources.isEmpty { Text("No active sessions").font(.caption).foregroundStyle(.secondary) }
                if let error = liveSessions.readerError {
                    LiveReaderBanner(error: error, freshness: liveSessions.freshnessLabel) { liveSessions.retry() }
                }
            }.padding(12)
        }
        .onAppear {
            activity.playback.setVisible(visible, at: Date())
            syncPlayback()
        }
        .onDisappear { activity.playback.setVisible(false, at: Date()) }
        .onChange(of: visible) { _, value in activity.playback.setVisible(value, at: Date()); syncPlayback() }
        .onChange(of: metadata.drones) { syncPlayback() }
        .onChange(of: snapshot.hops) { syncPlayback() }
        .task(id: reduceMotion && visible ? playback.events.last?.hop.id : nil) {
            let generation = UUID()
            highlightGeneration = generation
            highlighting = false
            guard reduceMotion && visible, let event = playback.events.last else { return }
            let remaining = 0.5 - (playback.time(at: Date()) - event.started)
            guard remaining > 0 else { return }
            highlighting = true
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
                guard highlightGeneration == generation else { return }
                highlighting = false
            }
        }
    }
    private func satelliteNodes(_ geometry: CommandCentreGeometry, details: [String: AgentNode], time: TimeInterval) -> some View {
        ForEach(geometry.satellites) { satellite in
            Button {
                if satellite.overflow > 0 { showsList = true }
                else if let node = details[satellite.source.id] { open(node) }
                else { SessionLink.open(satellite.source.openRef) }
            } label: {
                FaceView(category: satellite.source.droneCategory ?? DroneRegistry.assignedCategory(id: satellite.source.id, title: satellite.source.label), size: 32)
                    .overlay { if satellite.overflow > 0 { Text("+\(satellite.overflow)").font(.system(size: 9, weight: .semibold)).padding(2).background(DesignTokens.cardSurface, in: Capsule()) } }
            }.buttonStyle(GhostButtonStyle()).position(satellite.position(at: time, reduceMotion: reduceMotion))
                .help(satellite.title).accessibilityLabel(satellite.title + ". " + droneNames(sessionID: satellite.source.id))
        }
    }
    private func syncPlayback() {
        activity.playback.sync(drones: metadata.drones, hops: snapshot.hops, at: Date())
    }
    private func droneNames(sessionID: String?) -> String {
        let names = metadata.activeDrones(sessionID: sessionID).map(\.name)
        return names.isEmpty ? "No active drones" : "Drones: " + names.joined(separator: ", ")
    }
    private func cardSource(_ source: SessionSource) -> SessionSource {
        var resolved = source
        if let stored = metadata.source(for: source.id) {
            if resolved.section == nil { resolved.section = stored.section }
            if resolved.sectionColor == nil { resolved.sectionColor = stored.sectionColor }
        }
        return resolved
    }
    private func status(_ node: AgentNode?) -> String {
        guard let node else { return "Status unavailable" }
        return node.statusDetail.isEmpty ? node.state.label : node.statusDetail
    }
    private func seat(_ title: String, drone: String) -> some View {
        DroneFace(category: drone, size: 56)
            .overlay(alignment: .top) { Text(title).pulsarText(.label).foregroundStyle(droneColor(for: drone)).fixedSize().offset(y: -22) }
    }
    private func sessionActivity(_ source: SessionSource) -> LiveSession.Activity {
        inboxSessions.presentation(for: source, now: Date(), waitingOnYou: inbox.snapshot.waiting(local: source.id,
            cli: inboxSessions.snapshot.sessions.first(where: { $0.id == source.id })?.cliSessionId ?? source.id)).activity
    }
    private func accessibilityLabel(_ source: SessionSource) -> String {
        let presentation = inboxSessions.presentation(for: source, now: Date())
        let age = presentation.activity == .stale ? " \(presentation.timeLabel(now: Date()))." : ""
        return "Open details for \(source.label). \(sessionActivity(source).rawValue)." + age + " \(droneNames(sessionID: source.id))"
    }
    private func hopLabel(_ hop: RoutingHop) -> String {
        let direction = hop.kind == .incoming ? "From session · " : "To session · "
        return direction + hop.timestamp.formatted(date: .omitted, time: .shortened)
    }
    private func routingList(_ targets: [SessionSource], details: [String: AgentNode]) -> some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(droneNames(sessionID: nil)).pulsarText(.body)
                if targets.isEmpty { Text("No active sessions").pulsarText(.body) }
                ForEach(targets, id: \.id) { source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.openRef) } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.label).pulsarText(.title).lineLimit(2)
                            AccountNameTag(name: source.account)
                            if sessionActivity(source) == .waiting { WaitingOnYou() }
                            else { Text(sessionActivity(source) == .stale ? "Stale" : source.status ?? status(details[source.id])).pulsarText(.body) }
                            if sessionActivity(source) == .stale {
                                MinuteTimelineText(active: visible) { now in inboxSessions.presentation(for: source, now: now).timeLabel(now: now) }.pulsarText(.label)
                            }
                            Text(droneNames(sessionID: source.id)).pulsarText(.label)
                            if let hop = snapshot.hops.first(where: { $0.partyID == source.id }) {
                                Text(hopLabel(hop)).pulsarText(.label)
                            } else if let node = details[source.id] {
                                Text("Last activity " + Date(timeIntervalSince1970: node.lastActivityAt / 1000).formatted(date: .abbreviated, time: .shortened)).pulsarText(.label)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(GhostButtonStyle()).id(source.id)
                        .background(healthFocusedSession == source.id ? DesignTokens.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel(accessibilityLabel(source))
                }
            }.padding(16)
        }.background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
            .onAppear { if let id = healthFocusedSession { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: healthFocusedSession) { _, id in if let id { proxy.scrollTo(id, anchor: .center) } }
        }
    }
}

/// A fixed content width prevents SwiftUI from compressing “List” in the canvas overlay.
struct CommandCentreListControl: View {
    let expanded: Bool
    var action: () -> Void
    var body: some View {
        Button(expanded ? "Hide list" : "List", action: action)
            .buttonStyle(SecondaryButtonStyle(selected: expanded))
            .fixedSize()
            .frame(width: expanded ? 104 : 76, height: 32)
    }
}

struct CommandCentreSessionCard: View {
    @ObservedObject private var inbox = AnswerInbox.shared
    @ObservedObject private var inboxSessions = LiveSessionStore.shared
    let source: SessionSource
    let status: String
    let size: CGSize
    var displayTitle: String? = nil
    var clockActive = false

    private var activity: LiveSession.Activity {
        inboxSessions.presentation(for: source, now: Date(), waitingOnYou: inbox.snapshot.waiting(local: source.id,
            cli: inboxSessions.snapshot.sessions.first(where: { $0.id == source.id })?.cliSessionId ?? source.id)).activity
    }
    private var needsYou: Bool { activity == .waiting }

    var sectionName: String? {
        source.section.flatMap { ["Session", "Sessions", "Other sessions", ""].contains($0) ? nil : $0 }
    }
    var sectionEmoji: String? {
        guard let sectionName else { return nil }
        if let emoji = source.sectionEmoji, !emoji.isEmpty { return emoji }
        guard let first = sectionName.first,
              first.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F }) else { return nil }
        return String(first)
    }
    var sectionAccent: Color? {
        guard let sectionName else { return nil }
        if let hex = source.sectionColor, let color = Color(hex: hex) { return color }
        // Sections without a configured colour keep a stable identity across launches.
        let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .green]
        let hash = sectionName.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[hash]
    }
    var body: some View {
        HStack(spacing: 6) {
            FaceView(category: source.droneCategory ?? DroneRegistry.assignedCategory(id: source.id, title: source.label), size: source.id.contains("/agent-") ? 24 : 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle ?? source.label).pulsarText(.title).lineLimit(2).truncationMode(.tail)
                AccountNameTag(name: source.account)
                let route = inboxSessions.snapshot.sessions.first { $0.id == source.id || $0.cliSessionId == source.id }?.routeLine ?? "Model unknown: route not recorded"
                Text(route).font(.caption2).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).help(route)
                if source.isHeadless { HeadlessSessionTag() }
                if needsYou { WaitingOnYou() } else {
                    Label(activity.rawValue, systemImage: activity.symbol)
                        .pulsarText(.label).foregroundStyle(activity == .stale ? DesignTokens.warning : DesignTokens.textSecondary).lineLimit(1)
                        .accessibilityLabel(activity.rawValue)
                        .help(status)
                }
                MinuteTimelineText(active: clockActive) { now in inboxSessions.presentation(for: source, now: now).timeLabel(now: now) }
                    .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).frame(width: size.width, height: size.height)
        .background(DesignTokens.cardSurface)
        .background(DesignTokens.surfaceAlt) // Keep routes and packets behind the card opaque.
        .overlay(alignment: .leading) {
            if let accent = sectionAccent { Rectangle().fill(accent).frame(width: 3) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(needsYou ? DesignTokens.warning : DesignTokens.border))
    }
}

/// Remove shared leading text so compact cards begin with the distinguishing work.
/// Full titles remain available in accessibility labels and the session list.
enum CommandCentreTitles {
    static func labels(for sources: [SessionSource]) -> [String: String] {
        var labels: [String: String] = [:]
        let ordered = sources.sorted { $0.id < $1.id }
        for source in ordered {
            let words = source.label.split(whereSeparator: { $0.isWhitespace })
            var shared = 0
            for other in ordered where other.id != source.id && other.label != source.label {
                let otherWords = other.label.split(whereSeparator: { $0.isWhitespace })
                let prefix = zip(words, otherWords).prefix { pair in pair.0 == pair.1 }.count
                guard prefix < words.count else { continue }
                shared = max(shared, prefix)
            }
            let suffix = words.dropFirst(shared).joined(separator: " ")
            // Duplicate real titles remain real titles. Ordinal prefixes made
            // anonymous helper nodes look like named desktop sessions.
            labels[source.id] = shared > 0 && source.label.count > 24 ? "…" + suffix : source.label
        }
        // Different projects can shorten to the same task suffix. Restore the
        // differing context before SwiftUI truncates the tail of either card.
        for group in Dictionary(grouping: ordered, by: { labels[$0.id] ?? $0.label }).values where group.count > 1 {
            guard let first = group.first, Set(group.map(\.label)).count > 1 else { continue }
            let common = group.dropFirst().reduce(Array(first.label)) { prefix, source in
                Array(zip(prefix, source.label).prefix { pair in pair.0 == pair.1 }.map { $0.0 })
            }.count
            for source in group {
                let context = source.label.dropFirst(common).split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? source.label
                labels[source.id] = context + " · " + (labels[source.id] ?? source.label)
            }
        }
        return labels
    }
}
