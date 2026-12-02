import SwiftUI

/// Only explicit Settings actions change account assignments or open the CLI's login.
struct ClaudeAccountsView: View {
    @ObservedObject private var connection = ClaudeConnection.shared
    @State private var state = ClaudeAccounts.State()
    @State private var name = ""
    @State private var prefix = ""
    @State private var mappingAccount = "default"
    @State private var statuses: [String: ClaudeCLIStatus] = [:]
    @State private var availability: [OverflowKind: String] = [:]
    @State private var error: String?
    @State private var checking = false
    @State private var removing: String?
    private let store = ClaudeAccounts(home: UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser)
    private var names: [String] { ["default"] + state.accounts }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Accounts").font(.headline)
            accountPicker("Orchestrator home", value: state.orchestrator ?? state.selected) { value in
                perform {
                    let account = ClaudeAccount(value)!
                    try store.pinOrchestrator(account)
                    NativeChatModel.shared.changeAccount(account)
                    Task { await connection.check() }
                }
            }
            Text("Changing the Orchestrator home starts a new conversation.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
            ForEach(names, id: \.self) { value in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(ClaudeAccount(value)!.label).fontWeight(.medium)
                        Spacer()
                        EventButton(id: "ClaudeAccountsView.re_login", surface: "settings", "Re-login…") { perform { try login(ClaudeAccount(value)!) } }
                        if value != "default" { EventButton(id: "ClaudeAccountsView.remove", surface: "settings", "Remove…") { removing = value } }
                    }
                    Text(statuses[value]?.accountSummary ?? "Email: unknown · Plan: unknown · Usage: unknown")
                        .foregroundStyle(DesignTokens.textSecondary).textSelection(.enabled)
                    if statuses[value]?.usesConfiguredAPI == true {
                        Text("API billing configured in CLI · billed per use").foregroundStyle(DesignTokens.textSecondary)
                    }
                }.font(.caption)
            }
            HStack {
                TextField("Account name", text: $name)
                EventButton(id: "ClaudeAccountsView.add_account", surface: "settings", "+ Add account") { perform {
                    let account = try store.add(name)
                    try login(account)
                    name = ""
                } }.disabled(name.isEmpty)
                EventButton(id: "ClaudeAccountsView.task", surface: "settings", checking ? "Checking…" : "Check accounts") { Task { await refresh() } }.disabled(checking)
            }
            Text("Login opens the CLI in Terminal with this account’s own config directory. Pulsar stores account names and routing only. Plan, email and usage are read-only CLI reports; unavailable fields show unknown.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Divider()
            Text("Work assignment").font(.subheadline)
            accountPicker("Default worker account", value: state.selected) { value in perform { try store.select(ClaudeAccount(value)!) } }
            Grid(alignment: .leading) {
                GridRow { Text("Folder path prefix"); Text("Account"); Text("") }.font(.caption.bold())
                ForEach(state.mappings, id: \.prefix) { rule in
                    GridRow {
                        Text(rule.prefix).lineLimit(1).truncationMode(.middle).help(rule.prefix)
                        accountPicker("", value: rule.account) { value in perform { try store.map(rule.prefix, to: ClaudeAccount(value)!) } }
                        EventButton(id: "ClaudeAccountsView.remove_2", surface: "settings", "Remove") { perform { try store.unmap(rule.prefix) } }
                    }.font(.caption)
                }
            }
            HStack {
                TextField("~/code/client-project", text: $prefix)
                accountPicker("Account", value: mappingAccount) { mappingAccount = $0 }
                EventButton(id: "ClaudeAccountsView.add_rule", surface: "settings", "Add rule") { perform { try store.map(prefix, to: ClaudeAccount(mappingAccount)!); prefix = "" } }.disabled(prefix.isEmpty)
            }
            Text("Longest folder prefix wins; otherwise the default worker account is used. For example: ~/code/client-project → Work; ~/code/side-project → Personal. Queued and running sessions keep their assigned account.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Divider()
            Text("Overflow").font(.subheadline)
            Picker("On a usage limit", selection: Binding(get: { state.limitAction }, set: { action in
                perform { try store.configureOverflow(state.overflow, action: action) }
            })) { ForEach(LimitAction.allCases, id: \.self) { Text($0.label).tag($0) } }
            ForEach(Array(state.overflow.enumerated()), id: \.element) { index, source in
                HStack {
                    Text("\(index + 1). \(source.label)")
                    Text(availability[source] ?? "unknown").foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    EventButton(id: "ClaudeAccountsView.press", surface: "settings", "↑") { moveOverflow(index, by: -1) }.disabled(index == 0).accessibilityLabel("Move up")
                    EventButton(id: "ClaudeAccountsView.press_2", surface: "settings", "↓") { moveOverflow(index, by: 1) }.disabled(index == state.overflow.count - 1).accessibilityLabel("Move down")
                    EventButton(id: "ClaudeAccountsView.remove_3", surface: "settings", "Remove") { saveOverflow(state.overflow.filter { $0 != source }) }
                }.font(.caption)
            }
            Menu("Add overflow source") {
                ForEach(OverflowKind.allCases.filter { !state.overflow.contains($0) }, id: \.self) { source in
                    EventButton(id: "ClaudeAccountsView.saveoverflow", surface: "settings", source.label) { saveOverflow(state.overflow + [source]) }
                }
            }
            Text("When the mapped account hits its limit, Wait for reset pauses work. Use overflow tries the ordered available sources: an API key configured in the CLI itself (billed per use; Pulsar only detects it), Codex, or local models. An empty or unavailable overflow list waits for reset. Pulsar never automatically moves work to another subscription account to get around a usage limit. Switching a workspace to another account is a manual choice in Settings only.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if let error { Text(UserFacingText.line(error)).font(.caption) }
            if let error = connection.loginError { Text(UserFacingText.line(error)).font(.caption) }
        }.padding(12).task { await refresh() }
        .confirmationDialog("Remove \(removing ?? "account")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            EventButton(id: "ClaudeAccountsView.remove_record_only", surface: "settings", "Remove record only") { remove(deleteFolder: false) }
            EventButton(id: "ClaudeAccountsView.remove_record_and_account_folder", surface: "settings", "Remove record and account folder", role: .destructive) { remove(deleteFolder: true) }
            EventButton(id: "ClaudeAccountsView.cancel", surface: "settings", "Cancel", role: .cancel) { removing = nil }
        } message: { Text("Folder deletion removes this account’s CLI login and history. Assignments using it return to Default. The default CLI folder is never deleted.") }
    }
    private func accountPicker(_ title: String, value: String, set: @escaping (String) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: set)) {
            ForEach(names, id: \.self) { Text(ClaudeAccount($0)!.label).tag($0) }
        }
    }
    private func remove(deleteFolder: Bool) {
        guard let value = removing, let account = ClaudeAccount(value) else { return }
        perform {
            try store.remove(account, deleteFolder: deleteFolder)
            NativeChatModel.shared.changeAccount(try store.orchestrator())
            if mappingAccount == value { mappingAccount = "default" }
            Task { await connection.check() }
        }
        removing = nil
    }
    private func saveOverflow(_ sources: [OverflowKind]) { perform { try store.configureOverflow(sources, action: state.limitAction) } }
    private func moveOverflow(_ index: Int, by offset: Int) {
        var sources = state.overflow; sources.swapAt(index, index + offset); saveOverflow(sources)
    }
    private func perform(_ action: () throws -> Void) {
        do { try action(); state = try store.load(); error = nil } catch { self.error = error.localizedDescription }
    }
    private func login(_ account: ClaudeAccount) throws {
        try store.prepare(account)
        guard let cli = ClaudeCLIResolver().resolve() else { throw CocoaError(.fileNoSuchFile) }
        connection.openLoginInTerminal(command: account.loginCommand(cli: cli, home: store.home))
    }
    @MainActor private func refresh() async {
        checking = true; defer { checking = false }
        do {
            state = try store.load()
            if UISnapshotMode.enabled {
                statuses = ["default": UISnapshotMode.connectionStatus()]
                return
            }
            for value in names { statuses[value] = await ClaudeCLI().status(account: ClaudeAccount(value)!) }
            let work = OverflowWork(prompt: "", cwd: store.home, account: try store.orchestrator())
            for source in OverflowRouter().sources { availability[source.kind] = await source.availability(for: work).reason }
        } catch { self.error = error.localizedDescription }
    }
}
