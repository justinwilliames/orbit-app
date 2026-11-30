import AppKit
import SwiftUI

struct MapSession {
    var source: SessionSource
    var enteredAt: Date
    var leftAt: Date?
}
struct MapEvent {
    let hop: RoutingHop
    let began: Date
}

// Map-only values: design/spec/SPEC.md, Motion → Map (Orbit extension).
// Typography follows SPEC.md → Type; the light canvas is explicitly #FAFAFA.
private enum MapStyle {
    static let travel = 2.4
    static let reveal = 0.5
    static let pulse = 0.4
    static let title = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let lightCanvas = Color(red: 250.0 / 255, green: 250.0 / 255, blue: 250.0 / 255)

    // Invert Orbit's cubic-bezier(0.16, 1, 0.3, 1), then evaluate y.
    static func ease(_ progress: Double) -> Double {
        let x = min(1, max(0, progress))
        var low = 0.0, high = 1.0
        for _ in 0..<14 {
            let t = (low + high) / 2
            let value = 3 * (1 - t) * (1 - t) * t * 0.16 + 3 * (1 - t) * t * t * 0.3 + t * t * t
            if value < x { low = t } else { high = t }
        }
        return 1 - pow(1 - (low + high) / 2, 3)
    }
}

/// All nodes, text, paths and packets share one drawing surface and clock.
struct MapConstellation: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let snapshot: RoutingFlowSnapshot
    let metadata: AgentMapSnapshot
    let nodes: [MapSession]
    let events: [MapEvent]
    let drone: String
    let visible: Bool

    // Reuse PortraitView's frames and registry identity without its second clock.
    private var portrait: Image? {
        let category = DroneRegistry.drone(for: drone)?.category ?? "pulsar"
        let name = "\(PortraitView.frameSet(for: category))-mouth-0"
        if let image = NSImage(named: name) { return Image(nsImage: image) }
        if let url = Bundle.module.url(forResource: name, withExtension: "png"),
           let image = NSImage(contentsOf: url) { return Image(nsImage: image) }
        return nil
    }

    var body: some View {
        let portrait = portrait
        let details = Dictionary((metadata.allNodes + metadata.workloadNodes + metadata.seatNodes)
            .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        HStack(spacing: 0) {
            TimelineView(.animation(minimumInterval: 1.0 / 60,
                                    paused: !visible || reduceMotion)) { timeline in
                Canvas { context, size in
                    render(context, size: size, date: timeline.date, portrait: portrait, details: details)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)

            Divider()
            VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                Text("Active sessions (\(snapshot.targets.count))")
                    .font(MapStyle.title)
                    .padding([.horizontal, .top], DesignTokens.Space.md)
                if snapshot.targets.isEmpty {
                    Text("Nothing routed in the last 10 minutes.")
                        .font(MapStyle.body)
                        .foregroundStyle(DesignTokens.textSecondary)
                        .padding(.horizontal, DesignTokens.Space.md)
                    Spacer()
                } else {
                    List(snapshot.targets, id: \.id) { source in
                        VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                            Text(source.label).font(MapStyle.title)
                            if let section = source.section {
                                Text(section).font(MapStyle.body)
                                    .foregroundStyle(DesignTokens.textTertiary)
                            }
                            Text(details[source.id].flatMap { $0.detail.isEmpty ? nil : $0.detail } ?? "Working")
                                .font(MapStyle.body)
                                .foregroundStyle(DesignTokens.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    .listStyle(.plain)
                    .accessibilityLabel("Active sessions")
                }
            }
            .frame(width: 220)
        }
        .background(DesignTokens.surface)
    }

    private func render(_ context: GraphicsContext, size: CGSize, date: Date,
                        portrait: Image?, details: [String: AgentNode]) {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let bounds = CGRect(origin: .zero, size: size)
        context.fill(Path(bounds), with: .color(colorScheme == .dark ? DesignTokens.surface : MapStyle.lightCanvas))
        if colorScheme == .dark {
            context.fill(Path(bounds), with: .radialGradient(
                Gradient(colors: [DesignTokens.accent.opacity(0.035), .clear, .black.opacity(0.16)]),
                center: centre, startRadius: 0, endRadius: max(size.width, size.height) * 0.65))
        }
        let time = date.timeIntervalSinceReferenceDate
        let active = !snapshot.targets.isEmpty
        let recentHops = snapshot.hops.filter {
            let age = date.timeIntervalSince($0.timestamp)
            return age >= 0 && age < 600
        }
        // Ambient motion belongs to the core, independently of routing activity.
        // A cosine gives the four-second pulse a gentle ease at both extremes.
        let ambientTime = reduceMotion ? 0 : time
        let glow = 0.12 + 0.08 * (1 - cos(phase(ambientTime / 4) * 2 * .pi)) / 2
        context.fill(Path(ellipseIn: rect(centre, 210)), with: .radialGradient(
            Gradient(colors: [DesignTokens.accent.opacity(glow), .clear]),
            center: centre, startRadius: 12, endRadius: 105))
        if active {
            for factor: CGFloat in nodes.count > 6 ? [0.65, 1] : [1] {
                let rx = max(70, size.width / 2 - 105) * factor
                let ry = max(85, size.height / 2 - 110) * factor
                context.stroke(Path(ellipseIn: CGRect(x: centre.x - rx, y: centre.y - ry, width: rx * 2, height: ry * 2)),
                               with: .color(DesignTokens.border.opacity(0.35)), lineWidth: 0.5)
            }
            let user = CGPoint(x: max(28, centre.x * 0.2), y: centre.y - 27)
            let orchestrator = CGPoint(x: max(76, centre.x * 0.56), y: centre.y + 29)
            for (index, point) in [user, orchestrator].enumerated() {
                let route = Route(from: point, to: centre)
                context.stroke(route.path, with: .color(DesignTokens.border), lineWidth: 1)
                if !reduceMotion {
                    let count = min(4, recentHops.count)
                    for slot in 0..<count {
                        let progress = phase(time / MapStyle.travel + Double(slot) / Double(count) + Double(index) * 0.45)
                        packet(context, route: route, progress: progress, returning: false)
                        packet(context, route: route, progress: phase(progress + 0.5), returning: true)
                    }
                }
                fixedNode(context, at: point, title: index == 0 ? "You" : "Orchestrator", portrait: index == 0 ? nil : portrait)
            }
        }
        for (index, node) in nodes.enumerated() {
            let opacity = reduceMotion ? (node.leftAt == nil ? 1.0 : 0.0)
                : node.leftAt.map { 1 - MapStyle.ease(date.timeIntervalSince($0) / MapStyle.reveal) }
                    ?? MapStyle.ease(date.timeIntervalSince(node.enteredAt) / MapStyle.reveal)
            guard opacity > 0.001 else { continue }
            let point = position(index, count: nodes.count, size: size, centre: centre)
            let width = min(176, max(92, size.width * 0.24))
            let endpoint = CGPoint(x: point.x + (point.x >= centre.x ? -width / 2 : width / 2), y: point.y)
            let route = Route(from: centre, to: endpoint)
            var layer = context
            layer.opacity = opacity
            layer.stroke(route.path, with: .color(DesignTokens.border), lineWidth: 1)
            if !reduceMotion && node.leftAt == nil {
                layer.stroke(route.path, with: .color(DesignTokens.accent.opacity(0.3)), lineWidth: 1)
                let count = min(4, recentHops.filter { $0.partyID == node.source.id }.count)
                for slot in 0..<count {
                    let p = phase(time / MapStyle.travel + Double(slot) / Double(count) + Double(index) * 0.13)
                    packet(layer, route: route, progress: p, returning: false)
                    packet(layer, route: route, progress: phase(p + 0.5), returning: true)
                }
                for event in events where event.hop.partyID == node.source.id
                    && recentHops.contains(where: { $0.id == event.hop.id }) {
                    let elapsed = date.timeIntervalSince(event.began)
                    if elapsed >= 0 && elapsed < MapStyle.travel {
                        packet(layer, route: route, progress: elapsed / MapStyle.travel,
                               returning: event.hop.kind == .incoming, real: true)
                    }
                    let pulse = (elapsed - MapStyle.travel) / MapStyle.pulse
                    if pulse >= 0 && pulse < 1 {
                        let receiver = event.hop.kind == .incoming ? centre : endpoint
                        layer.stroke(Path(ellipseIn: rect(receiver, 18 + pulse * 32)),
                                     with: .color(DesignTokens.accent.opacity(1 - pulse)), lineWidth: 1)
                    }
                }
            }
            card(layer, node: node, detail: details[node.source.id]?.detail, at: point, width: width, scale: 0.94 + 0.06 * opacity)
        }
        context.fill(Path(ellipseIn: rect(centre, 56)), with: .color(DesignTokens.surface))
        if let portrait {
            var clipped = context
            clipped.clip(to: Path(ellipseIn: rect(centre, 56)))
            clipped.draw(portrait, in: rect(centre, 56))
        } else {
            label(context, "C", at: centre, font: MapStyle.title, color: DesignTokens.accent)
        }
        context.stroke(Path(ellipseIn: rect(centre, 56)), with: .color(DesignTokens.accent.opacity(0.4)), lineWidth: 1)
        var rotating = context
        rotating.translateBy(x: centre.x, y: centre.y)
        rotating.rotate(by: .degrees(phase(ambientTime / 60) * 360))
        rotating.stroke(Path(ellipseIn: rect(.zero, 72)), with: .color(DesignTokens.accent.opacity(0.5)),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [2, 7]))
        // These faint particles stay on the core's own ring; they never imply a hop.
        for slot in 0..<3 {
            let angle = (phase(ambientTime / 24 + Double(slot) / 3) * 2 * .pi)
            let point = CGPoint(x: centre.x + cos(angle) * 36,
                                y: centre.y + sin(angle) * 36)
            context.fill(Path(ellipseIn: rect(point, 3)),
                         with: .color(DesignTokens.accent.opacity(0.25)))
        }
        label(context, "Command Centre", at: CGPoint(x: centre.x, y: centre.y + 55),
              font: .system(size: 15, weight: .medium), color: DesignTokens.textPrimary)
        if !active {
            label(context, "Nothing routed in the last 10 minutes.", at: CGPoint(x: centre.x, y: centre.y + 84),
                  font: MapStyle.body, color: DesignTokens.textSecondary)
        }
        let live = metadata.allNodes.filter { $0.state != .archived }
        context.draw(Text("\(snapshot.targets.count) active").font(.system(size: 11, weight: .semibold)).tracking(1.32)
            .foregroundStyle(DesignTokens.textSecondary), at: CGPoint(x: 20, y: 23), anchor: .leading)
        context.draw(Text("\(live.count) sessions · \(live.filter { $0.state == .running }.count) firing · \(metadata.stalledCount) stalled")
            .font(.system(size: 11)).foregroundStyle(DesignTokens.textTertiary), at: CGPoint(x: 20, y: 43), anchor: .leading)
    }

    private func position(_ index: Int, count: Int, size: CGSize, centre: CGPoint) -> CGPoint {
        let two = count > 6
        let ringIndex = two ? index % 2 : 0
        let slot = two ? index / 2 : index
        let slots = two ? (count + 1 - ringIndex) / 2 : count
        // Reserve the left equator for the two fixed ingress nodes.
        let angle = (-145 + 290 * (Double(slot) + 0.5) / Double(max(1, slots))) * .pi / 180
        let radius: CGFloat = two && ringIndex == 0 ? 0.65 : 1
        return CGPoint(x: centre.x + cos(angle) * max(70, size.width / 2 - 105) * radius,
                       y: centre.y + sin(angle) * max(85, size.height / 2 - 110) * radius)
    }

    private func card(_ context: GraphicsContext, node: MapSession, detail: String?, at point: CGPoint, width: CGFloat, scale: Double) {
        var layer = context
        layer.translateBy(x: point.x, y: point.y)
        layer.scaleBy(x: scale, y: scale)
        let box = CGRect(x: -width / 2, y: -30, width: width, height: 60)
        let path = Path(roundedRect: box, cornerRadius: 12)
        layer.fill(path, with: .color(DesignTokens.surface))
        layer.stroke(path, with: .color(DesignTokens.border), lineWidth: 1)
        // No section colour taxonomy exists: stable section tones of the brand accent.
        let tone = (node.source.section ?? "").utf8.reduce(0) { ($0 + Int($1)) % 5 }
        layer.fill(Path(ellipseIn: CGRect(x: box.minX + 12, y: -16, width: 6, height: 6)),
                   with: .color(DesignTokens.accent.opacity(0.5 + Double(tone) * 0.125)))
        layer.draw(layer.resolve(Text(node.source.label).font(MapStyle.title).tracking(-0.15)
            .foregroundColor(DesignTokens.textPrimary)),
                   in: CGRect(x: box.minX + 25, y: -22, width: width - 37, height: 22))
        layer.draw(layer.resolve(Text(detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Working").font(MapStyle.body)
            .foregroundColor(DesignTokens.textSecondary)),
                   in: CGRect(x: box.minX + 12, y: 3, width: width - 24, height: 19))
    }

    private func fixedNode(_ context: GraphicsContext, at point: CGPoint, title: String, portrait: Image?) {
        context.fill(Path(ellipseIn: rect(point, 30)), with: .color(DesignTokens.surface))
        if let portrait {
            var layer = context
            layer.clip(to: Path(ellipseIn: rect(point, 30)))
            layer.draw(portrait, in: rect(point, 30))
        } else {
            let icon = context.resolve(Image(systemName: "person"))
            context.draw(icon, in: rect(point, 14))
        }
        context.stroke(Path(ellipseIn: rect(point, 30)), with: .color(DesignTokens.border), lineWidth: 1)
        label(context, title, at: CGPoint(x: point.x, y: point.y + 29), font: .system(size: 11), color: DesignTokens.textSecondary)
    }

    private func packet(_ context: GraphicsContext, route: Route, progress: Double, returning: Bool, real: Bool = false) {
        for tail in (0...6).reversed() {
            let p = progress - Double(tail) * 0.012
            guard p >= 0 else { continue }
            let point = route.point(returning ? 1 - p : p)
            let diameter = real ? 6.0 : 4.0
            context.fill(Path(ellipseIn: rect(point, diameter * (1 - Double(tail) * 0.075))),
                         with: .color(DesignTokens.accent.opacity((real ? 1 : 0.85) * (1 - Double(tail) / 7))))
            if real && tail == 0 {
                context.fill(Path(ellipseIn: rect(point, 2)), with: .color(DesignTokens.textPrimary))
            }
        }
    }
    private func rect(_ point: CGPoint, _ diameter: CGFloat) -> CGRect {
        CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2, width: diameter, height: diameter)
    }
    private func phase(_ value: Double) -> Double { value - floor(value) }
    private func label(_ context: GraphicsContext, _ text: String, at point: CGPoint, font: Font, color: Color) {
        context.draw(Text(text).font(font).foregroundStyle(color), at: point)
    }
    private struct Route {
        let from: CGPoint
        let to: CGPoint
        var control: CGPoint {
            let dx = to.x - from.x, dy = to.y - from.y
            return CGPoint(x: (from.x + to.x) / 2 - dy * 0.16, y: (from.y + to.y) / 2 + dx * 0.16)
        }
        var path: Path {
            var path = Path()
            path.move(to: from)
            path.addQuadCurve(to: to, control: control)
            return path
        }
        func point(_ t: Double) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * from.x + 2 * u * t * control.x + t * t * to.x,
                           y: u * u * from.y + 2 * u * t * control.y + t * t * to.y)
        }
    }
}
