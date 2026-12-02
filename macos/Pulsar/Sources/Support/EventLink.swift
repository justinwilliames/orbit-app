import SwiftUI

/// Retain native Link styling, accessibility and keyboard behavior while using
/// the same central action recorder. The destination never enters an event.
struct EventLink<Label: View>: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.eventTarget) private var target
    private let id: String
    private let surface: String
    private let destination: URL
    private let label: Label
    init(id: String, surface: String, destination: URL, @ViewBuilder label: () -> Label) {
        self.id = id; self.surface = surface; self.destination = destination; self.label = label()
    }
    init(id: String, surface: String, _ title: String, destination: URL) where Label == Text {
        self.init(id: id, surface: surface, destination: destination) { Text(title) }
    }
    var body: some View {
        Link(destination: destination) { label }.environment(\.openURL, OpenURLAction { url in
            EventAction.perform(id, surface: surface, target: target) { openURL(url) }
            return .handled
        })
    }
}
