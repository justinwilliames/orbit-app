import AppKit
import SwiftUI

/// Prepared when membership/size changes, outside the animation clock.
struct MapGeometry {
    struct Route {
        let from: CGPoint
        let to: CGPoint
        let control: CGPoint
        let path: Path
        init(from: CGPoint, to: CGPoint) {
            self.from = from; self.to = to
            let dx = to.x - from.x, dy = to.y - from.y
            control = CGPoint(x: (from.x + to.x) / 2 - dy * 0.16, y: (from.y + to.y) / 2 + dx * 0.16)
            var path = Path(); path.move(to: from); path.addQuadCurve(to: to, control: control)
            self.path = path
        }
        func point(_ t: Double) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u*u*from.x + 2*u*t*control.x + t*t*to.x,
                           y: u*u*from.y + 2*u*t*control.y + t*t*to.y)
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
    let points: [CGPoint]
    let routes: [Route]
    let packets: [Packet]
    let outerRadius: CGFloat
    let cardWidth: CGFloat

    init(size: CGSize, targets: [SessionSource], hops: [RoutingHop]) {
        centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) / 2
        let inner = radius * 0.3
        let outer = radius * 0.7
        func orbit(_ angle: Double, _ radius: CGFloat) -> CGPoint {
            CGPoint(x: size.width / 2 + cos(angle * .pi / 180) * radius,
                    y: size.height / 2 + sin(angle * .pi / 180) * radius)
        }
        user = orbit(200, inner)
        orchestrator = orbit(160, inner)
        outerRadius = outer
        cardWidth = 260
        var count = min(Self.nodeLimit, targets.count)
        func positions(_ count: Int) -> [CGPoint] {
            (0..<count).map { index in
                let singleAngle: Double = size.width / 2 + outer + 150 <= size.width ? 0 : -60
                return orbit(count == 1 ? singleAngle : -60 + 120 * Double(index) / Double(count - 1), outer)
            }
        }
        var arranged = positions(count)
        while count > 1 {
            let boxes = arranged.map { CGRect(x: $0.x - 136, y: $0.y - 46, width: 272, height: 92) }
            let collision = boxes.enumerated().contains { index, box in
                box.minX < 20 || box.maxX > size.width - 20 || boxes.prefix(index).contains { $0.intersects(box) }
            }
            if !collision { break }
            count -= 1
            arranged = positions(count)
        }
        points = arranged
        let centre = self.centre
        routes = [Route(from: user, to: centre), Route(from: orchestrator, to: centre)]
            + points.map { Route(from: centre, to: $0) }
        let weights = Dictionary(grouping: hops.compactMap(\.partyID), by: { $0 }).mapValues(\.count)
        var packets: [Packet] = []
        // Always-on illustrative stream is an explicit owner decision. Real hops add weight.
        for (index, route) in routes.enumerated() {
            packets.append(Packet(route: route, offset: Double(index) * 0.17, incoming: index % 2 == 1, real: false))
        }
        for (index, source) in targets.prefix(count).enumerated() {
            for slot in 0..<min(3, weights[source.id] ?? 0) where packets.count < Self.packetLimit {
                packets.append(Packet(route: routes[index + 2], offset: Double(slot + 1) * 0.24,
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
                seat("Command Centre", drone: "atlas").position(geometry.centre)
                seat("Orchestrator", drone: "pulsar").position(geometry.orchestrator)
                Image(systemName: "person.crop.circle.fill").font(.system(size: 56)).foregroundStyle(DesignTokens.accentText)
                    .overlay(alignment: .top) { Text("You").pulsarText(.label).offset(y: -22) }
                    .position(geometry.user)
                ForEach(Array(targets.prefix(geometry.points.count).enumerated()), id: \.element.id) { index, source in
                    Button { if let node = details[source.id] { open(node) } else { SessionLink.open(source.id) } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(source.label).pulsarText(.title).lineLimit(2)
                            Text(status(details[source.id])).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                        }.frame(width: geometry.cardWidth - 24, alignment: .leading).padding(12)
                            .background(DesignTokens.cardSurface, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DesignTokens.border))
                    }.buttonStyle(.plain).position(geometry.points[index])
                        .accessibilityLabel("Open details for " + source.label)
                }
                VStack(alignment: .trailing, spacing: 8) {
                    Button(showsList ? "Hide list" : "List") { showsList.toggle() }.buttonStyle(SecondaryButtonStyle(selected: showsList))
                    if targets.count > geometry.points.count {
                        Button("+\(targets.count - geometry.points.count) more") { showsList = true }.buttonStyle(SecondaryButtonStyle())
                    }
                    if showsList || voiceOver { routingList(targets, details: details).frame(width: min(320, proxy.size.width - 32), height: min(440, proxy.size.height - 96)) }
                }.padding(16)
                VStack {
                    Spacer()
                    HStack {
                        Text(snapshot.reason.map { "Routing history unavailable: " + $0 } ?? "Illustrative stream · recent hops add weight")
                            .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                        Spacer()
                    }
                }.padding(.horizontal, 20).padding(.bottom, 44).allowsHitTesting(false)
            }
        }.background(DesignTokens.surfaceAlt)
    }
    private func status(_ node: AgentNode?) -> String {
        guard let node else { return "Status unavailable" }
        return node.statusDetail.isEmpty ? node.state.label : node.statusDetail
    }
    private func seat(_ title: String, drone: String) -> some View {
        DroneFace(category: drone, size: title == "Command Centre" ? 96 : 56)
            .overlay(alignment: .bottom) { Text(title).pulsarText(.label).fixedSize().offset(y: title == "Command Centre" ? 24 : 32) }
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
