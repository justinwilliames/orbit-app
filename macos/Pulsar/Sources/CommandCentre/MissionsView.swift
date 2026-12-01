import AppKit
import SwiftUI

extension WorkloadCardItem {
    static func mission(_ mission: Mission) -> Self {
        let node = AgentNode(id: mission.id, title: mission.title, depth: 0, role: .program, region: nil,
            state: mission.column == .active ? .running : mission.column == .waiting ? .waiting : mission.column == .done ? .done : .idle,
            detail: mission.summary, openPRs: 0, lastActivityAt: mission.latest.updatedAt.timeIntervalSince1970 * 1000, children: [])
        return WorkloadCardItem(node: node, mission: mission, section: mission.latest.section)
    }
}

struct ProgramsBoard: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    @ObservedObject var store: AgentMapStore
    @ObservedObject var presentation: WorkloadPresentation
    var waitingRequest = 0
    var initialAskID: String?
    var showCompleted = false
    @ObservedObject private var launcher = SessionLauncherService.shared
    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 0) {
                // Sessions waiting for one click because automatic starts are off.
                ForEach(launcher.queued, id: \.id) { request in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(SessionTitle.plain(request.title)).pulsarText(.body)
                            Text("Pending: \(request.taskKind?.rawValue ?? "reasoning") route checked after approval").font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                            if let triage = request.triage { Text(triage.summary).font(.caption2).foregroundStyle(DesignTokens.textSecondary).lineLimit(1) }
                        }
                        AccountNameTag(name: request.account)
                        Spacer()
                        Button("Start session") { Task { await launcher.approve(request.id) } }.disabled(!connection.connected)
                    }.padding(.horizontal, 20).padding(.vertical, 6)
                }
                AnswerInboxView(waitingRequest: waitingRequest, initialAskID: initialAskID, showCompleted: showCompleted)
            }
        }
    }
}

struct MissionInspector: View {
    let mission: Mission
    @ObservedObject var presentation: WorkloadPresentation
    var body: some View { AnswerInboxView() }
}

struct MissionSettingsView: View {
    @AppStorage("missions.asksLog") private var asksLog = "~/.claude/pulsar/asks-log.md"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Missions").font(.headline)
            Button("Choose extra missions file…") {
                let panel = NSOpenPanel(); panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url { asksLog = url.path }
            }
            Text("Missions come from your Claude Code sessions. Add a file only for extra history.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Text("Outward approvals always require a preview and explicit confirmation.").font(.caption)
        }
    }
}
