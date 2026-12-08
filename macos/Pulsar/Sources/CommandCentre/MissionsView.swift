import AppKit
import SwiftUI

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
