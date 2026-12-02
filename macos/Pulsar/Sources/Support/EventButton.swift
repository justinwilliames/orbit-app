import SwiftUI

private struct EventTargetKey: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    var eventTarget: String? { get { self[EventTargetKey.self] } set { self[EventTargetKey.self] = newValue } }
}
extension View {
    func eventTarget(_ id: String?) -> some View { environment(\.eventTarget, id) }
}

/// Buttons, menu selections and keyboard activation share one action closure.
/// Literal IDs survive label/localization and layout changes. Row identity comes
/// from the environment and never from displayed text.
struct EventButton<Label: View>: View {
    @Environment(\.eventTarget) private var target
    private let id: String
    private let surface: String
    private let role: ButtonRole?
    private let action: () -> Void
    private let label: Label
    private let events: LocalEvents
    init(id: String, surface: String, role: ButtonRole? = nil, events: LocalEvents = .shared, action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.id = id; self.surface = surface; self.role = role; self.events = events; self.action = action; self.label = label()
    }
    init(id: String, surface: String, _ title: String, role: ButtonRole? = nil, events: LocalEvents = .shared, action: @escaping () -> Void) where Label == Text {
        self.init(id: id, surface: surface, role: role, events: events, action: action) { Text(title) }
    }
    func activate() { EventAction.perform(id, surface: surface, target: target, events: events, action: action) }
    var body: some View { Button(role: role, action: activate) { label } }
}
