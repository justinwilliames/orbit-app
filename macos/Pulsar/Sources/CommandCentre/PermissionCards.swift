import SwiftUI

struct PermissionCard: View {
    var prompt: PermissionPrompt
    @ObservedObject var center: PermissionCenter = .shared
    @WindowObservedObject private var sessions = LiveSessionStore.shared
    private var account: String? {
        prompt.account.flatMap { ClaudeAccount($0)?.label } ?? sessions.snapshot.sessions.first { $0.id == prompt.session || $0.cliSessionId == prompt.session || (prompt.cliSession != nil && $0.cliSessionId == prompt.cliSession) }?.accountLabel
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(prompt.name).font(.headline).fixedSize(horizontal: false, vertical: true)
            if prompt.state == "timeout" {
                Label("Permission expired", systemImage: "clock.badge.exclamationmark").font(.subheadline.bold())
                Text("No access was granted. Ask Orchestrator to request permission again.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            } else if prompt.state == "waiting" { WaitingOnYou() }
            Text("Session: " + prompt.session).font(.caption).textSelection(.enabled)
            Text("Account: " + (account ?? "Unknown — account not recorded")).font(.caption)
            Text("Operation: " + prompt.tool).font(.caption.bold())
            Text("Exact scope: " + (prompt.command.isEmpty ? "See request input below" : prompt.command))
                .font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text("Project: " + (prompt.project.isEmpty ? "Unknown — project not recorded" : prompt.project))
                .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if prompt.command.isEmpty, let input = String(data: prompt.input, encoding: .utf8), !input.isEmpty {
                Text(input).font(.caption.monospaced()).textSelection(.enabled)
            }
            if prompt.hosted && prompt.state == "waiting" {
                HStack(spacing: 12) {
                    Button("Allow once") { center.userClicked(prompt.id, choice: .once) }
                        .buttonStyle(PrimaryButtonStyle()).disabled(prompt.canAllowOnce == false)
                    Button("Deny", role: .destructive) { center.userClicked(prompt.id, choice: .deny) }
                        .buttonStyle(SecondaryButtonStyle())
                }
                Divider()
                Text("Lasting permission").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                if let rule = prompt.exactRule {
                    Button { center.userClicked(prompt.id, choice: .project) } label: {
                        Text("Always allow in \(prompt.project): \(rule)")
                            .font(.caption).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                    }.buttonStyle(GhostButtonStyle())
                } else {
                    Text("This request cannot be saved as an exact rule.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                }
            }
            Button("Ask Orchestrator") { SessionLink.ask(title: prompt.name, status: prompt.command.isEmpty ? prompt.tool : prompt.command, sessionID: prompt.session) }
                .font(.caption).buttonStyle(GhostButtonStyle())
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.warningTint, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain).accessibilityIdentifier("permission-" + prompt.id)
    }
}

/// The full decision is owned by Needs you. This summary never changes the chat header position.
struct PermissionSummary: View {
    @ObservedObject var center: PermissionCenter = .shared
    var body: some View {
        if let prompt = center.pending.first {
            Button {
                ModuleLayoutStore.shared.reveal(.missions)
                NotificationCenter.default.post(name: AnswerInboxView.focusWaiting, object: prompt.id)
            } label: {
                Label("Permission: \(prompt.name) · Review in Needs you" + (center.pending.count > 1 ? " (\(center.pending.count))" : ""), systemImage: "hand.raised.fill")
                    .font(.caption).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(GhostButtonStyle()).padding(10)
        }
    }
}
