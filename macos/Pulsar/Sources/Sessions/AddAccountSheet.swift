import SwiftUI

/// What the Add-account sheet shows for the name typed so far.
struct AddAccountForm {
    static let helper = "A name you’ll recognise, like Work or your email. \(AppName.short) makes a folder for this account’s sign-in."
    var typed: String
    var existing: ClaudeAccounts.State

    var folder: String? { ClaudeAccounts.folderName(for: typed) }
    var isDuplicate: Bool { folder.map { ClaudeAccounts.isTaken($0, in: existing) } ?? false }
    var canAdd: Bool { folder != nil && !isDuplicate }
    var savedAs: String? { folder.map { "Saved as: " + $0 } }
    /// Inline problem with the current name; nil while the field is empty or the name is fine.
    var message: String? {
        guard !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard let folder else { return "Use at least one letter or number." }
        return isDuplicate ? "An account saved as \(folder) already exists." : nil
    }
}

struct AddAccountSheet: View {
    @Binding var name: String
    let existing: ClaudeAccounts.State
    let onCancel: () -> Void
    let onAdd: (String) -> Void
    @FocusState private var focused: Bool

    private var form: AddAccountForm { AddAccountForm(typed: name, existing: existing) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add account").font(.headline)
            TextField("Account name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .accessibilityIdentifier("AddAccountSheet.name")
                .onSubmit(add)
            Text(AddAccountForm.helper).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let savedAs = form.savedAs {
                Text(savedAs).font(.caption.monospaced()).foregroundStyle(DesignTokens.textSecondary)
            }
            if let message = form.message {
                Text(message).font(.caption).foregroundStyle(DesignTokens.danger)
            }
            HStack {
                Spacer()
                EventButton(id: "AddAccountSheet.cancel", surface: "settings", "Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(SecondaryButtonStyle())
                EventButton(id: "AddAccountSheet.add", surface: "settings", "Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!form.canAdd)
            }
        }
        .padding(20)
        .frame(width: 420)
        .foregroundStyle(DesignTokens.text)
        .background(DesignTokens.surface)
        .onAppear { focused = true }
    }

    private func add() {
        guard form.canAdd, let folder = form.folder else { return }
        onAdd(folder)
    }
}
