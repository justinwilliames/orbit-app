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

    /// Keep the canvas inside its module; dense trees use the readable list instead.
    static func canvasSize(_ viewport: CGSize, children: [String: [SessionSource]]) -> CGSize {
        viewport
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

/// Compatibility entry point for fixtures and callers; the module uses the same renderer.
struct CommandCentreConstellation: View {
    let snapshot: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    let visible: Bool
    var open: (AgentNode) -> Void = { SessionLink.open($0) }
    var body: some View { LiveMapView(flow: snapshot, metadata: metadata, visible: visible, open: open) }
}

/// A fixed content width prevents SwiftUI from compressing “List” in the canvas overlay.
struct CommandCentreListControl: View {
    let expanded: Bool
    var action: () -> Void
    var body: some View {
        EventButton(id: "CommandCentreConstellation.action", surface: "CommandCentreConstellation", expanded ? "Hide list" : "List", action: action)
            .buttonStyle(SecondaryButtonStyle(selected: expanded))
            .fixedSize()
            .frame(width: expanded ? 104 : 76, height: 32)
    }
}

struct CommandCentreSessionCard: View {
    @ObservedObject private var workLog = WorkLogStore.shared
    @WindowObservedObject private var inboxSessions = LiveSessionStore.shared
    let source: SessionSource
    let status: String
    let size: CGSize
    var displayTitle: String? = nil
    var clockActive = false

    private var row: LiveSession? { inboxSessions.snapshot.sessions.first { $0.id == source.id || $0.cliSessionId == source.id } }
    private var activity: LiveSession.Activity {
        let waiting = UserWaits(log: workLog.log, sessions: inboxSessions.snapshot.sessions).sessionIDs
        if let row {
            return inboxSessions.presentation(for: row, now: Date(), waitingOnYou: waiting.contains(row.id)).activity
        }
        return inboxSessions.presentation(for: source, now: Date(), waitingOnYou: waiting.contains(source.id)).activity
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
        return droneColor(for: DroneRegistry.assignedCategory(id: sectionName))
    }
    var body: some View {
        HStack(spacing: 6) {
            FaceView(category: source.droneCategory ?? DroneRegistry.assignedCategory(id: source.id, title: source.label), size: source.id.contains("/agent-") ? 24 : 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(UserFacingText.line(displayTitle ?? source.label)).pulsarText(.title).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                AccountNameTag(name: source.account)
                if let route = row?.routeLine {
                    Text(UserFacingText.line(route)).font(.caption2).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).help(UserFacingText.line(route))
                }
                if source.isHeadless { HeadlessSessionTag() }
                if needsYou { WaitingOnYou() } else {
                    Label(activity.rawValue, systemImage: activity.symbol)
                        .pulsarText(.label).foregroundStyle(activity == .stale ? DesignTokens.warning : DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(activity.rawValue)
                        .help(UserFacingText.line(row?.activityLine(activity, now: Date()) ?? activity.rawValue))
                    if activity == .working, let row {
                        Text(UserFacingText.line(row.activityLine(activity, now: Date()))).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                    }
                }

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
        Dictionary(sources.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
    }
}
