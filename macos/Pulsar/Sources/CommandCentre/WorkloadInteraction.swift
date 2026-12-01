import SwiftUI

/// One confirmation across the board and inspector. No side effects until Confirm.
@MainActor
final class WorkloadConfirmation: ObservableObject {
    enum Pending: Equatable {
        case remove(String)
        case accept(AcceptedAction)
        var sessionID: String {
            switch self {
            case .remove(let id): return id
            case .accept(let action): return action.context.id
            }
        }
        var prompt: String {
            switch self { case .remove: return "Remove?"; case .accept: return "Accept?" }
        }
    }
    @Published private(set) var pending: Pending?
    func request(_ action: Pending) { pending = action }
    @discardableResult func cancel() -> Bool {
        guard pending != nil else { return false }
        pending = nil
        return true
    }
    func confirm(store: AgentMapStore, sender: OrchestratorSender) {
        guard let action = pending else { return }
        pending = nil // Repeated Confirm activations are inert, including while sending.
        switch action {
        case .remove(let id): store.remove(id)
        case .accept(let accepted): sender.accept(accepted)
        }
    }
}

/// Scheduled-task linkage is shared with the scheduled-run/routine filters.
enum ScheduledRun {
    static func routine(in record: [String: Any]) -> String? {
        if let task = record["scheduledTaskId"] as? String,
           !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return task }
        // A continued scheduled run is still scheduled even if an older record lost its
        // task ID. Use a per-session key rather than accidentally grouping unrelated runs.
        if record["scheduledRunContinued"] as? Bool == true, let id = record["sessionId"] as? String {
            return "continued:" + id
        }
        return nil
    }
}

/// Eight deterministic dots; no timer, images, or particle engine. SwiftUI interpolates
/// the same progress as the card's removal transition, including the design curve.
struct WorkloadPoof: AnimatableModifier {
    var progress: CGFloat
    let color: Color
    let reduceMotion: Bool
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    func body(content: Content) -> some View {
        content
            .scaleEffect(reduceMotion ? 1 : 1 - 0.15 * progress)
            .opacity(1 - progress)
            .overlay {
                if !reduceMotion, progress > 0 {
                    Canvas { context, size in
                        for dot in 0..<8 {
                            let angle = Double(dot) * .pi / 4
                            let radius = 8 + 35 * progress
                            let diameter = 3 + CGFloat(dot % 3)
                            let point = CGPoint(x: size.width / 2 + cos(angle) * radius,
                                                y: size.height / 2 + sin(angle) * radius)
                            let rect = CGRect(x: point.x - diameter / 2, y: point.y - diameter / 2,
                                              width: diameter, height: diameter)
                            context.opacity = Double(1 - progress)
                            context.fill(Path(ellipseIn: rect), with: .color(color))
                        }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
    }
    static func transition(color: Color, reduceMotion: Bool) -> AnyTransition {
        .asymmetric(insertion: .identity, removal: .modifier(
            active: WorkloadPoof(progress: 1, color: color, reduceMotion: reduceMotion),
            identity: WorkloadPoof(progress: 0, color: color, reduceMotion: reduceMotion)))
    }
    static func animation(reduceMotion: Bool) -> Animation {
        reduceMotion ? .linear(duration: 0.15) : .timingCurve(0.16, 1, 0.3, 1, duration: 0.3)
    }
}
