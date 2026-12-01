import SwiftUI

/// Single Canvas renderer, shared by compact and expanded modules. Avatars and paths
/// are resolved once; no SwiftUI hierarchy, image decode or text IO per agent/frame.
struct LiveMapRenderer {
    enum Detail { case face, title, card }
    static func detail(scale: CGFloat) -> Detail { scale < 0.12 ? .face : scale < 0.65 ? .title : .card }
    let scene: LiveMapScene
    let rows: [String: LiveSession]
    let portraits: [String: Image]
    let transform: LiveMapTransform
    let selected: String?
    let focused: String?
    let stale: Bool
    let waiting: Set<String>
    let now: Date
    let time: TimeInterval
    let animate: Bool
    let speaking: String?
    let amplitude: CGFloat
    func draw(context: inout GraphicsContext, size: CGSize) {
        let world = CGRect(origin: transform.world(.zero), size: CGSize(width: size.width / transform.scale, height: size.height / transform.scale))
        context.translateBy(x: transform.offset.x, y: transform.offset.y)
        context.scaleBy(x: transform.scale, y: transform.scale)
        for sector in scene.sectors {
            let unit = 1 / transform.scale
            let label = CGRect(x: sector.label.x - 144 * unit, y: sector.label.y - 24 * unit, width: 288 * unit, height: 20 * unit)
            if label.intersects(world) { text(sector.title, in: label, font: .system(size: 12 * unit, weight: .medium), color: DesignTokens.textSecondary, context: &context) }
        }
        for edge in scene.edges where edge.path.boundingRect.intersects(world) {
            let active = rows[edge.child].map { activity($0) == .working } == true
            let pulse = animate && active ? (sin(time * 2) + 1) * 0.06 : 0
            context.stroke(edge.path, with: .color(DesignTokens.textSecondary.opacity(active ? 0.22 + pulse : 0.08)), lineWidth: 1)
        }
        for node in scene.visible(in: world) {
            let row = rows[node.id]
            let state = row.map(activity) ?? .idle
            let color = state == .waiting ? DesignTokens.warning : state == .stale ? DesignTokens.textSecondary : droneColor(for: node.category)
            let core = node.id == LiveMapGraph.centreID
            let lod = core ? Detail.title : Self.detail(scale: transform.scale)
            var local = context
            if state == .done { local.opacity = 0.55 }
            if node.parent == nil && !core && lod == .card {
                let path = RoundedRectangle(cornerRadius: 12, style: .continuous).path(in: node.frame)
                var shadow = local
                shadow.addFilter(.shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3))
                shadow.fill(path, with: .color(DesignTokens.raised))
                local.fill(path, with: .color(DesignTokens.raised))
                local.stroke(path, with: .color(state == .waiting ? color.opacity(0.7) : DesignTokens.text.opacity(0.08)), lineWidth: 1)
                let accent = CGRect(x: node.frame.minX, y: node.frame.minY + 16, width: 3, height: node.frame.height - 32)
                local.fill(Path(roundedRect: accent, cornerRadius: 1.5), with: .color(color))
            }
            let face = node.displayedFace(scale: transform.scale)
            let shape = AvatarShape().path(in: face)
            local.drawLayer { faceContext in
                faceContext.clip(to: shape)
                if let image = portraits[node.category] { faceContext.draw(image, in: face) }
            }
            local.stroke(shape, with: .color(color), lineWidth: node.parent == nil ? 2.5 : 3)
            if speaking == node.category {
                let pulse = animate ? amplitude * 5 : 0
                local.stroke(AvatarShape().path(in: face.insetBy(dx: -4 - pulse, dy: -4 - pulse)),
                             with: .color(color.opacity(0.45)), lineWidth: 2 + pulse)
            }
            let fontSize = max(12, (lod == .face ? 10 : 12) / transform.scale)
            if core && transform.scale < 0.12 {
                let unit = 1 / transform.scale
                text("LIVE · \(rows.values.filter { $0.parentId == nil }.count)", in: CGRect(x: -24 * unit, y: 16 * unit, width: 48 * unit, height: 12 * unit), font: .system(size: 8 * unit, weight: .bold), color: DesignTokens.success, context: &local)
            } else if core {
                let unit = 1 / transform.scale
                text(node.title, in: CGRect(x: -112 * unit, y: 30 * unit, width: 224 * unit, height: 24 * unit), font: .system(size: 14 * unit, weight: .semibold), color: DesignTokens.text, context: &local)
                let count = rows.values.filter { $0.parentId == nil }.count
                let capsule = CGRect(x: -40 * unit, y: 56 * unit, width: 80 * unit, height: 20 * unit)
                local.fill(Path(roundedRect: capsule, cornerRadius: 10 * unit), with: .color(DesignTokens.success.opacity(0.1)))
                text("LIVE · \(count)", in: capsule.insetBy(dx: 8 * unit, dy: 3 * unit), font: .system(size: 11 * unit, weight: .bold), color: DesignTokens.success, context: &local)
            } else if lod == .face {
                // At overview scale, names remain available to accessibility, search and details.
            } else if node.parent != nil || lod != .card {
                // A name on every node at every LOD; title/card detail adds the work sentence.
                let width = max(node.frame.width, 104 / transform.scale)
                text(node.title, in: CGRect(x: face.midX - width / 2, y: face.maxY + 8, width: width, height: max(node.frame.height - 38, 40 / transform.scale)),
                     font: .system(size: fontSize, weight: .medium), color: DesignTokens.text, context: &local)
            } else {
                let titleRect = CGRect(x: node.frame.minX + 64, y: node.frame.minY + 16, width: 220, height: node.frame.height - 88)
                text(node.title, in: titleRect, font: .system(size: 15, weight: .semibold), color: DesignTokens.text, context: &local)
                if let row {
                    text(SessionStatusSentence.shortened(row.status, limit: 80), in: CGRect(x: node.frame.minX + 16, y: node.frame.maxY - 64, width: 268, height: 24),
                         font: .system(size: 12), color: DesignTokens.textSecondary, context: &local)
                    let pill = CGRect(x: node.frame.minX + 16, y: node.frame.maxY - 32, width: state == .waiting ? 120 : 72, height: 20)
                    local.fill(Path(roundedRect: pill, cornerRadius: 8), with: .color((state == .waiting ? DesignTokens.warning : DesignTokens.fill).opacity(state == .waiting ? 0.12 : 1)))
                    text(state.rawValue, in: pill.insetBy(dx: 6, dy: 2), font: .system(size: 10, weight: .medium), color: state == .waiting ? DesignTokens.warning : DesignTokens.textSecondary, context: &local)
                    let duration = row.state == .ended ? max(0, row.lastActivityAt.timeIntervalSince(row.startedAt)) : max(0, now.timeIntervalSince(row.startedAt))
                    text("\(Int(duration / 60))m", in: CGRect(x: pill.maxX + 8, y: pill.minY, width: 72, height: 20), font: .system(size: 11), color: DesignTokens.textSecondary, context: &local)
                }
            }
            if selected == node.id || focused == node.id {
                local.stroke(AvatarShape().path(in: face.insetBy(dx: -6, dy: -6)), with: .color(DesignTokens.accent), lineWidth: 2 / transform.scale)
            }
        }
    }
    private func activity(_ row: LiveSession) -> LiveSession.Activity {
        row.activity(now: now, stale: stale).resolving(waitingOnYou: waiting.contains(row.id))
    }
    private func text(_ text: String, in rect: CGRect, font: Font, color: Color, context: inout GraphicsContext) {
        context.draw(Text(text).font(font).foregroundColor(color), in: rect)
    }
}

struct LiveCapsule: View {
    let count: Int
    var body: some View {
        Text("LIVE · \(count)").font(.system(size: 10, weight: .bold)).monospacedDigit()
            .foregroundStyle(DesignTokens.success).padding(.horizontal, 8).padding(.vertical, 4)
            .background(DesignTokens.success.opacity(0.1), in: Capsule())
            .accessibilityLabel("\(count) live sessions")
    }
}

struct SpeakingRing: ViewModifier {
    let category: String
    let amplitude: Float
    func body(content: Content) -> some View {
        content.overlay {
            AvatarShape().inset(by: -4 - CGFloat(amplitude) * 5)
                .stroke(droneColor(for: category).opacity(amplitude > 0 ? 0.6 : 0), lineWidth: 2 + CGFloat(amplitude) * 3)
                .allowsHitTesting(false)
        }
    }
}
