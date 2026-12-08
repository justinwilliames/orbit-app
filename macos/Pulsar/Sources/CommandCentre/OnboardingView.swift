import AppKit
import AVFoundation
import SwiftUI
import UserNotifications

enum OnboardingPanel: String, Identifiable {
    case team, slack
    var id: String { rawValue }
}

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case welcome, claude, seats, integration, voice, notifications, microphone, team, slack
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .welcome: return "Welcome to " + AppName.name
        case .claude: return "Connect Claude Code"
        case .seats: return "Create your workspace"
        case .integration: return "Connect Orbit to Claude Code"
        case .voice: return "Download voice"
        case .notifications: return "Notifications (optional)"
        case .microphone: return "Microphone (optional)"
        case .team: return "Connect the Claude app panel"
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
    private var refreshing = false
    private let defaults: UserDefaults

    init(defaults: UserDefaults = UISnapshotMode.defaults) {
        self.defaults = defaults
        if !defaults.bool(forKey: "onboarding.voiceStepAdded") {
            let old = defaults.integer(forKey: "onboarding.currentStep")
            if old >= 4 { defaults.set(old + 1, forKey: "onboarding.currentStep") }
            if let oldSkipped = defaults.array(forKey: "onboarding.skippedSteps") as? [Int] {
                defaults.set(oldSkipped.map { $0 >= 4 ? $0 + 1 : $0 }, forKey: "onboarding.skippedSteps")
            }
            defaults.set(true, forKey: "onboarding.voiceStepAdded")
        }
        current = OnboardingStep(rawValue: defaults.integer(forKey: "onboarding.currentStep")) ?? .welcome
        welcomed = defaults.bool(forKey: "onboarding.welcomed")
        skipped = Set((defaults.array(forKey: "onboarding.skippedSteps") as? [Int] ?? defaults.array(forKey: "onboarding.skipped") as? [Int] ?? []).compactMap(OnboardingStep.init(rawValue:)).filter(\.optional))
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
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        status = await SetupStatus.read(slack: slack)
        hasRead = true
        for step in Array(failures.keys) {
            if step == .notifications && status.notificationsGranted || step == .microphone && status.microphoneGranted {
                failures[step] = nil
            }
        }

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
            if !status.notificationsGranted { failures[.notifications] = "Allow \(AppName.name) in System Settings → Notifications, or choose Skip." }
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
            if !status.microphoneGranted { failures[.microphone] = "Allow \(AppName.name) in System Settings → Privacy & Security → Microphone, or choose Skip." }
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
    var finish: () -> Void = {}
    private var kokoro: KokoroModelManager { .shared }
    @StateObject private var model = OnboardingModel()
    @StateObject private var team = OnboardingTeamModel()

    private func done(_ step: OnboardingStep) -> Bool {
        switch step {
        case .welcome: return model.welcomed
        case .claude: return connection.connected
        case .seats: return model.status.seatsReady
        case .integration: return model.status.integrationReady
        case .voice: return model.status.voiceReady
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
                Text("Set up " + AppName.name).font(.system(size: DesignTokens.TypeSize.heading, weight: .semibold))
                Text("Step \(team.step.map { OnboardingStep.allCases.count + $0.rawValue + 1 } ?? model.current.rawValue + 1) of \(OnboardingStep.allCases.count + TeamStep.allCases.count)").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            ForEach(settings ? OnboardingStep.allCases : team.step == nil ? [model.current] : []) { step in
                card(step)
            }
            if !settings && team.step != nil {
                OnboardingTeamStepsView(team: team, openPulsarTeam: openPulsarTeam, canFinish: complete,
                                        requiredLine: requiredLine, finish: finishSetup)
            } else if !settings {
                HStack {
                    EventButton(id: "OnboardingView.back", surface: "setup", "Back") { model.current = OnboardingStep(rawValue: model.current.rawValue - 1) ?? .welcome }
                        .disabled(model.current == .welcome)
                    Spacer()
                    if model.current == .welcome {
                        EmptyView()
                    } else if model.current != .slack {
                        EventButton(id: "OnboardingView.continue", surface: "setup", "Continue") { model.current = OnboardingStep(rawValue: model.current.rawValue + 1) ?? .slack }
                            .disabled(!done(model.current) && !model.skipped.contains(model.current))
                            .buttonStyle(PrimaryButtonStyle())
                    } else {
                        EventButton(id: "OnboardingView.open_live_work", surface: "setup", "Open live work") {
                            guard complete else { return }
                            finishSetup()
                        }.disabled(!complete)
                        EventButton(id: "OnboardingView.set_up_drones", surface: "setup", "Set up your drones") { team.start() }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                }
                .padding(.top, model.current == .slack ? 20 : 0)
                if model.current == .slack && !complete {
                    Text(requiredLine)
                        .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        }
        .padding(settings ? 0 : 24)
        .background(DesignTokens.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(settings ? .clear : DesignTokens.border))
        .padding(settings ? 0 : 24)
        .tint(DesignTokens.accentText)
        .onChange(of: setup.busy) {
            if !setup.busy {
                Task {
                    await model.refresh()
                    if !done(.integration) { model.failures[.integration] = setup.error }
                }
            }
        }

        .task(id: true) {
            model.slack = slack
            if !UISnapshotMode.enabled { await connection.check(); kokoro.refresh() }
            await model.refresh()
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            Task {
                if model.current == .claude && !UISnapshotMode.enabled { await connection.check() }
                await model.refresh()
            }
        }
    }

    private func card(_ step: OnboardingStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(step.rawValue + 1). \(step.title)").font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
                Spacer()
                Text(step == .slack ? (done(step) ? "Connected" : "Not connected · optional") : done(step) ? "Done" : model.skipped.contains(step) ? "Skipped" : failure(step) != nil ? "Failed — fix below" : "To do")
                    .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                if settings {
                    EventButton(id: "OnboardingView.redo", surface: "setup", "Redo") {
                        check(step)
                    }.buttonStyle(GhostButtonStyle())
                }
            }
            Text(UserFacingText.line(detail(step))).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if !done(step), !model.skipped.contains(step), let fix = failure(step) {
                Text(fix).font(.system(size: DesignTokens.TypeSize.caption)).textSelection(.enabled)
            }
            actions(step)
            if !done(step) { Text(UserFacingText.line(blockedReason(step))).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
            if step.optional && step != .slack && !done(step) {
                EventButton(id: "OnboardingView.skip", surface: "setup", "Skip") { model.skip(step) }.buttonStyle(GhostButtonStyle())
                    .disabled(model.requesting.contains(step))
            }
        }
        .padding(DesignTokens.Space.md)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous).strokeBorder(DesignTokens.border))
    }

    private var requiredLine: String {
        "Required: " + OnboardingStep.allCases.filter { !$0.optional && !done($0) }.map(\.title).joined(separator: ", ")
    }

    private func finishSetup() {
        team.finished()
        SetupRecord.finish(defaults: UISnapshotMode.defaults, home: UISnapshotMode.enabled ? UISnapshotMode.isolatedHome : FileManager.default.homeDirectoryForCurrentUser)
        finish()
    }

    private func failure(_ step: OnboardingStep) -> String? {
        return model.failures[step]
    }

    private func detail(_ step: OnboardingStep) -> String {
        switch step {
        case .welcome:
            return AgentPresentation.tagline + " First, connect Claude Code and download the voice."
        case .claude:
            return "Required to activate Orbit. Sign in through Claude Code in Terminal. Orbit never reads, stores or types credentials."
        case .seats:
            switch SetupStatus.workspaceSetup(home: FileManager.default.homeDirectoryForCurrentUser) {
            case .reuse: return "Create or repair your workspace in your existing session."
            case .create: return "Opens the Claude app once to create two sessions: one to run things and one for your own work."
            case .missingSession: return "Restore your configured sessions or use Replace in Settings."
            }
        case .integration:
            return "Connect Orbit’s hooks, skills and Chief of Staff plugin to Claude Code. Claude settings are merged and backed up. Reload plugins or start a new Claude Code session afterward."
        case .voice:
            return "Required for spoken updates. Download 315 MB once; speech then runs on this Mac."
        case .notifications:
            return "Turn notifications on to request alerts. Skip if you do not want notifications."
        case .microphone:
            return "Enable voice input features to request the microphone. Voice output does not need microphone access."
        case .team:
            return "Open the Orchestrator tab and sign in to claude.ai. The connection is detected automatically."
        case .slack:
            return "Slack is optional. Connect your workspace now or open live work and add it later in Settings."
        }
    }

    @ViewBuilder private func actions(_ step: OnboardingStep) -> some View {
        switch step {
        case .welcome:
            DisclosureGroup("Having trouble opening Orbit?") {
                Text("Move Orbit to Applications and open it. Orbit is unsigned. If macOS blocks it, choose Done, then open System Settings → Privacy & Security and use Open Anyway for Orbit.")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            EventButton(id: "OnboardingView.continue_2", surface: "setup", "Continue") { model.acceptWelcome(); model.current = .claude }.buttonStyle(InkCapsuleButton())
        case .claude:
            ClaudeConnectionView(connection: connection)
            SessionLauncherSettings()
        case .seats:
            HStack {
                EventButton(id: "OnboardingView.create_your_workspace", surface: "setup", "Create your workspace") {
                    model.runAgain(step)
                    setup.setUpWorkspace(sections: store.snapshot.sections.map(\.name), openOrchestrator: openPulsarTeam)
                    Task { await model.refresh() }
                }
                    .disabled(!done(.claude))

            }
            Text("Existing sessions are reused. Paste the setup prompt and send.").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            if let message = setup.message { Text(message).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary) }
            if let error = setup.error { Text(UserFacingText.line(error)).font(.system(size: DesignTokens.TypeSize.caption)) }
        case .integration:
            if model.hasRead && model.status.staleSkillFiles > 0 {
                let n = model.status.staleSkillFiles
                Text("\(n) installed Pulsar skill file\(n == 1 ? " is" : "s are") older than this version of Orbit. Install updates \(n == 1 ? "it" : "them").").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            if model.hasRead && model.status.plugin == .unavailable {
                Text("Orchestrator plugin unavailable — setup can continue without it.").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
            }
            HStack {
                EventButton(id: "OnboardingView.connect", surface: "setup", "Connect") {
                    model.runAgain(step)
                    setup.options.groups.formUnion([.voice, .drones, .persona])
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
                if setup.busy { ProgressView().controlSize(.small) }
            }
            if let message = setup.message { Text(message).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary) }
        case .voice:
            switch kokoro.phase {
            case .installed: Label("Ready for spoken updates", systemImage: "checkmark.seal")
            case .downloading(let progress):
                ProgressView(value: progress)
                EventButton(id: "OnboardingView.cancel_download", surface: "setup", "Cancel download") { kokoro.cancel() }
            case .notInstalled, .failed:
                EventButton(id: "OnboardingView.download_voice_315_mb", surface: "setup", "Download voice (315 MB)") { kokoro.download() }.disabled(!KokoroVoiceClient.isSupported)
                if !KokoroVoiceClient.isSupported { Text("Voice requires a Mac with Apple silicon.").font(.caption) }
                if case .failed(let message) = kokoro.phase { Text(message).font(.caption).foregroundStyle(DesignTokens.danger) }
            }
        case .notifications:
            HStack {
                EventButton(id: "OnboardingView.allow_notifications", surface: "setup", "Allow notifications") { model.notificationsEnabled = true; model.requestNotifications() }
                    .disabled(model.requesting.contains(step))

            }
        case .microphone:
            HStack {
                EventButton(id: "OnboardingView.allow_microphone", surface: "setup", "Allow microphone") { model.voiceInputEnabled = true; model.requestMicrophone() }
                    .disabled(model.requesting.contains(step))

            }
        case .team:
            HStack {
                EventButton(id: "OnboardingView.open_orchestrator_tab", surface: "setup", "Open Orchestrator tab") { model.runAgain(step); openPulsarTeam() }

            }
        case .slack:
            HStack {
                EventButton(id: "OnboardingView.show_slack_panel", surface: "setup", "Show Slack panel") { model.runAgain(step); openSlack() }

            }
        }
    }

    private func blockedReason(_ step: OnboardingStep) -> String {
        if step == .seats || step == .integration, !done(.claude) { return "Connect Claude Code to continue." }
        if setup.busy { return "Connecting Orbit. Wait for this operation to finish." }
        if model.requesting.contains(step) { return "Respond to the macOS permission prompt to continue." }
        switch step {
        case .welcome: return "Continue to connect your first session."
        case .claude: return "Connect Claude Code to continue. Connection checks run automatically."
        case .seats: return "Create both workspace sessions to continue. Orbit checks automatically."
        case .integration: return "Connect the Orbit integration to continue."
        case .voice: return "Finish the voice download to continue."
        case .notifications, .microphone: return "Allow access or choose Skip. Permissions are checked automatically."
        case .team: return "Sign in to the Claude app panel to continue."
        case .slack: return "You can add Slack later in Settings."
        }
    }

    private func check(_ step: OnboardingStep) {
        model.runAgain(step)
        Task {
            if step == .claude && !UISnapshotMode.enabled { await connection.check() }
            await model.refresh()
            if !done(step) {
                switch step {
                case .claude: model.failures[step] = "Connect Claude Code in Terminal. Orbit checks the connection automatically."
                case .seats: model.failures[step] = "Create both workspace sessions. Orbit detects them automatically."
                case .integration: model.failures[step] = "Connect again to repair missing hooks, skills or the Chief of Staff plugin."
                case .notifications: model.failures[step] = "Allow \(AppName.name) in System Settings → Notifications, or Skip."
                case .microphone: model.failures[step] = "Allow \(AppName.name) in System Settings → Privacy & Security → Microphone, or Skip."
                case .team: model.failures[step] = "Open the Claude app panel and finish signing in. Orbit checks automatically."
                case .slack: model.failures[step] = "Connect Slack now or add it later in Settings."
                case .voice: model.failures[step] = "Download voice to continue."
                case .welcome: break
                }
            }
        }
    }
}
