import SwiftUI

struct PaneHealthBanner: View {
    let pane: String
    let signedIn: Bool
    let failed: Bool
    let offline: Bool
    let updatedAt: Date?
    let retry: () -> Void
    var body: some View {
        HStack {
            if failed {
                Label(offline ? "\(pane) offline · Stale" : "\(pane) couldn’t load · Stale", systemImage: "exclamationmark.triangle")
                EventButton(id: "PaneHealthBanner.retry", surface: "PaneHealthBanner", "Retry", action: retry)
            } else if !signedIn {
                Label("\(pane) signed out", systemImage: "person.crop.circle.badge.exclamationmark")
                EventButton(id: "PaneHealthBanner.sign_in", surface: "PaneHealthBanner", "Sign in", action: retry)
            }
            Spacer()
            // When the web page last loaded; its content updates itself after that.
            if let updatedAt { Text(LiveFreshness.pageLabel(updatedAt)) }
        }.font(.caption).foregroundStyle(DesignTokens.textSecondary).padding(6)
    }
}

enum LiveFreshness {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return formatter
    }()
    static func pageLabel(_ date: Date) -> String { "Page loaded " + formatter.string(from: date) }
    static func label(_ date: Date?) -> String {
        guard let date else { return "Waiting for updates" }
        return "Updated " + formatter.string(from: date)
    }
}

struct LiveReaderBanner: View {
    let error: String
    let freshness: String
    let retry: () -> Void
    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Label(UserFacingText.line(error, fallback: "Updates are temporarily unavailable"), systemImage: "exclamationmark.triangle")
                Text(UserFacingText.line(freshness))
            }
            Spacer()
            EventButton(id: "PaneHealthBanner.retry_2", surface: "PaneHealthBanner", "Retry", action: retry)
        }.font(.caption).padding(8).background(DesignTokens.accentTint)
            .accessibilityElement(children: .contain)
    }
}
