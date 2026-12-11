import Foundation

/// Which backend the in-app chat talks to. Claude Code is the default; Codex is offered only
/// when its CLI is installed. The choice is saved, and switching starts a new conversation.
enum ChatProviderChoice: String, CaseIterable, Identifiable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex-exec"
    static let key = "chat.provider"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    /// The saved choice. Codex falls back to Claude Code when its CLI is not found, so a
    /// removed install never leaves the chat pointing at nothing.
    static func saved(in defaults: UserDefaults, codexAvailable: Bool) -> ChatProviderChoice {
        let stored = defaults.string(forKey: key).flatMap(ChatProviderChoice.init(rawValue:)) ?? .claudeCode
        return stored == .codex && !codexAvailable ? .claudeCode : stored
    }
    static func save(_ choice: ChatProviderChoice, in defaults: UserDefaults) {
        defaults.set(choice.rawValue, forKey: key)
    }
}
