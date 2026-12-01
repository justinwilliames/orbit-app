import AppKit
import SwiftUI
@testable import Pulsar

/// Frozen pre-lane renderer, only for reproducible before/after review captures.
struct LiveMapBaselineFixture: View {
    @ObservedObject private var inbox = AnswerInbox.shared
    @ObservedObject private var inboxSessions = LiveSessionStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    let snapshot: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    let visible: Bool
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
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
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible || (reduceMotion && !highlighting))) { timeline in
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
                CommandCentreMark(size: 96, animated: visible && !reduceMotion)
                    .position(geometry.centre).zIndex(2)
                ForEach(Array(targets.prefix(geometry.points.count).enumerated()), id: \.element.id) { index, source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.openRef) } } label: {
                        CommandCentreSessionCard(source: cardSource(source), status: source.status ?? status(details[source.id]),
                                       size: CGSize(width: geometry.cardWidth, height: geometry.cardHeight), displayTitle: titles[source.id])
                    }.buttonStyle(GhostButtonStyle()).position(geometry.points[index]).zIndex(2)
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
                VStack {
                    Spacer()
                    HStack {
                        Text(snapshot.countLabel + " · " + liveSessions.freshnessLabel)
                            .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                        Spacer()
                    }
                }.padding(.horizontal, 20).padding(.bottom, 12).allowsHitTesting(false)
            }.frame(width: canvasSize.width, height: canvasSize.height, alignment: .topTrailing)
            }.defaultScrollAnchor(.center)
        }.background(DesignTokens.surfaceAlt)
        .overlay(alignment: .topLeading) {
            if let error = liveSessions.readerError {
                LiveReaderBanner(error: error, freshness: liveSessions.freshnessLabel) { liveSessions.retry() }
            }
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
        source.activity.resolving(waitingOnYou: inbox.snapshot.waiting(local: source.id,
            cli: inboxSessions.snapshot.sessions.first(where: { $0.id == source.id })?.cliSessionId ?? source.id))
    }
    private func accessibilityLabel(_ source: SessionSource) -> String {
        "Open details for \(source.label). \(sessionActivity(source).rawValue). \(droneNames(sessionID: source.id))"
    }
    private func hopLabel(_ hop: RoutingHop) -> String {
        let direction = hop.kind == .incoming ? "From session · " : "To session · "
        return direction + hop.timestamp.formatted(date: .omitted, time: .shortened)
    }
    private func routingList(_ targets: [SessionSource], details: [String: AgentNode]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(droneNames(sessionID: nil)).pulsarText(.body)
                if targets.isEmpty { Text("No active sessions").pulsarText(.body) }
                ForEach(targets, id: \.id) { source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.openRef) } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.label).pulsarText(.title).lineLimit(2)
                            if sessionActivity(source) == .waiting { WaitingOnYou() }
                            else { Text(source.status ?? status(details[source.id])).pulsarText(.body) }
                            Text(droneNames(sessionID: source.id)).pulsarText(.label)
                            if let hop = snapshot.hops.first(where: { $0.partyID == source.id }) {
                                Text(hopLabel(hop)).pulsarText(.label)
                            } else if let node = details[source.id] {
                                Text("Last activity " + Date(timeIntervalSince1970: node.lastActivityAt / 1000).formatted(date: .abbreviated, time: .shortened)).pulsarText(.label)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(GhostButtonStyle()).accessibilityLabel(accessibilityLabel(source))
                }
            }.padding(16)
        }.background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
    }
}

