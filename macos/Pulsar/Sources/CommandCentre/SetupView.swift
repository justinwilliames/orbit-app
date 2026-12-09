import AppKit
import SwiftUI

/// The Claude desktop app, for "is it installed?" checks and opening it.
enum ClaudeApp { static let bundleID = "com.anthropic.claudefordesktop" }

@MainActor
final class SetupModel: ObservableObject {
    @Published var claudeAppInstalled = false
    @Published var claudeCodeReady = false
    @Published var installed: Set<SetupGroup> = []
    @Published var foreignStatusLine = false
    @Published var pluginInstalled = false
    @Published var workspaceSkillInstalled = false
    @Published var replacementSeat: SetupStatus.Seat?
    /// MEMORY.md files Claude Code only partly loads. Read-only: Orbit never edits them.
    @Published private(set) var oversizedMemory: [MemoryHygiene.Finding] = []

    @Published var options = SetupOptions.recommended { didSet { touchedOptions = true } }
    private var touchedOptions = false
    @Published var includePlugin = true
    @Published private(set) var pluginSourceReachable = true
    @Published private(set) var checkingPluginSource = false
    @Published var preview: [SetupChange]?
    @Published var busy = false
    @Published var message: String?
    @Published var error: String?

    private weak var slackModel: SlackWebModel?

    private var installer: ClaudeIntegrationInstaller { ClaudeIntegrationInstaller() }

    @Published private(set) var status = SetupStatus()

    var requiredDone: Bool { status.requiredDone }

    @discardableResult
    func recheck(slack: SlackWebModel? = nil) async -> SetupStatus {
        if let slack { slackModel = slack }
        let status = await SetupStatus.read(slack: slack ?? slackModel)
        self.status = status
        if UISnapshotMode.enabled {
            claudeAppInstalled = status.claudeAppFound
            claudeCodeReady = status.claudeCLIFound
            return status
        }
        KokoroModelManager.shared.refresh()
        claudeAppInstalled = status.claudeAppFound
        claudeCodeReady = status.claudeReady
        installed = installer.installedGroups()
        if !touchedOptions {
            options.groups.formUnion(installed.subtracting([.statusLine]))
            touchedOptions = false
        }
        foreignStatusLine = installer.hasForeignStatusLine()
        workspaceSkillInstalled = ClaudeAddOns.isWorkspaceSkillInstalled()
        pluginInstalled = status.plugin == .installed
        pluginSourceReachable = status.plugin != .unavailable
        if !pluginSourceReachable { includePlugin = false; preview = nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        oversizedMemory = await Task.detached(priority: .utility) { MemoryHygiene.oversized(home: home) }.value

        return status
    }

    func checkPluginSource() {
        guard !checkingPluginSource else { return }
        checkingPluginSource = true
        Task {
            let reachable = await ClaudeAddOns.pluginSourceAvailable()
            pluginSourceReachable = reachable
            if !reachable { includePlugin = false; preview = nil }
            checkingPluginSource = false
        }
    }

    func makePreview() {
        error = nil
        do {
            var list = try installer.apply(options: effectiveOptions, dryRun: true).changes
            if includePlugin && pluginSourceReachable && !pluginInstalled {
                list.append(SetupChange(group: .commandCentre,
                    text: "Install the Pulsar: Chief of Staff plugin through Claude's plugin manager (\(ClaudeAddOns.pluginSource))", isChange: true))
            }
            preview = list
        } catch { self.error = error.localizedDescription }
    }

    func install() {
        busy = true; error = nil; message = nil
        Task {
            do {
                let report = try installer.apply(options: effectiveOptions, dryRun: false)
                var lines = [report.anyChange ? "Orbit is wired into Claude." : "Already set up — nothing changed."]
                if report.backupPath != nil { lines.append("Your previous Claude Code settings are backed up.") }
                if includePlugin && pluginSourceReachable && !pluginInstalled {
                    let r = await ClaudeAddOns.installPlugin()
                    lines.append("Pulsar plugin: \(r.message)")
                    if !r.ok { self.error = r.message }
                }
                lines += await Task.detached(priority: .userInitiated) { ToolkitRegistrar.live()?.register() ?? [] }.value
                message = lines.joined(separator: " ")
            } catch { self.error = error.localizedDescription }
            preview = nil
            busy = false
            await recheck()
        }
    }

    func uninstall() {
        busy = true; error = nil; message = nil
        Task {
            do {
                _ = try installer.uninstall()
                await Task.detached(priority: .userInitiated) { ToolkitRegistrar.live()?.unregister() }.value
                var lines = ["Orbit's hooks are removed and your own settings are back as they were."]
                if pluginInstalled {
                    let r = await ClaudeAddOns.uninstallPlugin()
                    lines.append("Chief of Staff plugin: \(r.message)")
                }
                message = lines.joined(separator: " ")
            } catch { self.error = error.localizedDescription }
            busy = false
            await recheck()
        }
    }

    func replaceSeat(_ seat: SetupStatus.Seat) {
        error = nil
        do {
            let url = CommandCentreConfig.url
            let data = try SetupStatus.replacing(seat, in: Data(contentsOf: url))
            try data.write(to: url, options: .atomic)
            replacementSeat = seat
            message = "The old session is kept. Open Claude to create your new \(seat.title) seat."
        } catch { self.error = error.localizedDescription }
        Task { await recheck() }
    }

    func setUpWorkspace(sections: [String], replacing seat: SetupStatus.Seat? = nil,
                        openOrchestrator: () -> Void) {
        error = nil
        do {
            try ClaudeAddOns.installWorkspaceSkill()
            let home = FileManager.default.homeDirectoryForCurrentUser
            let ids = SetupStatus.seatIDs(home: home)
            let replacement = seat.flatMap { ids[$0.rawValue] == nil ? $0 : nil }
            let decision = SetupStatus.workspaceSetup(home: home, replacing: replacement)
            guard decision != .missingSession else {
                message = "Configured seat sessions could not be found. Restore them or use Replace in Settings. Repair invalid command-centre.json before continuing."
                return
            }
            let prompt = ClaudeAddOns.workspacePrefill(sections: sections, replacing: replacement)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            if case .reuse(let id) = decision {
                if id == ids[SetupStatus.Seat.orchestrator.rawValue] {
                    openOrchestrator()
                    message = "Paste into Pulsar and send"
                } else {
                    SessionLink.chat(SessionContext(id: id, title: "Command Centre", ask: prompt))
                    message = "Copied — paste into Pulsar"
                }
            } else if let url = ClaudeAddOns.workspaceURL(prompt: prompt) {
                AppLedger.noteHandoff(app: "claude")
                NSWorkspace.shared.open(url)
                message = "Paste and send if it isn't already there"
            }
        } catch { self.error = error.localizedDescription }
        Task { await recheck() }
    }

    func removeWorkspaceSkill() {
        ClaudeAddOns.uninstallWorkspaceSkill()
        Task { await recheck() }
    }

    /// Status line: add only when there is no third-party status line.
    private var effectiveOptions: SetupOptions { options }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    var openPulsarTeam: (() -> Void)? = nil
    var openSlack: (() -> Void)? = nil
    @State private var panel: OnboardingPanel?
    @State private var seatToReplace: SetupStatus.Seat?
    @State var installationOptionsExpanded = false
    var setupOnly = false
    private var kokoro: KokoroModelManager { .shared }

    var body: some View {
        Form {
            if !setupOnly {
            Section("Claude Code") { ClaudeConnectionView() }
            Section("Session launcher") { SessionLauncherSettings() }
            Section("You") { UserPhotoSection() }
            Section("Voice") { voiceStep }
            Section("Pulsar seat") { SeatRotationSettingsView() }
            Section("Panels") { slackSection }
            }
            Section("Setup") {
                SetupVerificationView(setup: model, slack: slack,
                    openTeam: { if let openPulsarTeam { openPulsarTeam() } else { panel = .team } },
                    openSlack: { if let openSlack { openSlack() } else { panel = .slack } })
                HStack {
                    ForEach(SetupStatus.Seat.allCases) { seat in
                        EventButton(id: "SetupView.seattoreplace", surface: "setup", "Replace \(seat.title)…") { seatToReplace = seat }
                            .disabled(model.busy || SetupStatus.seatIDs(home: FileManager.default.homeDirectoryForCurrentUser)[seat.rawValue] == nil)
                    }
                }
                Text(model.busy ? "Wait for the current connection operation to finish." : "Replace is available after a workspace session has been created.").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                if let seat = model.replacementSeat {
                    Text("Opens Claude once to create your \(seat.title) seat").font(.system(size: 11))
                    EventButton(id: "SetupView.press", surface: "setup", "Connect \(seat.title)") {
                        model.setUpWorkspace(sections: store.snapshot.sections.map(\.name), replacing: seat,
                            openOrchestrator: { if let openPulsarTeam { openPulsarTeam() } else { panel = .team } })
                    }.disabled(!model.status.claudeReady)
                }
                DisclosureGroup("Installation options", isExpanded: $installationOptionsExpanded) { integrationStep }
                if let m = model.message { note(m, icon: .circleCheck, tint: DesignTokens.done) }
                if let e = model.error { note(e, icon: .triangleAlert, tint: DesignTokens.danger) }
                ForEach(model.oversizedMemory) { finding in
                    note(finding.message(home: FileManager.default.homeDirectoryForCurrentUser),
                         icon: .triangleAlert, tint: DesignTokens.warning)
                }
            }
            Section("About") {
                LabeledContent("Orbit", value: PulsarAppInfo.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development")
                Text(AgentPresentation.tagline)
                    .font(.system(size: 13)).foregroundStyle(DesignTokens.textSecondary)
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(DesignTokens.raised)
        .font(.system(size: 13))
        .tint(DesignTokens.accentText)
        .task { await model.recheck(slack: slack) }
        .alert("Replace \(seatToReplace?.title ?? "seat")?", isPresented: Binding(
            get: { seatToReplace != nil }, set: { if !$0 { seatToReplace = nil } }), presenting: seatToReplace) { seat in
            EventButton(id: "SetupView.replace", surface: "setup", "Replace", role: .destructive) {
                model.replaceSeat(seat)
                seatToReplace = nil
            }
            EventButton(id: "SetupView.cancel", surface: "setup", "Cancel", role: .cancel) { seatToReplace = nil }
        } message: { _ in
            Text("The old session is kept, not deleted. Orbit will retire its seat ID and offer to open Claude once to create only this seat.")
        }
        .sheet(item: $panel) { selected in
            SetupWebPanelSheet(selected: selected, slack: slack, back: { panel = nil })
        }
    }

    private var slackSection: some View { ModulePanelSettings(slack: slack,
        openPulsarTeam: { if let openPulsarTeam { openPulsarTeam() } else { panel = .team } },
        openSlack: { if let openSlack { openSlack() } else { panel = .slack } }) }

    // MARK: Steps

    private var voiceStep: some View {
        let phase = kokoro.phase
        var done = false, status = ""
        switch phase {
        case .installed: done = true; status = "Installed on this Mac."
        case .downloading(let f): status = "Downloading… \(Int(f * 100))%"
        case .failed(let m): status = "Download failed: \(m)"
        case .notInstalled: status = "Not installed. About 315 MB, downloaded once."
        }
        return StepCard(number: 1, title: "Voice model (Kokoro)", done: done, status: status) {
            switch phase {
            case .installed:
                EventButton(id: "SetupView.remove", surface: "setup", "Remove") { kokoro.delete() }.buttonStyle(GhostButtonStyle())
            case .downloading(let f):
                ProgressView(value: f).frame(width: DesignTokens.Layout.progress)
                EventButton(id: "SetupView.cancel_2", surface: "setup", "Cancel") { kokoro.cancel() }.buttonStyle(GhostButtonStyle())
            default:
                EventButton(id: "SetupView.download", surface: "setup", "Download") { kokoro.download() }.buttonStyle(PrimaryButtonStyle())
            }
        }
    }

    private var integrationStep: some View {
        let done = model.installed.contains(.voice)
        let groups = model.installed.map(\.title).sorted()
        return StepCard(number: 3, title: "Connect Orbit to Claude Code", done: done,
                        status: done ? "Wired in: \(groups.joined(separator: ", "))\(model.pluginInstalled ? ", Pulsar: Chief of Staff" : "")."
                                     : "Choose what to add. You'll see every change before anything is written, and your settings are backed up first.") {
            if done {
                EventButton(id: "SetupView.uninstall", surface: "setup", "Uninstall") { model.uninstall() }.buttonStyle(GhostButtonStyle()).disabled(model.busy)
            }
        } extra: {
            VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                groupToggle(.voice)
                groupToggle(.drones)
                groupToggle(.persona)
                Toggle(isOn: Binding(
                    get: { model.options.statusLine != .skip && !model.foreignStatusLine },
                    set: { model.options.statusLine = $0 ? .add : .skip; model.preview = nil })) {
                    optionLabel(.statusLine, extra: model.foreignStatusLine ? "Your existing status line stays unchanged." : nil)
                }.disabled(model.foreignStatusLine)
                Toggle(isOn: $model.includePlugin) { optionLabel(.commandCentre, extra: model.pluginInstalled ? "Installed." : nil) }
                    .disabled(!model.pluginSourceReachable)
                    .onChange(of: model.includePlugin) { model.preview = nil }
                if !model.pluginSourceReachable {
                    Text("Pulsar plugin unavailable. Setup can continue without it. Use a build with a bundled plugin or configure an accessible commandCentrePluginSource to add it later.")
                        .font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    EventButton(id: "SetupView.check_again", surface: "setup", "Check again") { model.checkPluginSource() }
                        .buttonStyle(GhostButtonStyle()).disabled(model.checkingPluginSource)
                }
                HStack(spacing: DesignTokens.Space.sm) {
                    EventButton(id: "SetupView.preview_changes", surface: "setup", "Preview changes") { model.makePreview() }.buttonStyle(SecondaryButtonStyle()).disabled(!model.claudeCodeReady)
                    EventButton(id: "SetupView.model_install", surface: "setup", done ? "Reconnect" : "Connect") { model.install() }
                        .buttonStyle(PrimaryButtonStyle()).disabled(model.busy || !model.claudeCodeReady)
                    if model.busy { ProgressView().controlSize(.small) }
                }
                if let p = model.preview { previewList(p) }
            }
            .toggleStyle(.checkbox)
        }
    }

    // MARK: Pieces

    private func groupToggle(_ g: SetupGroup) -> some View {
        Toggle(isOn: Binding(
            get: { model.options.groups.contains(g) },
            set: { on in
                if on { model.options.groups.insert(g) } else { model.options.groups.remove(g) }
                model.preview = nil
            })) {
            optionLabel(g, extra: model.installed.contains(g) ? "Installed." : nil)
        }
    }

    private func optionLabel(_ g: SetupGroup, extra: String?) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
            Text(g.title).font(.system(size: 13))
            Text(UserFacingText.line([g.detail, extra].compactMap { $0 }.joined(separator: " "))).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func previewList(_ changes: [SetupChange]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            Text(changes.contains { $0.isChange } ? "These changes will be made:" : "Nothing to change — already set up.")
                .font(.system(size: 11))
            ForEach(SetupGroup.allCases, id: \.self) { g in
                let items = changes.filter { $0.group == g }
                if !items.isEmpty {
                    Text(g.title).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).padding(.top, DesignTokens.Space.xxs)
                    ForEach(items) { c in
                        HStack(alignment: .top, spacing: DesignTokens.Space.sm) {
                            Icon(c.isChange ? .circlePlus : .circleEqual).foregroundStyle(c.isChange ? DesignTokens.textPrimary : DesignTokens.textSecondary)
                            Text(c.text.replacingOccurrences(of: #"(?:~|/)[^\s,;)]*"#, with: "Claude Code files", options: .regularExpression)).font(.system(size: 12)).foregroundStyle(c.isChange ? DesignTokens.textPrimary : DesignTokens.textSecondary)
                        }
                    }
                }
            }
        }
        .padding(DesignTokens.Space.card)
        .modifier(CardStyle())
    }

    private func note(_ text: String, icon: Icon.Name, tint: Color) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Space.sm) {
            Icon(icon).foregroundStyle(tint)
            Text(text).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}

private struct StepCard<Actions: View, Extra: View>: View {
    let number: Int
    let title: String
    let done: Bool
    let status: String
    @ViewBuilder var actions: Actions
    @ViewBuilder var extra: Extra

    init(number: Int, title: String, done: Bool, status: String,
         @ViewBuilder actions: () -> Actions, @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.number = number; self.title = title; self.done = done; self.status = status
        self.actions = actions(); self.extra = extra()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.md) {
            HStack(alignment: .top, spacing: DesignTokens.Space.md) {
                ZStack {
                    Circle().fill(done ? DesignTokens.textPrimary : DesignTokens.raised).frame(width: DesignTokens.Layout.stepNumber, height: DesignTokens.Layout.stepNumber)
                    if done { Icon(.check).foregroundStyle(DesignTokens.surface) }
                    else { Text("\(number)").font(.system(size: 11)) }
                }
                VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
                    Text(title).font(.system(size: 13))
                    Text(UserFacingText.line(status)).font(.system(size: 11)).foregroundStyle(DesignTokens.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DesignTokens.Space.sm)
                HStack(spacing: DesignTokens.Space.sm) { actions }
            }
            extra.padding(.leading, DesignTokens.Layout.stepInset)
        }
        .padding(DesignTokens.Space.card)
        .modifier(CardStyle())
    }
}

/// Settings' own web panel sheet, including its native Back to setup control.
struct SetupWebPanelSheet: View {
    let selected: OnboardingPanel
    @ObservedObject var slack: SlackWebModel
    let back: () -> Void
    var body: some View {
        VStack {
            EventButton(id: "SetupView.back_to_setup", surface: "setup", "Back to setup", action: back).buttonStyle(GhostButtonStyle())
            if selected == .team { ChiefOfStaffPanel(model: .shared) }
            else { SlackPanel(model: slack) }
        }
        .padding(DesignTokens.Space.lg)
        .frame(width: DesignTokens.Layout.setupWidth, height: DesignTokens.Layout.minimumWindow)
        .tint(DesignTokens.accentText)
    }
}
