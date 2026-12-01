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

    @MainActor static func chat(_ context: SessionContext) {
        present()
        ChiefOfStaffWebModel.shared.accept(context.block(), sessionId: context.id, title: context.title)
    }

    @MainActor private static func present() {
        AppDelegate.shared?.openCommandCentre()
        NotificationCenter.default.post(name: showOrchestrator, object: nil)
    }

    @MainActor static func open(_ ref: String?) {
        guard let ref, canOpen(ref) else { return }
        if let row = LiveSessionStore.shared.snapshot.sessions.first(where: {
            $0.id == ref && $0.cliSessionId == $0.id && ($0.parentId == nil || $0.modelRoute != nil)
        }) {
            present()
            HeadlessSessionLogs.shared.open(row)
            return
        }
        Task {
            let node = await Task.detached(priority: .utility) {
                let snapshot = AgentMapReader().build()
                return (snapshot.seatNodes + snapshot.workloadNodes + snapshot.allNodes).first { $0.matches(sessionRef: ref) }
            }.value
            if let node { open(node) }
            else {
                present()
                ChiefOfStaffWebModel.shared.accept(SessionContext(id: ref, title: "source unknown", ask: "")
                    .block(remoteControlRequest: true), sessionId: ref)
            }
        }
    }

    @MainActor static func openHostSession(_ id: String) { open(id) }

    @MainActor static func open(_ node: AgentNode) {
        present()
        if NativeChatSettings.enabled() {
            ChiefOfStaffWebModel.shared.accept(node.context.block(), sessionId: node.id, title: node.title)
        } else if let url = panelURL(remoteControl: node.remoteControl, bridge: node.bridgeSessionId, id: node.id) {
            ChiefOfStaffWebModel.shared.openSession(url)
        } else {
            ChiefOfStaffWebModel.shared.accept(node.context.block(remoteControlRequest: true), sessionId: node.id)
        }
    }

    @MainActor static func openInClaudeApp(_ id: String) {
        guard canOpen(id), let url = URL(string: "claude://claude.ai/epitaxy/\(id)") else { return }
        AppLedger.noteHandoff(app: "claude", cause: "pulsar-explicit")
        NSWorkspace.shared.open(url)
    }
}
