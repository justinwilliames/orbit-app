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
                if slack.signedIn {
                    Button("Sign out of Slack") { slack.signOut() }.buttonStyle(GhostButtonStyle()).disabled(slack.signingOut)
                } else {
                    Button("Connect Slack") { ModuleLayoutStore.shared.reveal(.slack); AppDelegate.shared?.openCommandCentre() }
                }
            }
            HStack {
                Text(orchestrator.signedIn ? "Connected to the Claude app" : "Claude app not connected")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: DesignTokens.Space.sm)
                if orchestrator.signedIn {
                    Button("Sign out of the Claude app") { orchestrator.signOut() }.buttonStyle(GhostButtonStyle()).disabled(orchestrator.signingOut)
                } else {
                    Button("Connect the Claude app") { ModuleLayoutStore.shared.reveal(.chat); AppDelegate.shared?.openCommandCentre() }
                }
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
