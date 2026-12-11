import AppKit
import Foundation
import SwiftUI

struct SetupVerification: Equatable, Identifiable {
    enum Check: String, CaseIterable, Identifiable {
        case claude, hooks, spawn, skills, voice, daemon, codex, seats, notifications, microphone, team, slack
        var id: String { rawValue }
        var title: String {
            switch self {
            case .claude: return "Claude Code"
            case .hooks: return "Session hooks"
            case .skills: return "Agent skills"
            case .spawn: return "Managed session launcher"
            case .voice: return "Voice model (Kokoro)"
            case .daemon: return "Local service"
            case .codex: return "Codex integration"
            case .seats: return "Pulsar workspace"
            case .notifications: return "Notifications permission"
            case .microphone: return "Microphone permission"
            case .team: return "Claude app sign-in"
            case .slack: return "Workspace sign-in"
            }
        }
    }
    struct Result: Equatable { let passed: Bool; let checkedAt: Date; let detail: String }
    let id: Check
    var result: Result?
    func isStale(at now: Date) -> Bool { result.map { now.timeIntervalSince($0.checkedAt) >= 86400 } ?? false }
    func isDone(at now: Date) -> Bool { result?.passed == true && !isStale(at: now) }
    func label(at now: Date) -> String {
        guard let result else { return "Not checked" }
        if isStale(at: now) { return "Re-check" }
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        return result.passed ? "Done · Verified " + formatter.string(from: result.checkedAt) : "Needs action"
    }
    static func ordered(_ rows: [Self], at now: Date) -> [Self] {
        rows.sorted {
            if $0.isDone(at: now) != $1.isDone(at: now) { return !$0.isDone(at: now) }
            return Check.allCases.firstIndex(of: $0.id)! < Check.allCases.firstIndex(of: $1.id)!
        }
    }
    /// What the Codex row checks: the CLI is on this Mac (including the copy inside the
    /// ChatGPT app), it is signed in, and Orbit's Codex plugin is installed. The detail names
    /// the first missing step so a Codex-only Mac knows what to do next.
    struct CodexState: Equatable {
        var cliFound: Bool, loggedIn: Bool, pluginInstalled: Bool
        var ready: Bool { cliFound && loggedIn && pluginInstalled }
        var detail: String {
            if !cliFound { return "Codex CLI not found. Install Codex, then Re-check." }
            if !loggedIn { return "Codex is installed but not signed in. Run codex login in Terminal, then Re-check." }
            if !pluginInstalled { return "Codex is signed in. Install the Codex integration for voice, hooks and skills." }
            return "Verified on this Mac: Codex CLI signed in, integration installed."
        }
    }
    static func count(_ rows: [Self], at now: Date) -> String { "Setup · \(rows.filter { $0.isDone(at: now) }.count) of \(rows.count) done" }
}

/// Results are created only after checks complete; cached preferences never mint a tick.
struct SetupVerificationView: View {
    @ObservedObject var setup: SetupModel
    @ObservedObject var slack: SlackWebModel
    let openTeam: () -> Void
    let openSlack: () -> Void
    @State private var rows = SetupVerification.Check.allCases.map { SetupVerification(id: $0) }
    @State private var details = Set<SetupVerification.Check>()
    @State private var checking = false
    @State private var actionError: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Welcome to " + AppName.name).font(.title2.bold())
            Text("Connect Claude Code, then verify the integrations used by your workspace.")
                .font(.callout).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(SetupVerification.count(rows, at: Date())).font(.headline)
                Spacer()
                EventButton(id: "SetupVerification.task", surface: "setup", checking ? "Checking…" : "Re-check") { Task { await check() } }.disabled(checking).buttonStyle(SecondaryButtonStyle())
            }
            ForEach(SetupVerification.ordered(rows, at: Date())) { row in
                let done = row.isDone(at: Date()), stale = row.isStale(at: Date())
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: row.result?.passed == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(done ? DesignTokens.success : DesignTokens.textSecondary)
                        Text(row.id.title).font(.system(size: 12, weight: done ? .regular : .semibold))
                        Spacer()
                        Text(row.label(at: Date())).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                        if done || stale {
                            EventButton(id: "SetupVerification.press", surface: "setup", details.contains(row.id) ? "Hide details" : "Details") {
                                if !details.insert(row.id).inserted { details.remove(row.id) }
                            }.buttonStyle(GhostButtonStyle())
                        }
                    }
                    if !done || details.contains(row.id) {
                        Text(UserFacingText.line(row.result?.detail ?? "Checking this Mac…")).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        actions(row.id)
                    }
                }.padding(8).opacity(done ? 0.72 : 1)
            }
            if let actionError { Text(actionError).font(.caption).foregroundStyle(DesignTokens.danger) }
        }.task { await check() }
    }
    @ViewBuilder private func actions(_ id: SetupVerification.Check) -> some View {
        switch id {
        case .claude: ClaudeConnectionView()
        case .spawn:
            EventButton(id: "SetupVerification.repair_session_launcher", surface: "setup", "Repair session launcher") {
                Task {
                    do { try ClaudeIntegrationInstaller().install(); await check() }
                    catch { actionError = error.localizedDescription }
                }
            }
                .disabled(setup.busy).buttonStyle(PrimaryButtonStyle())
        case .hooks, .skills:
            EventButton(id: "SetupVerification.review_installation", surface: "setup", "Review installation") { setup.makePreview(); details.insert(id) }.buttonStyle(SecondaryButtonStyle())
            if let preview = setup.preview {
                ForEach(Array(preview.enumerated()), id: \.offset) { _, change in Text(change.text).font(.caption) }
                EventButton(id: "SetupVerification.install_integration", surface: "setup", "Install integration") { setup.install() }.disabled(setup.busy).buttonStyle(PrimaryButtonStyle())
            }
        case .voice:
            EventButton(id: "SetupVerification.download_voice_model", surface: "setup", "Download voice model") { KokoroModelManager.shared.download() }.disabled(KokoroModelManager.shared.isBusy).buttonStyle(SecondaryButtonStyle())
        case .codex:
            EventButton(id: "SetupVerification.install_codex_integration", surface: "setup", "Install Codex integration") {
                Task {
                    let result = await Task.detached { Result { try CodexIntegrationInstaller().install() } }.value
                    if case .failure(let error) = result { actionError = error.localizedDescription }
                    await check()
                }
            }.buttonStyle(SecondaryButtonStyle())
        case .seats: Text("Use the workspace controls below to create or replace a seat.").font(.caption)
        case .notifications:
            EventButton(id: "SetupVerification.open_notification_settings", surface: "setup", "Open notification settings") { openSystem("x-apple.systempreferences:com.apple.Notifications-Settings.extension") }.buttonStyle(SecondaryButtonStyle())
        case .microphone:
            EventButton(id: "SetupVerification.open_microphone_settings", surface: "setup", "Open microphone settings") { openSystem("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") }.buttonStyle(SecondaryButtonStyle())
        case .team: EventButton(id: "SetupVerification.open_sign_in", surface: "setup", "Open sign-in", action: openTeam).buttonStyle(SecondaryButtonStyle())
        case .slack: EventButton(id: "SetupVerification.open_workspace", surface: "setup", "Open workspace", action: openSlack).buttonStyle(SecondaryButtonStyle())
        case .daemon: Text("Keep Orbit running and use Re-check to test the local service again.").font(.caption)
        }
    }
    private func openSystem(_ value: String) { if let url = URL(string: value) { NSWorkspace.shared.open(url) } }
    private func check() async {
        guard !checking else { return }
        checking = true; defer { checking = false }
        let status = await setup.recheck(slack: slack)
        let fixture = UISnapshotMode.enabled
        let voice = fixture ? false : KokoroVoiceClient.isInstalled()
        let codexPlugin = fixture ? false : CodexIntegrationInstaller.isInstalled()
        // The same login probe the routing settings use; its output is never kept or shown.
        let codexHealth = fixture ? nil : await ProviderDiscovery().codexHealth()
        let codexState = SetupVerification.CodexState(cliFound: codexHealth?.executable != nil,
                                                      loggedIn: codexHealth?.available == true, pluginInstalled: codexPlugin)
        let codex = codexState.ready
        let daemon: Bool
        if fixture { daemon = true }
        else {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(DaemonAPI.defaultPort)/health")!)
            request.timeoutInterval = 2
            if let (_, response) = try? await URLSession.shared.data(for: request) { daemon = (response as? HTTPURLResponse)?.statusCode == 200 }
            else { daemon = false }
        }
        let checkedAt = Date()
        let values: [SetupVerification.Check: Bool] = [.claude: status.claudeReady, .hooks: status.hooksAndSkillsReady,
            .spawn: fixture ? true : ClaudeIntegrationInstaller().spawnInstallationReady(),
            .skills: status.integrationReady, .voice: voice, .daemon: daemon, .codex: codex, .seats: status.seatsReady,
            .notifications: status.notificationsGranted, .microphone: status.microphoneGranted, .team: status.teamSignedIn, .slack: status.slackSignedIn]
        rows = SetupVerification.Check.allCases.map { id in
            let passed = values[id] == true
            let detail = id == .codex ? codexState.detail
                : passed ? "Verified on this Mac." : "Complete this check, then Re-check."
            return SetupVerification(id: id, result: .init(passed: passed, checkedAt: checkedAt, detail: detail))
        }
    }
}
