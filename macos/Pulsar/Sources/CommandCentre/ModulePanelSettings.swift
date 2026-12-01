import SwiftUI

/// Shared panel controls in the single Settings scene and first-run setup.
struct ModulePanelSettings: View {
    @ObservedObject var slack: SlackWebModel
    @ObservedObject private var orchestrator = ChiefOfStaffWebModel.shared
    @AppStorage("commandCentre.slackZoom") private var slackZoom = 0.85
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
            Text("Slack").font(.system(size: 13))
            HStack {
                Text(slack.signedIn ? "Signed in to Slack" + (slack.workspaceName.map { " · \($0)" } ?? "") : "Not signed in")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: DesignTokens.Space.sm)
                Button("Sign out of Slack") { slack.signOut() }.disabled(!slack.signedIn)
                    .buttonStyle(GhostButtonStyle()).disabled(slack.signingOut)
            }
            HStack {
                Text(orchestrator.signedIn ? "Signed in to claude.ai" : "Not signed in to claude.ai")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: DesignTokens.Space.sm)
                Button("Sign out of claude.ai") { orchestrator.signOut() }.disabled(!orchestrator.signedIn)
                    .buttonStyle(GhostButtonStyle()).disabled(orchestrator.signingOut)
            }
            HStack {
                Text("Text size").font(.system(size: 12))
                Spacer(minLength: DesignTokens.Space.sm)
                Picker("Text size", selection: $slackZoom) {
                    Text("Smaller").tag(0.8)
                    Text("Default").tag(0.85)
                    Text("Larger").tag(1.0)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                .frame(width: DesignTokens.Layout.zoomPicker)
            }
        }
        .padding(DesignTokens.Space.card)
        .modifier(CardStyle())
    }
}
