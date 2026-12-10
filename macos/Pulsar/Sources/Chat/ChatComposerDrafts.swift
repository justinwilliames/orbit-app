import Foundation

/// The unsent draft, kept across app restarts. One key for now; when conversations get ids,
/// key it by conversation id. Only the shared chat model saves here, so tests never do.
@MainActor
enum ChatComposerDrafts {
    static let key = "chat.composer.draft.v1"
    /// Drafts longer than this are cut when saved; the composer keeps the full text in memory.
    static let maxCharacters = 50_000
    static var defaults: UserDefaults = UISnapshotMode.defaults

    static func save(_ draft: String) {
        if draft.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(String(draft.prefix(maxCharacters)), forKey: key) }
    }
    static func restore() -> String? {
        guard let text = defaults.string(forKey: key), !text.isEmpty else { return nil }
        return text
    }
}
