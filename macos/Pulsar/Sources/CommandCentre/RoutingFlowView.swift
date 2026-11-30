import AppKit
import SwiftUI

/// A view-only routing trace. The transcript is the only traffic signal; the
/// contextual user/team links are still, even when another route is active.
struct RoutingFlowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let reader = RoutingFlowReader.shared
    @State private var snapshot = RoutingFlowSnapshot()
    @State private var visible = false
    @State private var pulses: [String: Date] = [:]
    @State private var animated = Set<String>()
    @State private var now = Date()
    @State private var loading = true
    @State private var retryID = 0

    var body: some View {
        Group {
            if loading { SurfaceLoading(message: "Reading routing…") }
            else if let reason = snapshot.reason {
                SurfaceError(message: reason) { loading = true; retryID += 1 }
            } else { routing }
        }
        .background(FlowWindowVisibility { visible = $0 })
        .onDisappear { visible = false; pulses = [:] }
        .task(id: "\(visible)-\(retryID)") { await poll() }
    }

    private var routing: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("ROUTING FLOW").font(.system(size: DesignTokens.TypeSize.caption, weight: .bold)).tracking(0.8)
                    Spacer()
                    Text(pulses.isEmpty ? "Idle" : "Routing")
                        .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                }
                RoutingDiagram(snapshot: snapshot, now: now, pulses: pulses,
                               reduceMotion: reduceMotion, visible: visible)
                HStack(spacing: DesignTokens.Space.sm) {
                    if let team = snapshot.team { SessionSourceChip(source: team) }
                    if let seat = snapshot.seat { SessionSourceChip(source: seat) }
                }
                Divider()
                if let reason = snapshot.reason {
                    Text(reason).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                }
                if !snapshot.hops.contains(where: {
                    let age = now.timeIntervalSince($0.timestamp)
                    return age >= 0 && age < 600
                }) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("The Command Centre is quiet.").font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                        if let last = snapshot.hops.first {
                            Text("Last hop \(last.timestamp.formatted(date: .abbreviated, time: .shortened))")
                                .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                        }
                    }
                }
                LazyVStack(alignment: .leading, spacing: DesignTokens.Space.md) {
                    ForEach(rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Text(ago(row.hop.timestamp)).font(.system(size: DesignTokens.TypeSize.caption))
                                .foregroundStyle(DesignTokens.textSecondary).monospacedDigit().frame(width: 52, alignment: .trailing)
                            Text(arrow(row.hop.kind)).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                                .accessibilityLabel(direction(row.hop.kind))
                            SessionSourceChip(source: snapshot.source(for: row.hop)).frame(maxWidth: 240, alignment: .leading)
                            if row.count > 1 {
                                Text("×\(row.count)").font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)).monospacedDigit()
                            }
                            if !row.hop.summary.isEmpty {
                                Text(row.hop.summary).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(snapshot.source(for: row.hop).isRetired ? DesignTokens.textSecondary : DesignTokens.textPrimary)
                    }
                }
            }
            .padding(DesignTokens.Space.lg)
        }
    }

    private func poll() async {
        guard visible else { pulses = [:]; return }
        while !Task.isCancelled {
            let next = await reader.read()
            guard !Task.isCancelled else { return }
            now = Date()
            snapshot = next
            loading = false
            pulses = Dictionary(uniqueKeysWithValues: next.hops.compactMap { hop in
                let age = now.timeIntervalSince(hop.timestamp)
                guard age >= 0, age < 4, !next.source(for: hop).isRetired,
                      animated.insert(hop.id).inserted else { return nil }
                return (hop.id, now)
            })
            // A single 700 ms pass per observed event. Never loop a dot or
            // replay an old event just because another poll happened.
            do {
                try await Task<Never, Never>.sleep(nanoseconds: 700_000_000)
                pulses = [:]
                try await Task<Never, Never>.sleep(nanoseconds: 2_300_000_000)
            } catch { return }
        }
    }

    private struct Row: Identifiable {
        var id: String { hop.id }
        let hop: RoutingHop
        var count: Int
    }

    private var rows: [Row] {
        var result: [Row] = []
        for hop in snapshot.hops {
            if let last = result.last, last.hop.kind == hop.kind,
               party(last.hop) == party(hop),
               last.hop.timestamp.timeIntervalSince(hop.timestamp) <= 60 {
                result[result.count - 1].count += 1
            } else {
                result.append(Row(hop: hop, count: 1))
            }
        }
        return result
    }

    private func party(_ hop: RoutingHop) -> String {
        let source = snapshot.source(for: hop)
        return source.id.isEmpty ? hop.id : source.id
    }

    private func arrow(_ kind: RoutingHop.Kind) -> String {
        switch kind { case .out: return "→"; case .incoming: return "←"; case .start: return "✚" }
    }

    private func direction(_ kind: RoutingHop.Kind) -> String {
        switch kind { case .out: return "Sent"; case .incoming: return "Received"; case .start: return "Started session" }
    }

    private func ago(_ date: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        return "\(Int(seconds / 86400))d"
    }
}

private struct RoutingDiagram: View {
    let snapshot: RoutingFlowSnapshot
    let now: Date
    let pulses: [String: Date]
    let reduceMotion: Bool
    let visible: Bool

    private struct Target: Identifiable {
        let id: String
        let label: String
        let isRetired: Bool
    }

    private func key(_ hop: RoutingHop) -> String {
        let source = snapshot.source(for: hop)
        return source.id.isEmpty ? hop.id : source.id
    }

    private var targets: [Target] {
        var seen = Set<String>()
        return Array(snapshot.hops.compactMap { hop in
            let id = key(hop)
            guard id != snapshot.team?.id, id != snapshot.seat?.id, seen.insert(id).inserted else { return nil }
            let source = snapshot.source(for: hop)
            let label = source.sectionEmoji.map { "\($0) \(source.label)" } ?? source.label
            return Target(id: id, label: label, isRetired: source.isRetired)
        }.prefix(12))
    }

    var body: some View {
        let targets = targets
        let recent = snapshot.hops.filter {
            let age = now.timeIntervalSince($0.timestamp)
            return age >= 0 && age < 600
        }
        let routes = Set(recent.map { key($0) })
        let animatedHops = recent.filter { pulses[$0.id] != nil && !snapshot.source(for: $0).isRetired }
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !visible || pulses.isEmpty)) { timeline in
            Canvas { context, size in
                let centre = CGPoint(x: size.width * 0.43, y: size.height / 2)
                let user = CGPoint(x: size.width * 0.055, y: centre.y)
                let team = CGPoint(x: size.width * 0.23, y: centre.y)
                var points: [String: CGPoint] = [:]
                if let id = snapshot.team?.id { points[id] = team }
                if let id = snapshot.seat?.id { points[id] = centre }
                // Even vertical spacing keeps twelve labels readable on the arc.
                for (index, target) in targets.enumerated() {
                    let unit = targets.count == 1 ? 0 : CGFloat(index) / CGFloat(targets.count - 1) * 1.8 - 0.9
                    points[target.id] = CGPoint(x: centre.x + size.width * 0.34 * sqrt(1 - unit * unit),
                                                y: centre.y + unit * (size.height / 2 - 25))
                }
                stroke(context, from: user, to: team, dashed: true)
                stroke(context, from: team, to: centre, dashed: true)
                for route in routes {
                    if let target = points[route] {
                        let retired = snapshot.sources[route]?.isRetired == true
                        stroke(context, from: centre, to: target, dashed: retired, retired: retired)
                    }
                }
                for hop in animatedHops {
                    guard let target = points[key(hop)], let began = pulses[hop.id] else { continue }
                    let progress = timeline.date.timeIntervalSince(began) / 0.7
                    guard progress >= 0, progress < 1 else { continue }
                    let from = hop.kind == .incoming ? target : centre
                    let to = hop.kind == .incoming ? centre : target
                    let dot = reduceMotion ? to : CGPoint(x: from.x + (to.x - from.x) * progress,
                                                         y: from.y + (to.y - from.y) * progress)
                    var layer = context
                    layer.opacity = reduceMotion ? sin(progress * .pi) : 1
                    layer.fill(Path(ellipseIn: CGRect(x: dot.x - 3, y: dot.y - 3, width: 6, height: 6)), with: .color(DesignTokens.textPrimary))
                }
                node(context, at: user, title: "You", glyph: "person", width: 45)
                node(context, at: team, title: "Orchestrator", glyph: "🧭", width: 76)
                node(context, at: centre, title: "Command Centre", glyph: "🛰", width: 90)
                for target in targets {
                    if let point = points[target.id] {
                        context.fill(Path(ellipseIn: CGRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)), with: .color(target.isRetired ? DesignTokens.textSecondary : DesignTokens.textPrimary))
                        let label = context.resolve(Text(target.label).font(.system(size: DesignTokens.TypeSize.caption))
                            .foregroundStyle(target.isRetired ? DesignTokens.textSecondary : DesignTokens.textPrimary))
                        context.draw(label, in: CGRect(x: point.x + 7, y: point.y - 12,
                                                       width: max(35, size.width - point.x - 9), height: 25))
                    }
                }
            }
        }
        .frame(height: max(280, CGFloat(targets.count) * 38 + 40))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Routing from you through the Orchestrator and Command Centre. \(targets.count) recent target sessions. \(pulses.isEmpty ? "Idle." : "Routing.")")
    }

    private func stroke(_ context: GraphicsContext, from: CGPoint, to: CGPoint, dashed: Bool = false, retired: Bool = false) {
        var path = Path()
        path.move(to: from); path.addLine(to: to)
        context.stroke(path, with: .color(DesignTokens.border),
                       style: StrokeStyle(lineWidth: 1, dash: dashed ? [3, 5] : []))
    }

    private func node(_ context: GraphicsContext, at point: CGPoint, title: String, glyph: String, width: CGFloat) {
        let rect = CGRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30)
        context.fill(Path(ellipseIn: rect), with: .color(DesignTokens.surface))
        context.stroke(Path(ellipseIn: rect), with: .color(DesignTokens.border), lineWidth: 1)
        if glyph == "person" {
            if let image = Icon.image(.userRound) {
                context.draw(Image(nsImage: image), in: CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16))
            }
        } else {
            context.draw(Text(glyph).font(.system(size: DesignTokens.TypeSize.title)), at: point)
        }
        context.draw(Text(title).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)),
                     in: CGRect(x: point.x - width / 2, y: point.y + 21, width: width, height: 30))
    }
}

/// Closing or minimizing the retained Command Centre window also stops polling.
/// Occlusion notifications restart it when the window becomes visible again.
private struct FlowWindowVisibility: NSViewRepresentable {
    var changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe(changed: changed) }
    func updateNSView(_ view: Probe, context: Context) { view.changed = changed }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var changed: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            let names: [Notification.Name] = [NSWindow.didChangeOcclusionStateNotification,
                                              NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                                              NSWindow.willCloseNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.changed(note.name != NSWindow.willCloseNotification && self.isShown)
                    }
                })
            }
            // Don't publish SwiftUI state synchronously during view mounting.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.changed(self.isShown)
            }
        }

        private var isShown: Bool {
            guard let window else { return false }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        func stop() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }
    }
}
