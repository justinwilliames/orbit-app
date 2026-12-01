import AppKit
import AVFoundation
import SwiftUI
import UserNotifications

enum OnboardingPanel: String, Identifiable {
    case team, slack
    var id: String { rawValue }
}

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case welcome, claude, seats, integration, notifications, microphone, team, slack
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .welcome: return "Welcome to Pulsar"
        case .claude: return "Connect Claude Code"
        case .seats: return "Your two seats"
        case .integration: return "Install into Claude"
        case .notifications: return "Notifications (optional)"
        case .microphone: return "Microphone (optional)"
        case .team: return "Sign in to claude.ai"
        case .slack: return "Slack (optional)"
        }
    }
    var optional: Bool { self == .notifications || self == .microphone || self == .slack }
}

@MainActor
final class OnboardingModel: ObservableObject {
    @Published var current: OnboardingStep {
        didSet { defaults.set(current.rawValue, forKey: "onboarding.currentStep") }
    }
    @Published private(set) var status = SetupStatus()
    @Published private(set) var hasRead = false
    @Published var failures: [OnboardingStep: String] = [:]
    @Published private(set) var requesting: Set<OnboardingStep> = []
    @Published var skipped: Set<OnboardingStep>
    @Published var welcomed: Bool
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: "onboarding.notificationsEnabled") }
    }
    @Published var voiceInputEnabled: Bool {
        didSet { defaults.set(voiceInputEnabled, forKey: "onboarding.voiceInputEnabled") }
    }
    private let defaults: UserDefaults

    init(defaults: UserDefaults = UISnapshotMode.defaults) {
        self.defaults = defaults
        current = OnboardingStep(rawValue: defaults.integer(forKey: "onboarding.currentStep")) ?? .welcome
        welcomed = defaults.bool(forKey: "onboarding.welcomed")
        skipped = Set((defaults.array(forKey: "onboarding.skippedSteps") as? [Int] ?? defaults.array(forKey: "onboarding.skipped") as? [Int] ?? []).compactMap(OnboardingStep.init(rawValue:)))
        notificationsEnabled = defaults.bool(forKey: "onboarding.notificationsEnabled")
        voiceInputEnabled = defaults.bool(forKey: "onboarding.voiceInputEnabled")
    }

    func acceptWelcome() {
        welcomed = true
        defaults.set(true, forKey: "onboarding.welcomed")
    }

    func skip(_ step: OnboardingStep) {
        guard step.optional else { return }
        if step == .notifications { notificationsEnabled = false }
        if step == .microphone { voiceInputEnabled = false }
        skipped.insert(step)
        failures[step] = nil
        saveSkipped()
    }

    func runAgain(_ step: OnboardingStep) {
        current = step
        skipped.remove(step)
        failures[step] = nil
        saveSkipped()
        if step == .welcome {
            welcomed = false
            defaults.set(false, forKey: "onboarding.welcomed")
        }
    }

    private func saveSkipped() {
        defaults.set(skipped.map(\.rawValue).sorted(), forKey: "onboarding.skippedSteps")
    }

    func refresh() async {
        status = await SetupStatus.read(slack: slack)
        hasRead = true
        for step in Array(failures.keys) {
            if step == .notifications && status.notificationsGranted || step == .microphone && status.microphoneGranted {
                failures[step] = nil
            }
        }
        if status.requiredDone { defaults.set(true, forKey: "onboarding.complete") }
    }

    var slack: SlackWebModel?

    func requestNotifications() {
        guard notificationsEnabled, !requesting.contains(.notifications) else { return }
        runAgain(.notifications)
        requesting.insert(.notifications)
        Task {
            defer { requesting.remove(.notifications) }
            do {
                _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            } catch {}
            await refresh()
            if !status.notificationsGranted { failures[.notifications] = "Allow Pulsar in System Settings → Notifications, then Check again; or Skip." }
        }
    }

    func requestMicrophone() {
        guard voiceInputEnabled, !requesting.contains(.microphone) else { return }
        runAgain(.microphone)
        requesting.insert(.microphone)
        Task {
            defer { requesting.remove(.microphone) }
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            await refresh()
            if !status.microphoneGranted { failures[.microphone] = "Allow Pulsar in System Settings → Privacy & Security → Microphone, then Check again; or Skip." }
        }
    }
}

struct OnboardingView: View {
    @ObservedObject private var connection = ClaudeConnection.shared
    @ObservedObject var setup: SetupModel
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var store: AgentMapStore
    let openPulsarTeam: () -> Void
    let openSlack: () -> Void
    var settings = false
    @StateObject private var model = OnboardingModel()

    private func done(_ step: OnboardingStep) -> Bool {
        switch step {
        case .welcome: return model.welcomed
        case .claude: return connection.connected
        case .seats: return model.status.seatsReady
        case .integration: return model.status.integrationReady
        case .notifications: return model.status.notificationsGranted
        case .microphone: return model.status.microphoneGranted
        case .team: return model.status.teamSignedIn
        case .slack: return model.status.slackSignedIn
        }
    }

    private var complete: Bool {
        model.hasRead && model.status.requiredDone && connection.connected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !settings {
                Text("Set up Pulsar").font(.system(size: DesignTokens.TypeSize.heading, weight: .semibold))
                Text("Step \(model.current.rawValue) of 7").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            ForEach(settings ? OnboardingStep.allCases : [model.current]) { step in
                card(step)
            }
            if !settings {
                HStack {
                    Button("Back") { model.current = OnboardingStep(rawValue: model.current.rawValue - 1) ?? .welcome }
                        .disabled(model.current == .welcome)
                    Spacer()
                    if model.current != .slack {
                        Button("Continue") { if model.current == .welcome { model.acceptWelcome() }; model.current = OnboardingStep(rawValue: model.current.rawValue + 1) ?? .slack }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(model.current != .welcome && !done(model.current) && !model.skipped.contains(model.current))
                    } else {
                        Text(complete ? "Done — setup complete. You can run every step again in Settings." : "Finish the required steps to complete setup.")
                            .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                    }
                }
            }
        }
        .padding(settings ? 0 : 24)
        .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(settings ? .clear : DesignTokens.border))
        .padding(settings ? 0 : 24)
        .tint(DesignTokens.accent)
        .onChange(of: setup.busy) {
            if !setup.busy {
                Task {
                    await model.refresh()
                    if !done(.integration) { model.failures[.integration] = setup.error }
                }
            }
        }
        .onChange(of: complete) { if complete { UISnapshotMode.defaults.set(true, forKey: "onboarding.complete") } }
        .task(id: true) {
            model.slack = slack
            await model.refresh()
            if complete { UISnapshotMode.defaults.set(true, forKey: "onboarding.complete") }
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            Task {
                await model.refresh()
                if complete { UISnapshotMode.defaults.set(true, forKey: "onboarding.complete") }
            }
        }
    }

    private func card(_ step: OnboardingStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(step.rawValue). \(step.title)").font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                Spacer()
                Text(done(step) ? "Done" : model.skipped.contains(step) ? "Skipped" : failure(step) != nil ? "Failed — fix below" : "Not yet")
                    .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                if settings {
                    Button("Run again") {
                        model.runAgain(step)
                        check(step)
                    }.buttonStyle(GhostButtonStyle())
                }
            }
            Text(detail(step)).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !done(step), !model.skipped.contains(step), let fix = failure(step) {
                Text(fix).font(.system(size: DesignTokens.TypeSize.caption)).textSelection(.enabled)
            }
            actions(step)
            if step.optional {
                Button("Skip") { model.skip(step) }.buttonStyle(GhostButtonStyle())
                    .disabled(model.requesting.contains(step))
            }
        }
        .padding(DesignTokens.Space.md)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous).strokeBorder(DesignTokens.border))
    }

    private func failure(_ step: OnboardingStep) -> String? {
        return model.failures[step]
    }

    private func detail(_ step: OnboardingStep) -> String {
        switch step {
        case .welcome:
            return "Pulsar brings your agents’ questions into one inbox and speaks their progress, so you can keep working."
        case .claude:
            return "Required to activate Pulsar. Sign in through Claude Code in Terminal. Pulsar never reads, stores or types credentials."
        case .seats:
            switch SetupStatus.workspaceSetup(home: FileManager.default.homeDirectoryForCurrentUser) {
            case .reuse: return "Set up or repair your workspace in your existing seat."
            case .create: return "Opens Claude once to create your seats"
            case .missingSession: return "Restore your configured sessions or use Replace in Settings."
            }
        case .integration:
            return "Install Pulsar's hooks, skills and Orchestrator plugin using the existing installer. Claude settings are merged and backed up. Reload plugins or start a new Claude session afterward."
        case .notifications:
            return "Turn notifications on to request alerts. Skip if you do not want notifications."
        case .microphone:
            return "Enable voice input features to request the microphone. Voice output does not need microphone access."
        case .team:
            return "Open the Orchestrator tab and sign in to claude.ai. Done follows that panel's sign-in status."
        case .slack:
            return "Show the Slack panel and sign in to your own workspace. Done follows the panel's sign-in status. You can skip this. Slack and claude.ai appear as their normal web apps; for dark mode in Slack, turn on Slack → Preferences → Themes → Sync with OS setting."
        }
    }

    @ViewBuilder private func actions(_ step: OnboardingStep) -> some View {
        switch step {
        case .welcome:
            DisclosureGroup("Having trouble opening Pulsar?") {
                Text("Move Pulsar to Applications and open it. Pulsar is unsigned. If macOS blocks it, choose Done, then open System Settings → Privacy & Security and use Open Anyway for Pulsar.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        case .claude:
            ClaudeConnectionView(connection: connection)
            SessionLauncherSettings()
        case .seats:
            HStack {
                Button("Set up my workspace") {
                    model.runAgain(step)
                    setup.setUpWorkspace(sections: store.snapshot.sections.map(\.name), openOrchestrator: openPulsarTeam)
                    Task { await model.refresh() }
                }
                    .disabled(!done(.claude))
                Button("Check again") { check(step) }
            }
            Text("Existing seats are reused. Paste the setup prompt and send.").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            if let message = setup.message { Text(message).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary) }
            if let error = setup.error { Text(error).font(.system(size: DesignTokens.TypeSize.caption)) }
        case .integration:
            if model.hasRead && model.status.staleSkillFiles > 0 {
                let n = model.status.staleSkillFiles
                Text("\(n) installed Pulsar skill file\(n == 1 ? " is" : "s are") older than this version of Pulsar. Install updates \(n == 1 ? "it" : "them").").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            if model.hasRead && model.status.plugin == .unavailable {
                Text("Orchestrator plugin unavailable — setup can continue without it.").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            HStack {
                Button("Install") {
                    model.runAgain(step)
                    setup.options.groups.formUnion([.voice, .drones])
                    setup.includePlugin = true
                    do { try ClaudeAddOns.installWorkspaceSkill(); setup.install() }
                    catch {
                        setup.error = error.localizedDescription
                        Task {
                            await model.refresh()
                            if !done(step) { model.failures[step] = setup.error }
                        }
                    }
                }.disabled(setup.busy || setup.checkingPluginSource || !done(.claude))
                Button("Check again") { check(step) }.disabled(setup.busy)
                if setup.busy { ProgressView().controlSize(.small) }
            }
            if let message = setup.message { Text(message).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary) }
        case .notifications:
            Toggle("Turn notifications on", isOn: $model.notificationsEnabled)
                .onChange(of: model.notificationsEnabled) { if model.notificationsEnabled { model.requestNotifications() } }
                .disabled(model.requesting.contains(step))
            HStack {
                Button("Request permission") { model.requestNotifications() }
                    .disabled(!model.notificationsEnabled || model.requesting.contains(step))
                Button("Check again") { check(step) }
            }
        case .microphone:
            Toggle("Enable voice input features", isOn: $model.voiceInputEnabled)
                .onChange(of: model.voiceInputEnabled) { if model.voiceInputEnabled { model.requestMicrophone() } }
                .disabled(model.requesting.contains(step))
            HStack {
                Button("Request permission") { model.requestMicrophone() }
                    .disabled(!model.voiceInputEnabled || model.requesting.contains(step))
                Button("Check again") { check(step) }
            }
        case .team:
            HStack {
                Button("Open Orchestrator tab") { model.runAgain(step); openPulsarTeam() }
                Button("Check again") { check(step) }
            }
        case .slack:
            HStack {
                Button("Show Slack panel") { model.runAgain(step); openSlack() }
                Button("Check again") { check(step) }
            }
        }
    }

    private func check(_ step: OnboardingStep) {
        model.runAgain(step)
        Task {
            await model.refresh()
            if !done(step) {
                switch step {
                case .claude: model.failures[step] = "Install Claude desktop and Claude Code, sign in and start a Code session; then Check again."
                case .seats: model.failures[step] = "Run /pulsar-workspace and finish both seats. Both distinct ids and their session files must exist; then Check again."
                case .integration: model.failures[step] = "Retry Install to repair missing hooks, skills or an available plugin."
                case .notifications: model.failures[step] = "Allow Pulsar in System Settings → Notifications, or Skip."
                case .microphone: model.failures[step] = "Allow Pulsar in System Settings → Privacy & Security → Microphone, or Skip."
                case .team: model.failures[step] = "Open the Orchestrator tab and finish signing in, then Check again."
                case .slack: model.failures[step] = "Show the Slack panel and finish signing in, then Check again; or Skip."
                case .welcome: break
                }
            }
        }
    }
}
