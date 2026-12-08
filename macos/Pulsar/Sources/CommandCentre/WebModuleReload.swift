import Foundation

/// What sits over a web module's page. Once the page has shown, nothing does: a view left
/// over a WKWebView, even a clear one that ignores hits, stood between the user and
/// claude.ai after the loader cleared (8 Dec 2026).
enum WebModuleOverlay: Equatable {
    case loading, failed, none

    static func state(contentShown: Bool, failed: Bool) -> WebModuleOverlay {
        if failed { return .failed }
        return contentShown ? .none : .loading
    }

    /// Claude.ai has no loading state at all: it loads in place, in view. Only a failure
    /// covers it (Justin, 8 Dec 2026: the loader "just makes it worse").
    static func claudeState(failed: Bool) -> WebModuleOverlay { failed ? .failed : .none }
}

/// Modules that embed a web page, and how the module bar reloads them in place.
@MainActor
enum WebModuleReload {
    /// Slack always embeds its web client. The Orchestrator embeds claude.ai unless the
    /// native chat is on.
    static func isWebModule(_ id: ModuleID, nativeChat: Bool = NativeChatSettings.enabled()) -> Bool {
        switch id {
        case .slack: return true
        case .chat: return !nativeChat
        case .missions, .map, .cast, .systemHealth: return false
        }
    }

    /// Reload the module's own web view. Same view, same website data store: the
    /// signed-in session stays.
    static func reload(_ id: ModuleID) {
        guard isWebModule(id) else { return }
        switch id {
        case .chat: ChiefOfStaffWebModel.shared.reloadInPlace()
        case .slack: SlackWebModel.shared.reloadInPlace()
        default: break
        }
    }
}
