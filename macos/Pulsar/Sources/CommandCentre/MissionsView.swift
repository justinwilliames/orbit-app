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
    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 0) {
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
            EventButton(id: "MissionsView.choose_extra_missions_file", surface: "missions", "Choose extra missions file…") {
                let panel = NSOpenPanel(); panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url { asksLog = url.path }
            }
            Text("Only requests sent by Orchestrator appear in Needs you.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Text("Outward approvals always require a preview and explicit confirmation.").font(.caption)
        }
    }
}
