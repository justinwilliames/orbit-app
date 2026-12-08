import SwiftUI

/// Shared panel controls in the single Settings scene and first-run setup.
struct ModulePanelSettings: View {
    @ObservedObject var slack: SlackWebModel
    var openPulsarTeam: () -> Void = { ModuleLayoutStore.shared.reveal(.chat); AppDelegate.shared?.openCommandCentre() }
    var openSlack: () -> Void = { ModuleLayoutStore.shared.reveal(.slack); AppDelegate.shared?.openCommandCentre() }
    @ObservedObject private var orchestrator = ChiefOfStaffWebModel.shared
    @AppStorage("commandCentre.slackZoom") private var slackZoom = 0.85
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
            HStack {
                Text("Slack").font(.system(size: 13))
                Text(slack.signedIn ? "Signed in to Slack" + (slack.workspaceName.map { " · \($0)" } ?? "") : "Not signed in")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: DesignTokens.Space.sm)
                EventButton(id: "ModulePanelSettings.press", surface: "settings", slack.signedIn ? "Sign out" : "Connect Slack") {
                    if slack.signedIn { slack.signOut() } else { openSlack() }
                }
                    .buttonStyle(GhostButtonStyle()).disabled(slack.signingOut)
            }
            HStack {
                Text("Claude app").font(.system(size: 13))
                Text(orchestrator.signedIn ? "Connected to the Claude app" : "Claude app not connected")
                    .font(.system(size: 12)).foregroundStyle(DesignTokens.textSecondary)
                Spacer(minLength: DesignTokens.Space.sm)
                EventButton(id: "ModulePanelSettings.press_2", surface: "settings", orchestrator.signedIn ? "Sign out" : "Connect the Claude app") {
                    if orchestrator.signedIn { orchestrator.signOut() } else { openPulsarTeam() }
                }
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
