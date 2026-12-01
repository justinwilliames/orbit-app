import SwiftUI

/// One inline line under the header saying what changed in this build, so a user knows what
/// to try. It reads the bundled whats-new.json, shows once per build id, and a click dismisses
/// it. Not a pop-up: it sits in the layout and pushes nothing over other apps.
struct WhatsNewBar: View {
    struct Note: Decodable, Equatable { let id: String; let summary: String }
    @AppStorage("whatsNew.dismissedID") private var dismissedID = ""
    private let note: Note?

    init(note: Note? = WhatsNewBar.bundled()) { self.note = note }

    static func bundled() -> Note? {
        guard let url = PulsarResources.url(forResource: "whats-new", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Note.self, from: data)
    }

    static func shouldShow(_ note: Note?, dismissedID: String) -> Bool {
        guard let note, !note.summary.isEmpty else { return false }
        return note.id != dismissedID
    }

    var body: some View {
        if Self.shouldShow(note, dismissedID: dismissedID), let note {
            Button { dismissedID = note.id } label: {
                HStack(spacing: DesignTokens.Space.sm) {
                    Text(note.summary).pulsarText(.label).foregroundStyle(DesignTokens.textPrimary)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Text("Dismiss").pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                }
                .padding(.horizontal, DesignTokens.Space.lg).padding(.vertical, DesignTokens.Space.sm)
                .background(DesignTokens.surfaceAlt)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("What's new in this build. Click to dismiss.")
            .accessibilityLabel("What's new: " + note.summary)
            .accessibilityHint("Dismisses this note")
        }
    }
}
