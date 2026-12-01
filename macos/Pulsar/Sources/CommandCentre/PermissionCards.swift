import SwiftUI

struct PermissionCard: View {
    var prompt: PermissionPrompt
    @ObservedObject var center: PermissionCenter = .shared
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(prompt.name).font(.headline)
            WaitingOnYou()
            Text(prompt.tool + (prompt.command.isEmpty ? "" : ": " + prompt.shownCommand))
                .font(.caption.monospaced()).textSelection(.enabled)
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain).accessibilityIdentifier("permission-" + prompt.id)
    }
    @ViewBuilder private var buttons: some View {
        if prompt.hosted {
            Button("Allow once") { center.userClicked(prompt.id, choice: .once) }.disabled(prompt.canAllowOnce == false)
            Button("Always allow (this project)") { center.userClicked(prompt.id, choice: .project) }
                .disabled(prompt.exactRule == nil)
                .help(prompt.exactRule ?? "This call cannot be saved as an exact rule. Use Allow once.")
            Button("Deny") { center.userClicked(prompt.id, choice: .deny) }
        }
        Button("Open session") { SessionLink.open(prompt.session) }.disabled(!SessionLink.canOpen(prompt.session))
    }
}

struct PermissionCards: View {
    @ObservedObject var center: PermissionCenter = .shared
    var body: some View {
        if !center.pending.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(center.pending) { PermissionCard(prompt: $0, center: center) }
                    if let error = center.error { Text(error).font(.caption).foregroundStyle(.red) }
                }.padding(8)
            }.frame(maxHeight: 260)
        }
    }
}
