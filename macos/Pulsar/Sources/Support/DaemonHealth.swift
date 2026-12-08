import AppKit
import SwiftUI

@MainActor
final class DaemonHealth: ObservableObject {
    static let shared = DaemonHealth()
    @Published var failure: String?
    static func diagnostic(error: String, port: Int) -> String {
        let detail = error.lowercased()
        if detail.contains("address already in use") || detail.contains("eaddrinuse") || detail.contains("errno: 48") {
            return "Port \(port) is in use. Close the other listener, then Retry. \(error)"
        }
        return "Daemon down. Retry to restart the listener on port \(port). \(error)"
    }
    var retry: (() -> Void)?
    func recover() { failure = nil; retry?() }
}

/// Shared recovery treatment in the menu and main window. Keeps diagnostics actionable.
struct DaemonRecoveryBanner: View {
    @ObservedObject var health = DaemonHealth.shared
    var body: some View {
        if let failure = health.failure {
            HStack {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.caption)
                Spacer()
                EventButton(id: "DaemonHealth.retry", surface: "DaemonHealth", "Retry") { health.recover() }
                EventButton(id: "DaemonHealth.copy_diagnostics", surface: "DaemonHealth", "Copy diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure, forType: .string)
                }
            }.padding(8).background(DesignTokens.accentTint)
                .accessibilityElement(children: .contain)
        }
    }
}

enum VoiceReadiness {
    static func label(muted: Bool, modelReady: Bool, connected: Bool) -> String {
        if !connected { return "Daemon down" }
        if !modelReady { return "Can’t speak" }
        return muted ? "Muted" : "Live"
    }
}
