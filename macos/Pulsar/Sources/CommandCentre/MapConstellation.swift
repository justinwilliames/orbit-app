import AppKit
import SwiftUI

/// Prepared when membership/size changes, outside the animation clock.
struct MapGeometry {
    struct Route {
        let from: CGPoint
        let to: CGPoint
        let control1: CGPoint
        let control2: CGPoint
        let path: Path

        /// Shared by routes and their packets/comets; future flights use this planner too.
        /// Leave the core sideways/downward, then bend around the command keep-outs.
        init(from: CGPoint, to: CGPoint, keepOuts: [CGRect]) {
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
    static let nodeLimit = 12
    static let packetLimit = 24
    let centre: CGPoint
    let user: CGPoint
    let orchestrator: CGPoint
    static let nodeRadius: CGFloat = 28
    static let keepOutRadius: CGFloat = nodeRadius + 16
    let commandLink: Path
    let topNodeFrames: [CGRect]
    let keepOuts: [CGRect]
    let points: [CGPoint]
    let routes: [Route]
    let packets: [Packet]
    let outerRadius: CGFloat
    let cardWidth: CGFloat
    let cardHeight: CGFloat

    init(size: CGSize, targets: [SessionSource], hops: [RoutingHop]) {
        centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let layout = MapCardLayout(size: size, count: min(Self.nodeLimit, targets.count))
        let commandY = centre.y - min(size.width, size.height) * 0.22
        user = CGPoint(x: centre.x - 56, y: commandY)
        orchestrator = CGPoint(x: centre.x + 56, y: commandY)
        topNodeFrames = [user, orchestrator].map {
            CGRect(x: $0.x - Self.nodeRadius, y: $0.y - Self.nodeRadius,
                   width: Self.nodeRadius * 2, height: Self.nodeRadius * 2)
        }
        keepOuts = topNodeFrames.map { $0.insetBy(dx: -16, dy: -16) }
        var link = Path()
        link.move(to: CGPoint(x: centre.x, y: commandY))
        link.addLine(to: CGPoint(x: centre.x, y: centre.y - 48))
        commandLink = link
        outerRadius = layout.radius
        cardWidth = layout.cardSize.width
        cardHeight = layout.cardSize.height
        points = layout.frames.map { CGPoint(x: $0.midX, y: $0.midY) }
        let count = points.count
        let centre = self.centre
        let keepOuts = self.keepOuts
        routes = points.map { Route(from: centre, to: $0, keepOuts: keepOuts) }
        let weights = Dictionary(grouping: hops.compactMap(\.partyID), by: { $0 }).mapValues(\.count)
        var packets: [Packet] = []
        // Always-on illustrative stream is an explicit owner decision. Real hops add weight.
        for (index, route) in routes.enumerated() {
            packets.append(Packet(route: route, offset: Double(index) * 0.17, incoming: index % 2 == 1, real: false))
        }
        for (index, source) in targets.prefix(count).enumerated() {
            for slot in 0..<min(3, weights[source.id] ?? 0) where packets.count < Self.packetLimit {
                packets.append(Packet(route: routes[index], offset: Double(slot + 1) * 0.24,
                                      incoming: hops.first { $0.partyID == source.id }?.kind == .incoming, real: true))
            }
        }
        self.packets = Array(packets.prefix(Self.packetLimit))
    }
}

struct MapConstellation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    let snapshot: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    let visible: Bool
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
    @State private var showsList = false

    var body: some View {
        let targets = snapshot.targets
        let details = Dictionary((metadata.requestNodes + metadata.seatNodes).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        GeometryReader { proxy in
            let geometry = MapGeometry(size: proxy.size, targets: targets, hops: snapshot.hops)
            ZStack(alignment: .topTrailing) {
                Canvas { context, _ in
                    let radius = geometry.outerRadius
                    context.stroke(Path(ellipseIn: CGRect(x: geometry.centre.x - radius, y: geometry.centre.y - radius, width: radius * 2, height: radius * 2)), with: .color(DesignTokens.accent.opacity(0.1)), lineWidth: 1)
                    context.stroke(geometry.commandLink, with: .color(DesignTokens.border), lineWidth: 1)
                    for route in geometry.routes { context.stroke(route.path, with: .color(DesignTokens.border), lineWidth: 1) }
                }.accessibilityHidden(true)
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !visible || reduceMotion)) { timeline in
                    Canvas { context, _ in
                        let time = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
                        let orbitRadius: CGFloat = 48 * 1.6
                        var core = context
                        core.translateBy(x: geometry.centre.x, y: geometry.centre.y)
                        core.rotate(by: .degrees(time.truncatingRemainder(dividingBy: 60) * 6))
                        core.stroke(Path(ellipseIn: CGRect(x: -orbitRadius, y: -orbitRadius, width: orbitRadius * 2, height: orbitRadius * 2)), with: .color(DesignTokens.accent.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [3, 7]))
                        let glowRadius: CGFloat = 48 * 2.5
                        context.fill(Path(ellipseIn: CGRect(x: geometry.centre.x - glowRadius, y: geometry.centre.y - glowRadius, width: glowRadius * 2, height: glowRadius * 2)), with: .radialGradient(Gradient(colors: [DesignTokens.accent.opacity(0.24), .clear]), center: geometry.centre, startRadius: 20, endRadius: glowRadius))
                        if !reduceMotion {
                            for packet in geometry.packets {
                                let phase = (time / 2.4 + packet.offset).truncatingRemainder(dividingBy: 1)
                                let point = packet.route.point(packet.incoming ? 1 - phase : phase)
                                let diameter: CGFloat = 6
                                let previous = packet.route.point(packet.incoming ? min(1, 1 - phase + 0.01) : max(0, phase - 0.01))
                                let dx = previous.x - point.x, dy = previous.y - point.y
                                let length = max(0.001, hypot(dx, dy))
                                var trail = Path()
                                trail.move(to: point)
                                trail.addLine(to: CGPoint(x: point.x + dx / length * 12, y: point.y + dy / length * 12))
                                context.stroke(trail, with: .color(DesignTokens.accent.opacity(0.25)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                context.fill(Path(ellipseIn: CGRect(x: point.x - diameter/2, y: point.y - diameter/2, width: diameter, height: diameter)), with: .color(DesignTokens.accent.opacity(packet.real ? 0.9 : 0.45)))
                            }
                        }
                    }
                }.accessibilityHidden(true)
                CommandCentreMark(size: 96, animated: visible)
                    .overlay(alignment: .bottom) { Text("Command Centre").pulsarText(.label).fixedSize().offset(y: 24).accessibilityHidden(true) }
                    .position(geometry.centre)
                ForEach(Array(targets.prefix(geometry.points.count).enumerated()), id: \.element.id) { index, source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.id) } } label: {
                        MapSessionCard(source: cardSource(source), status: status(details[source.id]),
                                       size: CGSize(width: geometry.cardWidth, height: geometry.cardHeight))
                    }.buttonStyle(.plain).position(geometry.points[index])
                        .accessibilityLabel("Open details for " + source.label)
                }
                seat("Orchestrator", drone: "pulsar").position(geometry.orchestrator).zIndex(10)
                Image(systemName: "person.crop.circle.fill").font(.system(size: 56)).foregroundStyle(DesignTokens.accentText)
                    .overlay(alignment: .top) { Text("You").pulsarText(.label).offset(y: -22) }
                    .position(geometry.user).zIndex(10)
                VStack(alignment: .trailing, spacing: 8) {
                    MapListControl(expanded: showsList) { showsList.toggle() }
                    if targets.count > geometry.points.count {
                        Button("+\(targets.count - geometry.points.count) more") { showsList = true }.buttonStyle(SecondaryButtonStyle())
                    }
                    if showsList || voiceOver { routingList(targets, details: details).frame(width: min(320, proxy.size.width - 32), height: min(440, proxy.size.height - 96)) }
                }.fixedSize(horizontal: true, vertical: false)
                    .padding(MapCardLayout.edgeInset)
                VStack {
                    Spacer()
                    HStack {
                        Text(snapshot.reason.map { "Routing history unavailable: " + $0 } ?? "Illustrative stream · recent hops add weight")
                            .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                        Spacer()
                    }
                }.padding(.horizontal, 20).padding(.bottom, 44).allowsHitTesting(false)
            }.frame(width: proxy.size.width, height: proxy.size.height, alignment: .topTrailing)
        }.background(DesignTokens.surfaceAlt)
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
            .overlay(alignment: .bottom) { Text(title).pulsarText(.label).fixedSize().offset(y: 32) }
    }
    private func routingList(_ targets: [SessionSource], details: [String: AgentNode]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if targets.isEmpty { Text("No routed or running sessions").pulsarText(.body) }
                ForEach(targets, id: \.id) { source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.id) } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.label).pulsarText(.title).lineLimit(2)
                            Text(status(details[source.id])).pulsarText(.body)
                            if let hop = snapshot.hops.first(where: { $0.partyID == source.id }) {
                                Text((hop.kind == .incoming ? "From session · " : "To session · ") + hop.timestamp.formatted(date: .omitted, time: .shortened)).pulsarText(.label)
                            } else if let node = details[source.id] {
                                Text("Last activity " + Date(timeIntervalSince1970: node.lastActivityAt / 1000).formatted(date: .abbreviated, time: .shortened)).pulsarText(.label)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Open details for " + source.label)
                }
            }.padding(16)
        }.background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
    }
}

/// A fixed content width prevents SwiftUI from compressing “List” in the canvas overlay.
struct MapListControl: View {
    let expanded: Bool
    var action: () -> Void
    var body: some View {
        Button(expanded ? "Hide list" : "List", action: action)
            .buttonStyle(SecondaryButtonStyle(selected: expanded))
            .fixedSize()
            .frame(width: expanded ? 104 : 76, height: 32)
    }
}

struct MapSessionCard: View {
    let source: SessionSource
    let status: String
    let size: CGSize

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
            if let emoji = sectionEmoji {
                Text(emoji).font(.system(size: 12)).frame(width: 22, height: 22)
                    .background(DesignTokens.controlFill, in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityLabel(sectionName ?? "")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(source.label).pulsarText(.title).lineLimit(1).truncationMode(.tail)
                Text(status).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).frame(width: size.width, height: size.height)
        .background(DesignTokens.cardSurface)
        .background(DesignTokens.surfaceAlt) // Keep routes and packets behind the card opaque.
        .overlay(alignment: .leading) {
            if let accent = sectionAccent { Rectangle().fill(accent).frame(width: 3) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesignTokens.border))
    }
}
