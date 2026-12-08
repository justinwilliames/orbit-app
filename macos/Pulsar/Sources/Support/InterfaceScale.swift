import Combine
import CoreGraphics
import Foundation
import Observation
import SwiftUI

/// The app-wide interface size (density). One factor scales type, icons and spacing
/// everywhere: 1.0 is the designed size, 0.70 the densest, 1.10 slightly larger.
/// Surfaces read it from `EnvironmentValues.interfaceScale` (SwiftUI) or
/// `InterfaceScaleStore.shared.scale` (AppKit and web views), and size their own
/// fonts and metrics with it. Nothing scales a rendered view as an image.
enum InterfaceScale {
    static let preferenceKey = "interface.scale"
    static let defaultValue: Double = 1.0
    static let minimum: Double = 0.70
    static let maximum: Double = 1.10
    static let step: Double = 0.05

    /// Every allowed value, smallest first: 0.70, 0.75 … 1.10.
    static let allowedValues: [Double] = {
        let count = Int(((maximum - minimum) / step).rounded()) + 1
        return (0..<count).map { snap(minimum + Double($0) * step) }
    }()

    /// Snaps to the nearest 5% step inside 0.70–1.10. Non-finite input gives the default.
    static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return defaultValue }
        let bounded = min(max(value, minimum), maximum)
        return snap(minimum + ((bounded - minimum) / step).rounded() * step)
    }

    /// "75%", "100%", "110%".
    static func percentLabel(_ value: Double) -> String {
        "\(Int((clamp(value) * 100).rounded()))%"
    }

    /// A point size or metric at the given scale, rounded to the half point so
    /// text and strokes land on whole pixels on Retina displays.
    static func scaled(_ points: CGFloat, by scale: Double) -> CGFloat {
        let value = points * CGFloat(clamp(scale))
        return (value * 2).rounded() / 2
    }

    /// Two decimal places, so 0.7 + 0.05 * 3 compares equal to 0.85.
    private static func snap(_ value: Double) -> Double { (value * 100).rounded() / 100 }
}

/// Persists the interface size and publishes changes so every surface updates live.
final class InterfaceScaleStore: ObservableObject {
    static let shared = InterfaceScaleStore(defaults: UISnapshotMode.defaults)

    private let defaults: UserDefaults

    /// Always a clamped value; setting anything else snaps it and saves the snapped value.
    @Published var scale: Double {
        didSet {
            let clamped = InterfaceScale.clamp(scale)
            if clamped != scale { scale = clamped }
            defaults.set(scale, forKey: InterfaceScale.preferenceKey)
            if self === Self.shared, InterfaceScale.live.scale != scale { InterfaceScale.live.scale = scale }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let stored = defaults.object(forKey: InterfaceScale.preferenceKey) as? NSNumber
        scale = InterfaceScale.clamp(stored?.doubleValue ?? InterfaceScale.defaultValue)
    }

    /// A point size or metric at the current scale.
    func scaled(_ points: CGFloat) -> CGFloat { InterfaceScale.scaled(points, by: scale) }

    func reset() { scale = InterfaceScale.defaultValue }
}

/// The shared store's value behind Observation, so a view body that reads a scaled design
/// token (`DesignTokens.Space`, `Typography`, `TypeSize` and the rest) redraws when it changes,
/// the same way a theme colour token does.
@Observable
final class InterfaceScaleLive {
    var scale: Double
    init(scale: Double) { self.scale = scale }
}

extension InterfaceScale {
    static let live = InterfaceScaleLive(scale: InterfaceScaleStore.shared.scale)
    /// The app's current scale. Reading it in a view body tracks it.
    static var current: Double { live.scale }
}

private struct InterfaceScaleKey: EnvironmentKey {
    static let defaultValue: Double = InterfaceScale.defaultValue
}

extension EnvironmentValues {
    /// The interface size factor (0.70–1.10). 1.0 unless an ancestor injects the store's value.
    var interfaceScale: Double {
        get { self[InterfaceScaleKey.self] }
        set { self[InterfaceScaleKey.self] = InterfaceScale.clamp(newValue) }
    }

    /// A point size or metric at this environment's scale.
    func scaled(_ points: CGFloat) -> CGFloat { InterfaceScale.scaled(points, by: interfaceScale) }
}

extension Font {
    /// A system font whose size follows the interface scale.
    static func scaledSystem(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default,
                             scale: Double) -> Font {
        .system(size: InterfaceScale.scaled(size, by: scale), weight: weight, design: design)
    }
}

/// Applies a system font sized from the environment's interface scale.
private struct ScaledSystemFont: ViewModifier {
    @Environment(\.interfaceScale) private var scale
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design
    func body(content: Content) -> some View {
        content.font(.scaledSystem(size: size, weight: weight, design: design, scale: scale))
    }
}

/// Re-injects the store's value whenever it changes, for a root view.
private struct InterfaceScaleRoot: ViewModifier {
    @ObservedObject var store: InterfaceScaleStore
    func body(content: Content) -> some View {
        content.environment(\.interfaceScale, store.scale)
    }
}

extension View {
    /// `.font(.system(size:weight:design:))` at the environment's interface scale.
    func scaledFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(ScaledSystemFont(size: size, weight: weight, design: design))
    }

    /// Injects the live interface scale into this subtree. Apply once at each window root.
    func interfaceScaleRoot(_ store: InterfaceScaleStore = .shared) -> some View {
        modifier(InterfaceScaleRoot(store: store))
    }
}
