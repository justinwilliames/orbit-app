import SwiftUI

struct AvatarShape: InsettableShape {
    var insetAmount: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        RoundedRectangle(cornerRadius: min(rect.width, rect.height) * DesignTokens.Layout.faceRadiusRatio, style: .continuous)
            .inset(by: insetAmount).path(in: rect)
    }
    func inset(by amount: CGFloat) -> AvatarShape {
        var shape = self; shape.insetAmount += amount; return shape
    }
}

struct FaceGeometry {
    let size: CGFloat
    var ringWidth: CGFloat { min(4, max(1.5, size * 0.08)) }
    var insetGap: CGFloat { min(4, max(1.5, size * 0.08)) }
    var radius: CGFloat { size * DesignTokens.Layout.faceRadiusRatio }
}

/// The same filled squircle, inset gap and proportional cast keyline at every size.
struct FaceView: View {
    let category: String
    let size: CGFloat
    var emoji: String? = nil
    var amplitude: Float = 0
    var portraitManager: PortraitManager? = nil
    var animated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func portraitResourceName(for category: String) -> String? {
        guard let category = SeatMarkIdentity(category: category).portraitCategory else { return nil }
        return DroneRegistry.speaker(for: category).portraitAsset
    }
    private var resolved: String { DroneRegistry.resolvedCategory(category) }
    @ObservedObject private var imageCache = SharedFaceImageCache.shared
    private var image: NSImage? { imageCache.image(named: DroneRegistry.speaker(for: resolved).portraitAsset) }
    var body: some View {
        let geometry = FaceGeometry(size: size)
        let shape = AvatarShape()
        ZStack {
            if !AgentPresentation.shared.personasEnabled {
                shape.fill(droneColor(for: resolved).opacity(0.12))
                Image(systemName: AgentPresentation.symbol(for: resolved))
                    .font(.system(size: size * 0.42, weight: .medium))
                    .foregroundStyle(DesignTokens.text)
            } else if SeatMarkIdentity(category: category) == .commandCentre {
                CommandCentreMark(size: size, animated: animated)
            } else if let portraitManager {
                PortraitView(voiceName: DroneRegistry.speaker(for: resolved).name, amplitude: amplitude,
                    size: size, voiceColor: droneColor(for: resolved), portraitManager: portraitManager,
                    droneName: resolved, animated: animated)

            } else if let image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                // Asset failures still have an identifiable face, never an empty dot.
                shape.fill(droneColor(for: resolved).opacity(0.18))
                Image(systemName: "face.smiling.fill").resizable().scaledToFit().padding(size * 0.18)
            }
        }
        .frame(width: size, height: size, alignment: .top)
        .clipShape(shape)
        .overlay {
            shape.inset(by: geometry.ringWidth)
                .strokeBorder(DesignTokens.cardSurface, lineWidth: geometry.insetGap)
            shape.strokeBorder(droneColor(for: resolved), lineWidth: geometry.ringWidth)
        }
        .scaleEffect(animated && !reduceMotion ? 1 + CGFloat(amplitude) * 0.025 : 1)
        .offset(y: animated && !reduceMotion ? -CGFloat(amplitude) * size * 0.015 : 0)
        .shadow(color: droneColor(for: resolved).opacity(animated && !reduceMotion ? Double(amplitude) * 0.5 : 0), radius: size * 0.06)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DroneRegistry.speaker(for: resolved).name)
        .help("\(DroneRegistry.speaker(for: resolved).name) · \(droneRole(for: resolved))")
    }
}
