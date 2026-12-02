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
        func oneLine(_ value: String, limit: Int) -> String {
            String(value.split(whereSeparator: { $0.isNewline }).joined(separator: " ").prefix(limit))
        }
        let name = oneLine(title, limit: 120)
        let detail = oneLine(status, limit: 240)
        return "About \(name.isEmpty ? "this work" : name): \(detail.isEmpty ? "Please review its current status." : detail)"
    }

    @MainActor static func ask(title: String, status: String, sessionID: String = "") {
        present()
        ChiefOfStaffWebModel.shared.accept(contextLine(title: title, status: status), sessionId: sessionID, title: title)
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
            ask(title: "work \(ref)", status: "Please review its current status.", sessionID: ref)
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
