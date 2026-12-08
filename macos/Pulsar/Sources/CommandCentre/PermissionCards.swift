import SwiftUI

struct PermissionCard: View {
    var prompt: PermissionPrompt
    @ObservedObject var center: PermissionCenter = .shared
    @WindowObservedObject private var sessions = LiveSessionStore.shared
    private var account: String? {
        prompt.account.flatMap { ClaudeAccount($0)?.label } ?? sessions.snapshot.sessions.first { $0.id == prompt.session || $0.cliSessionId == prompt.session || (prompt.cliSession != nil && $0.cliSessionId == prompt.cliSession) }?.accountLabel
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(prompt.state == "timeout" ? "Permission expired" : "Permission requested").font(.caption)
            if prompt.hosted && prompt.state == "waiting" {
                HStack {
                    EventButton(id: "PermissionCards.allow_once", surface: "PermissionCards", "Allow once") { center.userClicked(prompt.id, choice: .once) }.disabled(prompt.canAllowOnce == false)
                    EventButton(id: "PermissionCards.deny", surface: "PermissionCards", "Deny", role: .destructive) { center.userClicked(prompt.id, choice: .deny) }
                }
            }
        }.accessibilityIdentifier("permission-" + prompt.id)
    }
}

/// The full decision is owned by Needs you. This summary never changes the chat header position.
struct PermissionSummary: View {
    @ObservedObject var center: PermissionCenter = .shared
    var body: some View { EmptyView() }
}
