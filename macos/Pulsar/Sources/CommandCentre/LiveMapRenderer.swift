import SwiftUI

/// Single Canvas renderer, shared by compact and expanded modules. Avatars and paths
/// are resolved once; no SwiftUI hierarchy, image decode or text IO per agent/frame.
struct LiveMapRenderer {
    enum Detail { case face, title, card }
    static func detail(scale: CGFloat) -> Detail { scale < 0.12 ? .face : scale < 0.85 ? .title : .card }
    let scene: LiveMapScene
    let rows: [String: LiveSession]
    let portraits: [String: Image]
    let transform: LiveMapTransform
    let selected: String?
    let focused: String?
    let stale: Bool
    let waiting: Set<String>
    let now: Date
    var zoom: CGFloat = 3
    var routedEdges: [LiveMapScene.Edge]? = nil
    enum Layer: Int, CaseIterable { case edges, cards, heads, labels }
    static let drawOrder = Layer.allCases
    func draw(context: inout GraphicsContext, size: CGSize) {
        LocalEvents.shared.record("map.render", surface: "map", props: ["nodes": scene.nodes.count], sampleEvery: 1)
        let world = CGRect(origin: transform.world(.zero), size: CGSize(width: size.width / transform.scale, height: size.height / transform.scale))
        context.translateBy(x: transform.offset.x, y: transform.offset.y)
        context.scaleBy(x: transform.scale, y: transform.scale)
        let display = scene.presentation(scale: transform.scale, zoom: zoom)
        let visible = display.nodes.filter { $0.bounds.intersects(world) || $0.nameFrame?.intersects(world) == true || $0.node.frame.intersects(world) }
        let sectors = scene.displayedSectors(display, scale: transform.scale)
        for sector in sectors where sector.frame.intersects(world) {
            let shape = RoundedRectangle(cornerRadius: 16 / transform.scale).path(in: sector.frame)
            context.fill(shape, with: .color(DesignTokens.accentTint.opacity(0.35)))
            context.stroke(shape, with: .color(DesignTokens.textSecondary.opacity(0.35)), lineWidth: width(1))
        }
        // Explicit painter order: every connector below every card, then ALL heads,
        // then ALL labels. No later session card can cover an earlier agent.
        for edge in (routedEdges ?? display.edges) where edge.visible(in: world, stroke: width(LiveMapScene.satelliteSize)) {
            var edgeContext = context
            edgeContext.opacity *= scene.opacity(edge.child, at: now)
            edgeContext.stroke(edge.path, with: .color(DesignTokens.textSecondary),
                           lineWidth: width(LiveMapScene.satelliteSize))
        }
        for item in visible {
            guard let frame = item.card else { continue }
            var context = context
            context.opacity *= scene.opacity(item.node.id, at: now)
            let state = rows[item.node.id].map(activity) ?? .idle, color = color(item.node, state)
            let path = RoundedRectangle(cornerRadius: 12, style: .continuous).path(in: frame)
            var shadow = context
            shadow.addFilter(.shadow(color: DesignTokens.shadow.opacity(0.06), radius: 8, x: 0, y: 3))
            shadow.fill(path, with: .color(DesignTokens.raised))
            context.fill(path, with: .color(DesignTokens.raised))
            // Inset the keyline so its painted bounds remain inside the tile.
            let keyline = width(min(frame.width, frame.height))
            context.stroke(RoundedRectangle(cornerRadius: 12, style: .continuous).path(in: frame.insetBy(dx: keyline / 2, dy: keyline / 2)),
                           with: .color(state == .waiting ? color.opacity(0.3) : DesignTokens.text.opacity(0.04)), lineWidth: keyline)
            let accent = CGRect(x: frame.minX, y: frame.minY + 16, width: keyline, height: frame.height - 32)
            context.fill(Path(roundedRect: accent, cornerRadius: keyline / 2), with: .color(color.opacity(0.65)))
        }
        for item in visible {
            let node = item.node
            let face = item.face
            let state = rows[node.id].map(activity) ?? .idle, color = color(node, state)
            var local = context
            local.opacity *= item.opacity * scene.opacity(node.id, at: now)
            if state == .done { local.opacity *= 0.55 }
            let shape = Path(ellipseIn: face)
            local.fill(shape, with: .color(DesignTokens.raised))
            local.drawLayer { faceContext in
                faceContext.clip(to: shape)
                if AgentPresentation.shared.personasEnabled {
                    if let image = portraits[node.category] { faceContext.draw(image, in: face) }
                } else {
                    faceContext.fill(shape, with: .color(color.opacity(0.12)))
                    faceContext.draw(Image(systemName: AgentPresentation.symbol(for: node.category)),
                        in: face.insetBy(dx: face.width * 0.25, dy: face.height * 0.25))
                }
            }
            local.stroke(shape, with: .color(color.opacity(0.7)), lineWidth: width(face.width))
            if selected == node.id {
                local.fill(Path(ellipseIn: CGRect(x: face.midX - 3 / transform.scale, y: face.minY - 9 / transform.scale, width: 6 / transform.scale, height: 6 / transform.scale)), with: .color(DesignTokens.accent))
            }
            if focused == node.id {
                let ring = face.insetBy(dx: -6, dy: -6)
                local.stroke(Path(ellipseIn: ring), with: .color(DesignTokens.accent), lineWidth: width(ring.width))
            }
        }
        // Labels are the final pass, including count chips and mission titles.
        for sector in sectors where sector.heading.intersects(world) {
            text(sector.title, in: sector.heading, font: .system(size: 10 / transform.scale, weight: .bold), color: DesignTokens.accentText, context: &context)
        }
        for item in visible {
            var local = context
            local.opacity *= scene.opacity(item.node.id, at: now)
            labels(item, context: &local)
        }
        for count in display.counts where count.frame.intersects(world) {
            var context = context
            context.opacity *= scene.opacity(count.owner, at: now)
            context.fill(Path(roundedRect: count.frame, cornerRadius: count.frame.height / 2), with: .color(DesignTokens.raised))
            text("+" + plural(count.hidden, "agent"), in: count.frame.insetBy(dx: 0, dy: max(0, (count.frame.height - 13 / transform.scale) / 2)), font: .system(size: 10 / transform.scale, weight: .semibold), color: DesignTokens.textSecondary, centred: true, context: &context)
        }
    }
    private func width(_ size: CGFloat) -> CGFloat { LiveMapScene.keyline(size: size, scale: transform.scale) }
    private func color(_ node: LiveMapScene.Node, _ state: LiveSession.Activity) -> Color {
        state == .waiting ? DesignTokens.warning : state == .stale ? DesignTokens.textSecondary : droneColor(for: node.category)
    }
    private func labels(_ item: LiveMapScene.DisplayNode, context: inout GraphicsContext) {
        let node = item.node, face = item.face, row = rows[node.id]
        let core = node.id == LiveMapGraph.centreID, unit = 1 / transform.scale
        let state = row.map(activity) ?? .idle
        if core {
            text(node.title, in: CGRect(x: face.midX - 56 * unit, y: face.maxY + 8 * unit, width: 112 * unit, height: 24 * unit),
                 font: .system(size: 14 * unit, weight: .semibold), color: DesignTokens.text, centred: true, context: &context)
            // "Idle" is already the title; saying it twice, or "Working" beside it, is noise.
            if stale || node.title != "Idle" { status(stale ? .stale : (node.title == "Idle" ? .idle : .working), in: CGRect(x: face.midX - 80 * unit, y: face.maxY + 32 * unit, width: 160 * unit, height: 18 * unit), centred: true, context: &context) }
        } else if let frame = item.card {
            text(node.title, in: CGRect(x: frame.minX + 64, y: frame.minY + 16, width: 220, height: frame.height - 88),
                 font: .system(size: max(15, 12 * unit), weight: .semibold), color: DesignTokens.text, context: &context)
            if let row {
                text(SessionStatusSentence.shortened(row.status, limit: 80), in: CGRect(x: frame.minX + 16, y: frame.maxY - 64, width: 268, height: 24),
                     font: .system(size: 12), color: DesignTokens.textSecondary, context: &context)
                let pill = CGRect(x: frame.minX + 16, y: frame.maxY - 32, width: min(frame.width - 32, (state == .waiting ? 132 : 80) * unit), height: 20 * unit)
                context.fill(Path(roundedRect: pill, cornerRadius: 8), with: .color(state == .waiting ? DesignTokens.warningTint : DesignTokens.fill))
                status(state, in: pill, label: row.mapLabel(state), context: &context)
                let age = RelativeAge.label(since: row.lastActivityAt, now: now)
                text(age, in: CGRect(x: pill.maxX + 8, y: pill.minY, width: max(1, frame.maxX - pill.maxX - 24), height: 20), font: .system(size: 11), color: DesignTokens.textSecondary, context: &context)
            }
        } else if let label = item.nameFrame {
            text(node.title, in: CGRect(x: label.minX, y: label.minY, width: label.width, height: label.height - 20 * unit), font: .system(size: max(12, 12 * unit), weight: .medium),
                 color: DesignTokens.text, centred: item.node.parent != nil, context: &context)
            status(state, in: CGRect(x: label.minX, y: label.maxY - 18 * unit, width: label.width, height: 18 * unit), label: row?.mapLabel(state), centred: item.node.parent != nil, context: &context)
        }
    }
    private func status(_ state: LiveSession.Activity, in rect: CGRect, label: String? = nil, centred: Bool = false, context: inout GraphicsContext) {
        draw((Text(Image(systemName: state.symbol)) + Text(" " + (label ?? state.rawValue))).font(.system(size: 10 / transform.scale, weight: .medium)).foregroundColor(state == .waiting ? DesignTokens.warning : DesignTokens.textSecondary), in: rect, centred: centred, context: &context)
    }
    private func activity(_ row: LiveSession) -> LiveSession.Activity {
        row.activity(now: now, stale: stale).resolving(waitingOnYou: waiting.contains(row.id))
    }
    private func text(_ text: String, in rect: CGRect, font: Font, color: Color, centred: Bool = false, context: inout GraphicsContext) {
        draw(Text(UserFacingText.line(text)).font(font).foregroundColor(color), in: rect, centred: centred, context: &context)
    }
    private func draw(_ text: Text, in rect: CGRect, centred: Bool, context: inout GraphicsContext) {
        guard centred else { context.draw(text, in: rect); return }
        let resolved = context.resolve(text), size = resolved.measure(in: rect.size)
        context.draw(resolved, in: CGRect(x: rect.midX - size.width / 2, y: rect.minY, width: size.width, height: min(size.height, rect.height)))
    }
}

struct LiveCapsule: View {
    let count: Int
    let agents: Int
    var label: String { CountLabel.work(sessions: count, agents: agents) }
    var body: some View {
        Text(label).lineLimit(1).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true).font(.system(size: 10, weight: .bold)).monospacedDigit()
            .foregroundStyle(DesignTokens.success).padding(.horizontal, 8).padding(.vertical, 4)
            .background(DesignTokens.successTint, in: Capsule())
            .help(label).accessibilityLabel(label)
    }
}
