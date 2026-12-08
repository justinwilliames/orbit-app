import AppKit
import Foundation

struct SessionContext: Equatable, Sendable {
    var id: String
    var title: String
    var ask: String
    var suggestedReply: String = ""
    var section: String? = nil

    func block(remoteControlRequest: Bool = false) -> String {
        var lines = ["[Pulsar session]", "Title: \(title)", "Local id: \(id)"]
        if let section { lines.append("Section: \(section)") }
        lines += ["Ask: \(ask)", "Suggested reply: \(suggestedReply)"]
        if remoteControlRequest { lines.append("turn on Remote Control for \(id)") }
        lines.append("[/Pulsar session]")
        return lines.joined(separator: "\n")
    }
}

enum SessionLink {
    static let showOrchestrator = Notification.Name("Pulsar.showOrchestrator")

    static func canOpen(_ ref: String?) -> Bool {
        guard let ref else { return false }
        return !ref.isEmpty && ref.count <= 128
            && ref.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func panelURL(remoteControl: Bool?, bridge: String?, id: String) -> URL? {
        guard remoteControl == true, canOpen(bridge ?? id) else { return nil }
        return URL(string: "https://claude.ai/code/\(bridge ?? id)")
    }

    static let developerActionsKey = "advanced.showDeveloperActions"
    static func developerActions(in defaults: UserDefaults = UISnapshotMode.defaults) -> Bool {
        defaults.bool(forKey: developerActionsKey)
    }

    static func contextLine(title: String, status: String) -> String {
        let name = UserFacingText.line(title, fallback: "this work")
        let detail = UserFacingText.line(status, fallback: "Please review its current status.")
        return UserFacingText.line("About \(name): \(detail)", fallback: "Please review this work with me.")
    }

    @MainActor static func ask(title: String, status: String, sessionID: String = "") {
        present()
        ChiefOfStaffWebModel.shared.accept(contextLine(title: title, status: status), sessionId: sessionID, title: UserFacingText.line(title, fallback: "Session"))
    }

    /// Starts a message about one piece of work. The user finishes and sends it.
    static func aboutLine(_ title: String) -> String {
        "About " + title.split(whereSeparator: \.isWhitespace).joined(separator: " ") + ": "
    }
    @MainActor static func about(_ title: String, hint: String? = nil) {
        present()
        ChiefOfStaffWebModel.shared.accept(aboutLine(title), sessionId: "", title: title, hint: hint)
    }

    /// Opens the Orchestrator chat with `text` staged in its composer and the cursor there. Never sends.
    @MainActor static func draft(_ text: String, title: String) {
        present()
        ChiefOfStaffWebModel.shared.accept(text, sessionId: "", title: UserFacingText.line(title, fallback: "Missions"))
        if NativeChatSettings.enabled() { NativeChatModel.shared.focusComposer() }
    }

    @MainActor static func chat(_ context: SessionContext) {
        ask(title: context.title, status: context.ask, sessionID: context.id)
    }

    @MainActor private static func present() {
        if !UISnapshotMode.enabled { AppDelegate.shared?.openCommandCentre() }
        NotificationCenter.default.post(name: showOrchestrator, object: nil)
    }

    // All default card, map and row links lead back to the user's Orchestrator.
    @MainActor static func open(_ ref: String?) {
        guard let ref, canOpen(ref) else { return }
        if let row = LiveSessionStore.shared.snapshot.sessions.first(where: { $0.id == ref || $0.cliSessionId == ref }) {
            ask(title: row.displayTitle, status: row.status, sessionID: ref)
        } else {
            ask(title: "this session", status: "Please review its current status.", sessionID: ref)
        }
    }

    @MainActor static func openHostSession(_ id: String) { open(id) }
    @MainActor static func open(_ node: AgentNode) { chat(node.context) }

    @MainActor static func openInClaudeApp(_ id: String) {
        guard developerActions(), canOpen(id), let url = URL(string: "claude://claude.ai/epitaxy/\(id)") else { return }
        AppLedger.noteHandoff(app: "claude", cause: "pulsar-explicit")
        NSWorkspace.shared.open(url)
    }
}
