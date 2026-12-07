import AppKit
import SwiftUI

/// The Claude desktop app keeps its own sign-in. Lookup and open are injected so tests never touch it.
struct ClaudeDesktopApp {
    static let bundleIdentifier = "com.anthropic.claudefordesktop"
    var locate: () -> URL?
    var open: (URL) -> Void
    static let live = ClaudeDesktopApp(
        locate: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) },
        open: { NSWorkspace.shared.open($0) })
    static func flag(account label: String) -> String {
        "Claude app still uses its own sign-in. To move it too: in the Claude app, log out of Claude.ai, then sign in as \(label)."
    }
}

/// The line shown after the account for usage changes.
struct AccountUsageConfirmation: Equatable {
    var label: String
    /// nil until the CLI has reported on this account.
    var status: ClaudeCLIStatus?
    var signedIn: Bool { status?.loggedIn == true }
    var needsSignIn: Bool { status != nil && !signedIn }
    var text: String {
        let sign: String
        if let status { sign = status.loggedIn ? "Signed in as " + (status.email ?? "an unknown email") : "Not signed in" }
        else { sign = "sign-in not checked yet" }
        return "Now using \(label) for the CLI chat and new sessions · " + sign
    }
}

/// Side effects of the Accounts screen. Tests inject all of them: no CLI, Terminal, chat or Claude app.
struct AccountsServices {
    var store: ClaudeAccounts
    var setup: AccountFolderSetup
    var status: @MainActor (ClaudeAccount) async -> ClaudeCLIStatus?
    var overflow: @MainActor (ClaudeAccounts) async -> [OverflowKind: String]
    var login: @MainActor (ClaudeAccount) throws -> Void
    var changeChat: @MainActor (ClaudeAccount) -> Void
    var desktop: ClaudeDesktopApp
    /// Settings → Undo: removes only the links Orbit made and restores the user's original status line.
    var undo: @MainActor () throws -> [String] = { [] }

    @MainActor static func live() -> AccountsServices {
        let home = UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser
        let store = ClaudeAccounts(home: home)
        return AccountsServices(
            store: store,
            setup: AccountFolderSetup(home: home),
            status: { account in
                if UISnapshotMode.enabled { return account == .default ? UISnapshotMode.connectionStatus() : nil }
                return await ClaudeCLI().status(account: account)
            },
            overflow: { store in
                guard !UISnapshotMode.enabled, let account = try? store.orchestrator() else { return [:] }
                let work = OverflowWork(prompt: "", cwd: store.home, account: account)
                var result: [OverflowKind: String] = [:]
                for source in OverflowRouter().sources { result[source.kind] = await source.availability(for: work).reason }
                return result
            },
            login: { account in
                try store.prepare(account)
                guard let cli = ClaudeCLIResolver().resolve() else { throw CocoaError(.fileNoSuchFile) }
                ClaudeConnection.shared.openLoginInTerminal(command: account.loginCommand(cli: cli, home: store.home))
            },
            changeChat: { account in
                NativeChatModel.shared.changeAccount(account)
                Task { await ClaudeConnection.shared.check() }
            },
            desktop: UISnapshotMode.enabled ? ClaudeDesktopApp(locate: { nil }, open: { _ in }) : .live,
            undo: {
                let folders = AccountFolderSetup(home: home)
                if UISnapshotMode.enabled { return folders.undoAll().lines }
                return try ClaudeIntegrationInstaller().undoAccountSetup(folders: folders)
            })
    }
}

/// State and actions behind Settings → Accounts. Only explicit Settings actions change accounts or open the CLI's login.
@MainActor
final class AccountsScreenModel: ObservableObject {
    @Published var state = ClaudeAccounts.State()
    @Published var statuses: [String: ClaudeCLIStatus] = [:]
    @Published var availability: [OverflowKind: String] = [:]
    @Published var error: String?
    @Published var checking = false
    @Published var removing: String?
    @Published var showingAdd = false
    @Published var newName = ""
    /// "What changed" after an account was added.
    @Published var changes: [String] = []
    /// The account just added, offered a Sign in.
    @Published var added: ClaudeAccount?
    @Published var confirmation: AccountUsageConfirmation?
    @Published var desktopFlag: String?
    let services: AccountsServices

    init(services: AccountsServices) { self.services = services }

    var names: [String] { ["default"] + state.accounts }
    var usage: String { state.orchestrator ?? state.selected }
    var store: ClaudeAccounts { services.store }

    func perform(_ action: () throws -> Void) {
        do { try action(); state = try store.load(); error = nil } catch { self.error = error.localizedDescription }
    }

    /// What Undo did, listed under the button.
    @Published var undone: [String] = []
    func undoSetup() {
        do { undone = try services.undo(); error = nil } catch { self.error = error.localizedDescription }
    }

    func addTapped() { newName = ""; showingAdd = true }
    func cancelAdd() { showingAdd = false; newName = "" }

    func add(folder: String) {
        do {
            let account = try store.add(folder)
            showingAdd = false; newName = ""
            state = try store.load(); error = nil
            added = account
            do { changes = try services.setup.setUp(account: account).lines }
            catch { changes = []; self.error = error.localizedDescription }
        } catch { self.error = error.localizedDescription }
    }

    func setUsage(_ name: String) async {
        guard let account = ClaudeAccount(name) else { return }
        do { try store.setUsageAccount(account); state = try store.load(); error = nil }
        catch { self.error = error.localizedDescription; return }
        services.changeChat(account)
        confirmation = AccountUsageConfirmation(label: account.label, status: statuses[name])
        desktopFlag = services.desktop.locate() == nil ? nil : ClaudeDesktopApp.flag(account: account.label)
        if let status = await services.status(account) {
            statuses[name] = status
            if confirmation?.label == account.label { confirmation = AccountUsageConfirmation(label: account.label, status: status) }
        }
    }

    func signIn(_ account: ClaudeAccount) { perform { try services.login(account) } }

    func openClaude() {
        guard let url = services.desktop.locate() else { return }
        services.desktop.open(url)
    }

    func remove(deleteFolder: Bool) {
        guard let value = removing, let account = ClaudeAccount(value) else { return }
        perform {
            try store.remove(account, deleteFolder: deleteFolder)
            services.changeChat(try store.orchestrator())
            if added == account { added = nil }
        }
        removing = nil
    }

    func refresh() async {
        checking = true; defer { checking = false }
        do {
            state = try store.load()
            if let failure = services.setup.setUpAll().compactMap(\.error).first { error = failure }
            for value in names {
                guard let account = ClaudeAccount(value) else { continue }
                if let status = await services.status(account) { statuses[value] = status }
            }
            availability = await services.overflow(store)
        } catch { self.error = error.localizedDescription }
    }
}

struct ClaudeAccountsView: View {
    @ObservedObject private var connection = ClaudeConnection.shared
    @StateObject private var model: AccountsScreenModel
    @State private var prefix = ""
    @State private var mappingAccount = "default"

    @MainActor init() {
        _model = StateObject(wrappedValue: AccountsScreenModel(services: .live()))
    }
    init(model: @autoclosure @escaping () -> AccountsScreenModel) {
        _model = StateObject(wrappedValue: model())
    }

    private var store: ClaudeAccounts { model.store }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            usageSection
            accountsSection
            assignmentSection
            overflowSection
            if let error = model.error { Text(UserFacingText.line(error)).font(.caption) }
            if let error = connection.loginError { Text(UserFacingText.line(error)).font(.caption) }
        }.padding(12).task { await model.refresh() }
        .onChange(of: model.state.accounts) { _, accounts in if mappingAccount != "default", !accounts.contains(mappingAccount) { mappingAccount = "default" } }
        .sheet(isPresented: $model.showingAdd) {
            AddAccountSheet(name: $model.newName, existing: model.state, onCancel: { model.cancelAdd() }, onAdd: { model.add(folder: $0) })
        }
        .confirmationDialog("Remove \(model.removing ?? "account")?", isPresented: Binding(get: { model.removing != nil }, set: { if !$0 { model.removing = nil } })) {
            EventButton(id: "ClaudeAccountsView.remove_record_only", surface: "settings", "Remove record only") { model.remove(deleteFolder: false) }
            EventButton(id: "ClaudeAccountsView.remove_record_and_account_folder", surface: "settings", "Remove record and account folder", role: .destructive) { model.remove(deleteFolder: true) }
            EventButton(id: "ClaudeAccountsView.cancel", surface: "settings", "Cancel", role: .cancel) { model.removing = nil }
        } message: { Text("Folder deletion removes this account’s CLI login and history. Assignments using it return to Default. The default CLI folder is never deleted.") }
    }
    @ViewBuilder private var usageSection: some View {
            HStack {
                Text("Accounts").font(.headline)
                Spacer()
                EventButton(id: "ClaudeAccountsView.add_account", surface: "settings", "+ Add account") { model.addTapped() }
            }
            accountPicker("Account for usage", value: model.usage) { value in Task { await model.setUsage(value) } }
            Text("The CLI chat and new sessions \(AppName.short) starts use this account. Folder rules below still apply. Changing it starts a new CLI chat. Sessions are always read from this Mac.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if let confirmation = model.confirmation {
                HStack(alignment: .firstTextBaseline) {
                    Text(confirmation.text).font(.caption).textSelection(.enabled)
                    Spacer()
                    if confirmation.needsSignIn, let account = ClaudeAccount(model.usage) {
                        EventButton(id: "ClaudeAccountsView.sign_in_usage", surface: "settings", "Sign in") { model.signIn(account) }
                    }
                }
            }
            if let flag = model.desktopFlag {
                HStack(alignment: .firstTextBaseline) {
                    Text(flag).font(.caption).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    EventButton(id: "ClaudeAccountsView.open_claude", surface: "settings", "Open Claude") { model.openClaude() }
                }
            }
    }
    @ViewBuilder private var accountsSection: some View {
            ForEach(model.names, id: \.self) { value in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(ClaudeAccount(value)!.label).fontWeight(.medium)
                        Spacer()
                        EventButton(id: "ClaudeAccountsView.re_login", surface: "settings", "Re-login…") { model.signIn(ClaudeAccount(value)!) }
                        if value != "default" { EventButton(id: "ClaudeAccountsView.remove", surface: "settings", "Remove…") { model.removing = value } }
                    }
                    Text(model.statuses[value]?.accountSummary ?? "Email: unknown · Plan: unknown · Usage: unknown")
                        .foregroundStyle(DesignTokens.textSecondary).textSelection(.enabled)
                    if model.statuses[value]?.usesConfiguredAPI == true {
                        Text("API billing configured in CLI · billed per use").foregroundStyle(DesignTokens.textSecondary)
                    }
                }.font(.caption)
            }
            if let added = model.added {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Added \(added.label). What changed:").font(.caption.bold())
                        Spacer()
                        EventButton(id: "ClaudeAccountsView.sign_in_new", surface: "settings", "Sign in") { model.signIn(added) }
                    }
                    ForEach(model.changes, id: \.self) { Text("• " + $0).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                }
            }
            HStack {
                Spacer()
                EventButton(id: "ClaudeAccountsView.task", surface: "settings", model.checking ? "Checking…" : "Check accounts") { Task { await model.refresh() } }.disabled(model.checking)
            }
            HStack {
                Text("Orbit linked your Claude settings, skills and session history into each account folder, and records usage from your status line.")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                Spacer()
                EventButton(id: "ClaudeAccountsView.undo_setup", surface: "settings", "Undo") { model.undoSetup() }
                    .help("Remove only the links Orbit made and put your original status line back")
            }
            ForEach(model.undone, id: \.self) { Text("• " + $0).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
            Text("Sign in opens the CLI in Terminal with this account’s own config directory. Each account shares your settings, skills and session history; its sign-in stays separate. Plan, email and usage are read-only CLI reports; unavailable fields show unknown.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
    }
    @ViewBuilder private var assignmentSection: some View {
            Divider()
            Text("Work assignment").font(.subheadline)
            Grid(alignment: .leading) {
                GridRow { Text("Folder path prefix"); Text("Account"); Text("") }.font(.caption.bold())
                ForEach(model.state.mappings, id: \.prefix) { rule in
                    GridRow {
                        Text(rule.prefix).lineLimit(1).truncationMode(.middle).help(rule.prefix)
                        accountPicker("", value: rule.account) { value in model.perform { try store.map(rule.prefix, to: ClaudeAccount(value)!) } }
                        EventButton(id: "ClaudeAccountsView.remove_2", surface: "settings", "Remove") { model.perform { try store.unmap(rule.prefix) } }
                    }.font(.caption)
                }
            }
            HStack {
                TextField("~/code/client-project", text: $prefix)
                accountPicker("Account", value: mappingAccount) { mappingAccount = $0 }
                EventButton(id: "ClaudeAccountsView.add_rule", surface: "settings", "Add rule") { model.perform { try store.map(prefix, to: ClaudeAccount(mappingAccount)!); prefix = "" } }.disabled(prefix.isEmpty)
            }
            Text("Longest folder prefix wins; otherwise the account for usage is used. For example: ~/code/client-project → Work; ~/code/side-project → Personal. Queued and running sessions keep their assigned account.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
    }
    @ViewBuilder private var overflowSection: some View {
            Divider()
            Text("Overflow").font(.subheadline)
            Picker("On a usage limit", selection: Binding(get: { model.state.limitAction }, set: { action in
                model.perform { try store.configureOverflow(model.state.overflow, action: action) }
            })) { ForEach(LimitAction.allCases, id: \.self) { Text($0.label).tag($0) } }
            ForEach(Array(model.state.overflow.enumerated()), id: \.element) { index, source in
                HStack {
                    Text("\(index + 1). \(source.label)")
                    Text(model.availability[source] ?? "unknown").foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    EventButton(id: "ClaudeAccountsView.press", surface: "settings", "↑") { moveOverflow(index, by: -1) }.disabled(index == 0).accessibilityLabel("Move up")
                    EventButton(id: "ClaudeAccountsView.press_2", surface: "settings", "↓") { moveOverflow(index, by: 1) }.disabled(index == model.state.overflow.count - 1).accessibilityLabel("Move down")
                    EventButton(id: "ClaudeAccountsView.remove_3", surface: "settings", "Remove") { saveOverflow(model.state.overflow.filter { $0 != source }) }
                }.font(.caption)
            }
            Menu("Add overflow source") {
                ForEach(OverflowKind.allCases.filter { !model.state.overflow.contains($0) }, id: \.self) { source in
                    EventButton(id: "ClaudeAccountsView.saveoverflow", surface: "settings", source.label) { saveOverflow(model.state.overflow + [source]) }
                }
            }
            Text("When the mapped account hits its limit, Wait for reset pauses work. Use overflow tries the ordered available sources: an API key configured in the CLI itself (billed per use; Pulsar only detects it), Codex, or local models. An empty or unavailable overflow list waits for reset. Pulsar never automatically moves work to another subscription account to get around a usage limit. Switching a workspace to another account is a manual choice in Settings only.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
    }
    private func accountPicker(_ title: String, value: String, set: @escaping (String) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: set)) {
            ForEach(model.names, id: \.self) { Text(ClaudeAccount($0)!.label).tag($0) }
        }
    }
    private func saveOverflow(_ sources: [OverflowKind]) { model.perform { try store.configureOverflow(sources, action: model.state.limitAction) } }
    private func moveOverflow(_ index: Int, by offset: Int) {
        var sources = model.state.overflow; sources.swapAt(index, index + offset); saveOverflow(sources)
    }
}
