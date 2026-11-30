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
        case .claude: return "Connect to Claude"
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
    @Published private(set) var seatsReady = false
    @Published private(set) var notificationsGranted = false
    @Published private(set) var microphoneGranted = false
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

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        current = OnboardingStep(rawValue: defaults.integer(forKey: "onboarding.currentStep")) ?? .welcome
        welcomed = defaults.bool(forKey: "onboarding.welcomed")
        skipped = Set((defaults.array(forKey: "onboarding.skipped") as? [Int] ?? []).compactMap(OnboardingStep.init(rawValue:)))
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
        defaults.set(skipped.map(\.rawValue).sorted(), forKey: "onboarding.skipped")
    }

    func refresh() async {
        seatsReady = Self.seatsExist()
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsGranted = status == .authorized || status == .provisional
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func seatsExist(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let config = home.appendingPathComponent(".claude/command-centre.json")
        guard let data = try? Data(contentsOf: config),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let team = raw["chiefOfStaffSessionId"] as? String,
              let router = raw["commandCentreSessionId"] as? String,
              !team.isEmpty, !router.isEmpty, team != router else { return false }
        // Discover scope directories; ids must match real records, never paths from config.
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        let fm = FileManager.default
        let accounts = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var found = Set<String>()
        for account in accounts {
            let scopes = (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? []
            for scope in scopes {
                let files = (try? fm.contentsOfDirectory(at: scope, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
                found.formUnion(files.filter {
                    $0.pathExtension == "json" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }.map { $0.deletingPathExtension().lastPathComponent })
                if found.contains(team) && found.contains(router) { return true }
            }
        }
        return false
    }

    func requestNotifications() {
        guard notificationsEnabled, !requesting.contains(.notifications) else { return }
        runAgain(.notifications)
        requesting.insert(.notifications)
        Task {
            defer { requesting.remove(.notifications) }
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                if !granted { failures[.notifications] = "Allow Pulsar in System Settings → Notifications, then Check again; or Skip." }
            } catch { failures[.notifications] = "\(error.localizedDescription) Check System Settings → Notifications, then retry; or Skip." }
            await refresh()
        }
    }

    func requestMicrophone() {
        guard voiceInputEnabled, !requesting.contains(.microphone) else { return }
        runAgain(.microphone)
        requesting.insert(.microphone)
        Task {
            defer { requesting.remove(.microphone) }
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted { failures[.microphone] = "Allow Pulsar in System Settings → Privacy & Security → Microphone, then Check again; or Skip." }
            await refresh()
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var setup: SetupModel
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var team: ChiefOfStaffWebModel = .shared
    let openPulsarTeam: () -> Void
    let openSlack: () -> Void
    var settings = false
    @StateObject private var model = OnboardingModel()

    private var integrationReady: Bool {
        let fm = FileManager.default
        return setup.installed.isSuperset(of: [.voice, .drones]) && setup.pluginInstalled
            && setup.workspaceSkillInstalled
            && ["skills/pulsar/SKILL.md", "skills/pulsar-team/SKILL.md"].allSatisfy {
                fm.fileExists(atPath: ClaudeAddOns.defaultClaudeDir.appendingPathComponent($0).path)
            }
    }

    private func done(_ step: OnboardingStep) -> Bool {
        switch step {
        case .welcome: return model.welcomed
        case .claude: return setup.claudeAppInstalled && setup.claudeCodeReady
        case .seats: return model.seatsReady
        case .integration: return integrationReady
        case .notifications: return model.notificationsEnabled && model.notificationsGranted
        case .microphone: return model.voiceInputEnabled && model.microphoneGranted
        case .team: return team.signedIn
        case .slack: return slack.signedIn
        }
    }

    private var complete: Bool {
        OnboardingStep.allCases.allSatisfy { done($0) || model.skipped.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !settings {
                Text("Set up Pulsar").font(.system(size: 20, weight: .semibold))
                Text("Step \(model.current.rawValue) of 7").font(.system(size: 12)).foregroundStyle(.secondary)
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
                        Button("Continue") { model.current = OnboardingStep(rawValue: model.current.rawValue + 1) ?? .slack }
                            .disabled(!done(model.current) && !model.skipped.contains(model.current))
                    } else {
                        Text(complete ? "Done — setup complete. You can run every step again in Settings." : "Finish the required steps to complete setup.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .tint(.primary)
        .onChange(of: complete) { UserDefaults.standard.set(complete, forKey: "onboarding.complete") }
        .task {
            setup.recheck()
            while !Task.isCancelled {
                team.refreshSignIn()
                slack.refreshSignIn()
                await model.refresh()
                let finished = complete
                UserDefaults.standard.set(finished, forKey: "onboarding.complete")
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func card(_ step: OnboardingStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(step.rawValue). \(step.title)").font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(done(step) ? "Done" : model.skipped.contains(step) ? "Skipped" : failure(step) != nil ? "Failed — fix below" : "Not yet")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                if settings {
                    Button("Run again") {
                        model.runAgain(step)
                        check(step)
                    }.buttonStyle(.borderless)
                }
            }
            Text(detail(step)).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !done(step), !model.skipped.contains(step), let fix = failure(step) {
                Text(fix).font(.system(size: 12)).textSelection(.enabled)
            }
            actions(step)
            if step.optional {
                Button("Skip") { model.skip(step) }.buttonStyle(.borderless)
                    .disabled(model.requesting.contains(step))
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.2)))
    }

    private func failure(_ step: OnboardingStep) -> String? {
        if step == .integration {
            if let error = setup.error { return error }
            if !setup.pluginSourceReachable && !setup.pluginInstalled {
                return "Use a build with the bundled Orchestrator plugin, or set commandCentrePluginSource in ~/.claude/command-centre.json to an accessible marketplace. Check again, then retry Install."
            }
        }
        return model.failures[step]
    }

    private func detail(_ step: OnboardingStep) -> String {
        switch step {
        case .welcome:
            return "Pulsar is unsigned (no Apple Developer ID). Move it to Applications and open it. If macOS blocks it, review the Gatekeeper prompt and your Privacy & Security settings. If you see “Pulsar” Not Opened with only Done and Move to Bin, choose Done, then use Open Anyway for Pulsar in System Settings."
        case .claude:
            return "Install Claude desktop, sign in, and start a Code session. Pulsar checks the desktop app, ~/.claude, and the Claude CLI."
        case .seats:
            return "Run /pulsar-workspace in a Claude Code session. It creates two unpinned seats in 🛰️: 🧭 Orchestrator (voice and front door) and 🛰️ Command Centre (router), enables Remote Control in Orchestrator, and merges both discovered ids into ~/.claude/command-centre.json."
        case .integration:
            return "Install Pulsar's hooks, skills and Orchestrator plugin using the existing installer. Claude settings are merged and backed up. Reload plugins or start a new Claude session afterward."
        case .notifications:
            return "Turn notifications on to request alerts. Skip if you do not want notifications."
        case .microphone:
            return "Enable voice input features to request the microphone. Voice output does not need microphone access."
        case .team:
            return "Open the Orchestrator tab and sign in to claude.ai. Done follows that panel's sign-in status."
        case .slack:
            return "Show the Slack panel and sign in to your own workspace. Done follows the panel's sign-in status. You can skip this."
        }
    }

    @ViewBuilder private func actions(_ step: OnboardingStep) -> some View {
        switch step {
        case .welcome:
            Button("Got it") { model.acceptWelcome() }.buttonStyle(InkCapsuleButton())
        case .claude:
            HStack {
                Link("Get Claude", destination: URL(string: "https://claude.ai/download")!)
                Button("Check again") { check(step) }
            }
        case .seats:
            HStack {
                Button("Set up my workspace") { model.runAgain(step); setup.setUpWorkspace() }
                    .disabled(!done(.claude))
                Button("Check again") { check(step) }
            }
            if let message = setup.message { Text(message).font(.system(size: 12)).foregroundStyle(.secondary) }
            if let error = setup.error { Text(error).font(.system(size: 12)) }
        case .integration:
            HStack {
                Button("Install") {
                    model.runAgain(step)
                    setup.options.groups.formUnion([.voice, .drones])
                    setup.includePlugin = true
                    do { try ClaudeAddOns.installWorkspaceSkill(); setup.install() }
                    catch { setup.error = error.localizedDescription }
                }.disabled(setup.busy || setup.checkingPluginSource || !done(.claude))
                Button("Check again") { check(step) }.disabled(setup.busy)
                if setup.busy { ProgressView().controlSize(.small) }
            }
            if let message = setup.message { Text(message).font(.system(size: 12)).foregroundStyle(.secondary) }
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
        setup.recheck()
        if step == .integration { setup.checkPluginSource() }
        team.refreshSignIn()
        slack.refreshSignIn()
        Task {
            await model.refresh()
            if !done(step) {
                switch step {
                case .claude: model.failures[step] = "Install Claude desktop and Claude Code, sign in and start a Code session; then Check again."
                case .seats: model.failures[step] = "Run /pulsar-workspace and finish both seats. Both distinct ids and their session files must exist; then Check again."
                case .integration: model.failures[step] = "Retry Install to repair missing hooks, skills or the plugin; check the plugin source fix above."
                case .notifications: model.failures[step] = "Turn notifications on, allow Pulsar in System Settings → Notifications, or Skip."
                case .microphone: model.failures[step] = "Enable voice input, allow Pulsar in System Settings → Privacy & Security → Microphone, or Skip."
                case .team: model.failures[step] = "Open the Orchestrator tab and finish signing in, then Check again."
                case .slack: model.failures[step] = "Show the Slack panel and finish signing in, then Check again; or Skip."
                case .welcome: break
                }
            }
        }
    }
}
