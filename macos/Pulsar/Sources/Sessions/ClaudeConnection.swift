import AppKit
import SwiftUI

/// A single observable connection gates every generation/live surface, including fallbacks.
enum ClaudeFeature: CaseIterable {
    case missions, commandCentre, liveSessions, sessionLauncher, tapToTalk, codexFallback
    func isAvailable(status: ClaudeCLIStatus) -> Bool { status.loggedIn }
}

@MainActor
final class ClaudeConnection: ObservableObject {
    static let shared = ClaudeConnection()
    @Published private(set) var status: ClaudeCLIStatus
    @Published private(set) var checking = false
    @Published private(set) var loginError: String?
    private let cli: ClaudeCLI
    private var timer: Task<Void, Never>?
    private var checkTask: Task<ClaudeCLIStatus, Never>?
    private var checkAccount: ClaudeAccount?
    private var checkGeneration = UUID()
    private var observers: [NSObjectProtocol] = []

    init(cli: ClaudeCLI = ClaudeCLI(), status: ClaudeCLIStatus = ClaudeCLIStatus()) {
        self.cli = cli; self.status = UISnapshotMode.enabled ? UISnapshotMode.connectionStatus() : status
    }
    var connected: Bool { status.loggedIn }
    func accept(_ status: ClaudeCLIStatus) {
        guard (status.verifiedAt ?? .distantPast) >= (self.status.verifiedAt ?? .distantPast) else { return }
        self.status = status
        HealthUsageCache.shared.record(status)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
    static let changed = Notification.Name("Pulsar.claudeConnectionChanged")

    func check() async {
        guard !UISnapshotMode.enabled else { return }
        let selected = try? ClaudeAccounts(home: cli.resolver.home).orchestrator()
        if let checkTask, checkAccount == selected {
            let generation = checkGeneration
            let checked = await checkTask.value
            if generation == checkGeneration { accept(checked) }
            return
        }
        checking = true
        checkTask?.cancel()
        let cli = self.cli, generation = UUID()
        checkGeneration = generation; checkAccount = selected
        let task = Task { await cli.status(account: selected) }
        checkTask = task
        let checked = await task.value
        guard generation == checkGeneration else { return }
        accept(checked)
        checkTask = nil; checking = false
    }
    func start() {
        guard !UISnapshotMode.enabled else { return }
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                do { try await SafeSleep.sleep(nanoseconds: 900_000_000_000) } catch { return }
            }
        }
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.check() }
            })
        }
    }
    func copyLogin() {
        guard let command = status.loginCommand else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string)
    }
    static func terminalScript(command: String) -> String {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
    }
    func openLoginInTerminal() {
        guard let command = status.loginCommand else { return }
        openLoginInTerminal(command: command)
    }
    func openLoginInTerminal(command: String) {
        var error: NSDictionary?
        NSAppleScript(source: Self.terminalScript(command: command))?.executeAndReturnError(&error)
        loginError = error == nil ? nil : "Couldn’t open Terminal. Copy the command and run it there, or allow \(AppName.name) to control Terminal in System Settings → Privacy & Security → Automation."
    }
}

struct ClaudeConnectionView: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    var blocking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(blocking ? "Connect Claude Code to see your live agents" : "Claude Code").font(.headline)
            if connection.connected {
                Label("Connected · " + connection.status.account.label + (connection.status.subscription.map { " · " + $0 } ?? connection.status.authMethod.map { " · " + $0 } ?? ""), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(DesignTokens.done)
                if let time = connection.status.verifiedTime { Text("Verified \(time)").font(.caption) }
            } else {
                Text("Not connected · " + connection.status.account.label).font(.subheadline)
                Text("Claude Code connects Orbit to your live sessions and starts work with your approval.")
                    .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                Text(UserFacingText.line(connection.status.reason ?? (connection.status.path == nil ? "Install Claude Code to continue. Orbit checks automatically." : "Sign in to Claude Code in Terminal. Orbit checks automatically.")))
                    .font(.caption)
            }
            if connection.status.path != nil {
                Text("Claude Code found on this Mac").font(.caption)
                if !connection.status.version.isEmpty { Text(connection.status.version).font(.caption) }
                if !connection.connected, connection.status.loginCommand != nil {
                    Text("Sign in to Claude Code in Terminal.").font(.caption)
                    HStack {
                        EventButton(id: "ClaudeConnection.copy", surface: "ClaudeConnection", "Copy") { connection.copyLogin() }
                        EventButton(id: "ClaudeConnection.open_in_terminal", surface: "ClaudeConnection", "Open in Terminal") { connection.openLoginInTerminal() }
                    }
                }
            } else if !connection.connected {
                EventLink(id: "ClaudeConnection.link1", surface: "ClaudeConnection", "Install Claude Code — official instructions", destination: URL(string: "https://code.claude.com/docs/en/setup")!)
                EventLink(id: "ClaudeConnection.link2", surface: "ClaudeConnection", "Get the Claude app (optional)", destination: URL(string: "https://claude.ai/download")!)
            }
            if let error = connection.loginError { Text(UserFacingText.line(error)).font(.caption) }
            Text(connection.checking ? "Checking connection…" : "Connection checks run automatically.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ClaudeConnectionGate<Content: View>: View {
    @ObservedObject var connection: ClaudeConnection = .shared
    let feature: ClaudeFeature
    @ViewBuilder var content: () -> Content
    var body: some View {
        if feature.isAvailable(status: connection.status) { content() }
        else { ClaudeConnectionView(connection: connection, blocking: true) }
    }
}

struct SessionLauncherSettings: View {
    @ObservedObject private var service = SessionLauncherService.shared
    @AppStorage("sessionLauncher.askBeforeStarting") private var askBeforeStarting = true
    @AppStorage("sessionLauncher.allowAcceptEdits") private var allowAcceptEdits = false
    @AppStorage("sessionLauncher.hourlyCap") private var cap = 5
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            StallRecoverySettings()
            Toggle("Ask before starting new sessions", isOn: $askBeforeStarting)
            Text("On by default. Each new request waits in Needs you until you start it. Turn this off to start requested sessions automatically; provider, permission and session-cap guards always apply.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            Toggle("Let started sessions edit files without asking", isOn: $allowAcceptEdits)
            Text("Off by default. Started sessions use Claude Code's default permission mode, so file edits ask first. When on, a request that asks for acceptEdits gets it.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            if let error = service.error { Text(UserFacingText.line(error)).font(.caption).textSelection(.enabled) }
            Stepper("Session starts per rolling hour: \(cap)", value: $cap, in: 1...100)
        }
    }
}

struct StallRecoverySettings: View {
    @AppStorage(StallRecovery.setting) private var enabled = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Recover stalled sessions automatically", isOn: $enabled)
            Text("Allows continuation prompts and spinning checks on your account.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
            DisclosureGroup("Recovery details") {
            Text("Off by default. Recovery only acts on a live CLI process. For closed sessions, Ask Pulsar to review the work and arrange its continuation. Evidence must be within the last 60 minutes; spinning requires repeated failures, reversals, polling or repeated reads. When enabled, Orbit sends continuation prompts on your account to the same session, using its permission mode. It also sends compact transcript summaries (up to 4 KB) to Haiku on your account to confirm spinning before a course correction. With recovery off or confirmation unavailable, spinning produces detection cards only. Nudges are limited to one per session per 20 minutes; Stop it requires your click. Permission prompts always need you. Recovery waits 20 minutes without transcript or process progress, and stops after repeated failures.")
                .font(.caption).foregroundStyle(DesignTokens.textSecondary)
            }.font(.caption)
        }
    }
}

/// Snapshot fixtures for the connection gate. Lives here, not in UISnapshotMode, so the
/// minimal file set the CI drone harness compiles stays free of CLI types.
extension UISnapshotMode {
    @MainActor static func connectionStatus(connected: Bool = true) -> ClaudeCLIStatus {
        ClaudeCLIStatus(version: "Fixture CLI", loggedIn: connected,
            authMethod: connected ? "Fixture" : nil, verifiedAt: Date(),
            reason: connected ? nil : "Disconnected fixture")
    }
}
