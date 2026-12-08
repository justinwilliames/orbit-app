import SwiftUI

/// "Support development": one short line and a button that opens a donation page.
/// A donation is only a link. There is no payment code, key or SDK in the app.
enum SupportDevelopment {
    /// The one value to change. Paste the Stripe Payment Link here (https://donate.stripe.com/...).
    /// While it is empty the item is hidden everywhere.
    static let supportURL = ""

    static let title = "Support development"
    static let line = "Orbit is free and open source. If it helps you, you can support its development."
    static let button = "Donate"

    /// Web pages only, and only when a value is set.
    static func url(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Replaced in tests. The default opens the in-app browser window that Missions uses.
    @MainActor static var opener: @MainActor (URL, String) -> Void = { MissionLinks.open($0, title: $1) }

    @MainActor static func open(_ url: URL) { opener(url, "Support development") }
}

struct SupportDevelopmentSection: View {
    enum Placement { case settings, about }
    var placement: Placement = .settings
    var supportURL: String = SupportDevelopment.supportURL
    var open: @MainActor (URL) -> Void = { SupportDevelopment.open($0) }

    /// False while no support URL is set: nothing is drawn.
    var isVisible: Bool { SupportDevelopment.url(supportURL) != nil }

    var body: some View {
        if let url = SupportDevelopment.url(supportURL) {
            switch placement {
            case .settings:
                Section(SupportDevelopment.title) { content(url) }
            case .about:
                VStack(spacing: 8) { content(url) }
            }
        }
    }

    @ViewBuilder private func content(_ url: URL) -> some View {
        Text(SupportDevelopment.line)
            .font(placement == .about ? .callout : .body)
            .multilineTextAlignment(placement == .about ? .center : .leading)
            .foregroundStyle(DesignTokens.textSecondary)
        EventButton(id: placement == .about ? "AboutView.support_development" : "SettingsView.support_development",
                    surface: placement == .about ? "AboutView" : "settings", SupportDevelopment.button) { open(url) }
            .accessibilityIdentifier("support-development-button")
    }
}
