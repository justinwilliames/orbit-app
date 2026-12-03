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

struct MissionSettingsView: View {
    @AppStorage("missions.asksLog") private var asksLog = "~/.claude/pulsar/asks-log.md"
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Missions").font(.headline)
            EventButton(id: "MissionsView.choose_extra_missions_file", surface: "missions", "Choose asks history file…") {
                let panel = NSOpenPanel(); panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url { asksLog = url.path }
            }
            Text("Missions shows the work log the Orchestrator writes. Requests that need your answer are in the menu bar under Needs you.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Text("Outward approvals always require a preview and explicit confirmation.").font(.caption)
        }
    }
}
