import AppKit
import SwiftUI

/// The Claude desktop app, for "is it installed?" checks and opening it.
enum ClaudeApp { static let bundleID = "com.anthropic.claudefordesktop" }

/// First-run setup, rechecked every time the Command Centre opens:
/// voice model → Claude → install Pulsar into Claude → workspace.
/// Each step is one click, shows its real state, and can be undone. Nothing
/// needs Terminal.
@MainActor
final class SetupModel: ObservableObject {
    @Published var claudeAppInstalled = false
    @Published var claudeCodeReady = false
    @Published var installed: Set<SetupGroup> = []
    @Published var foreignStatusLine = false
    @Published var pluginInstalled = false
    @Published var workspaceSkillInstalled = false

    @Published var options = SetupOptions.recommended { didSet { touchedOptions = true } }
    private var touchedOptions = false
    @Published var includePlugin = true
    @Published private(set) var pluginSourceReachable = true
    @Published private(set) var checkingPluginSource = false
    private var checkedPluginSource = false
    @Published var preview: [SetupChange]?
    @Published var busy = false
    @Published var message: String?
    @Published var error: String?

    private var installer: ClaudeIntegrationInstaller { ClaudeIntegrationInstaller() }

    /// Voice + Claude + integration are the required steps; the workspace is optional.
    var requiredDone: Bool {
        KokoroVoiceClient.isInstalled() && claudeAppInstalled && claudeCodeReady && installed.contains(.voice)
    }

    func recheck() {
        if !checkedPluginSource { checkPluginSource() }
        KokoroModelManager.shared.refresh()
        claudeAppInstalled = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ClaudeApp.bundleID) != nil
        claudeCodeReady = FileManager.default.fileExists(atPath: ClaudeAddOns.defaultClaudeDir.path)
        installed = installer.installedGroups()
        // Start from what's already wired, so "Update" never looks like it would
        // drop something the user chose before (unticked groups are left alone anyway).
        if !touchedOptions {
            options.groups.formUnion(installed.subtracting([.statusLine]))
            touchedOptions = false
        }
        foreignStatusLine = installer.hasForeignStatusLine()
        workspaceSkillInstalled = ClaudeAddOns.isWorkspaceSkillInstalled()
        Task { pluginInstalled = await ClaudeAddOns.isPluginInstalled() }
    }

    func checkPluginSource() {
        guard !checkingPluginSource else { return }
        checkedPluginSource = true
        checkingPluginSource = true
        let source = ClaudeAddOns.pluginSource
        Task {
            let reachable = await Task.detached(priority: .utility) {
                guard let url = URL(string: "https://github.com/" + source) else { return false }
                let session = URLSession(configuration: .ephemeral)
                defer { session.invalidateAndCancel() }
                var request = URLRequest(url: url, timeoutInterval: 5)
                request.httpMethod = "HEAD"
                do {
                    let (_, response) = try await session.data(for: request)
                    guard let response = response as? HTTPURLResponse else { return false }
                    return response.statusCode != 404
                } catch { return false }
            }.value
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
                var lines = [report.anyChange ? "Pulsar is wired into Claude." : "Already set up — nothing changed."]
                if let b = report.backupPath { lines.append("Your previous settings are backed up at \(b).") }
                if includePlugin && pluginSourceReachable && !pluginInstalled {
                    let r = await ClaudeAddOns.installPlugin()
                    lines.append("Chief of Staff plugin: \(r.message)")
                }
                message = lines.joined(separator: " ")
            } catch { self.error = error.localizedDescription }
            preview = nil
            busy = false
            recheck()
        }
    }

    func uninstall() {
        busy = true; error = nil; message = nil
        Task {
            do {
                _ = try installer.uninstall()
                var lines = ["Pulsar's hooks are removed and your own settings are back as they were."]
                if pluginInstalled {
                    let r = await ClaudeAddOns.uninstallPlugin()
                    lines.append("Chief of Staff plugin: \(r.message)")
                }
                message = lines.joined(separator: " ")
            } catch { self.error = error.localizedDescription }
            busy = false
            recheck()
        }
    }

    func setUpWorkspace() {
        error = nil
        do {
            try ClaudeAddOns.installWorkspaceSkill()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("/pulsar-workspace", forType: .string)
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ClaudeApp.bundleID) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
            message = "Copied /pulsar-workspace. In Claude, start a new Code session, paste it and press Return — that session becomes your Chief of Staff and asks which areas you want."
        } catch { self.error = error.localizedDescription }
        recheck()
    }

    func removeWorkspaceSkill() {
        ClaudeAddOns.uninstallWorkspaceSkill()
        recheck()
    }

    /// Status line: add when there's none; chain only when the user opted in.
    private var effectiveOptions: SetupOptions { options }
}

struct SetupView: View {
    @ObservedObject var model: SetupModel
    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @AppStorage("commandCentre.slackZoom") private var slackZoom = 0.85
    private var kokoro: KokoroModelManager { .shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Set up Pulsar").font(.system(size: 20, weight: .semibold))
                    Text("One click each. Pulsar adds voice, named agents and this Command Centre to Claude. It leaves everything you've set up alone.")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
                .padding(.bottom, 4)
                voiceStep
                claudeStep
                integrationStep
                workspaceStep
                slackSection
                if let m = model.message { note(m, icon: "checkmark.circle", tint: .green) }
                if let e = model.error { note(e, icon: "exclamationmark.triangle.fill", tint: .orange) }
            }
            .padding(22)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .onAppear { model.recheck(); slack.refreshSignIn() }
    }

    private var slackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Slack").font(.system(size: 14, weight: .semibold))
            HStack {
                Text(slack.signedIn ? "Signed in to Slack" + (slack.workspaceName.map { " · \($0)" } ?? "") : "Not signed in")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Sign out of Slack") { slack.signOut() }.disabled(!slack.signedIn)
                    .buttonStyle(.borderless).disabled(slack.signingOut)
            }
            HStack {
                Text("Text size").font(.system(size: 12))
                Spacer(minLength: 8)
                Picker("Text size", selection: $slackZoom) {
                    Text("Smaller").tag(0.8)
                    Text("Default").tag(0.85)
                    Text("Larger").tag(1.0)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                .frame(width: 230)
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.2)))
    }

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
                Button("Remove") { kokoro.delete() }.buttonStyle(.borderless)
            case .downloading(let f):
                ProgressView(value: f).frame(width: 140)
                Button("Cancel") { kokoro.cancel() }.buttonStyle(.borderless)
            default:
                Button("Download") { kokoro.download() }.buttonStyle(InkCapsuleButton())
            }
        }
    }

    private var claudeStep: some View {
        let done = model.claudeAppInstalled && model.claudeCodeReady
        let status = !model.claudeAppInstalled ? "Claude isn't installed. Download it from Anthropic, install it and sign in."
            : !model.claudeCodeReady ? "Claude is installed. Open it, sign in and start one Code session."
            : "Claude is installed and Claude Code has run."
        return StepCard(number: 2, title: "Claude", done: done, status: status) {
            if !model.claudeAppInstalled {
                Button("Get Claude") { NSWorkspace.shared.open(URL(string: "https://claude.ai/download")!) }
                    .buttonStyle(InkCapsuleButton())
            } else if !model.claudeCodeReady {
                Button("Open Claude") {
                    if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ClaudeApp.bundleID) {
                        NSWorkspace.shared.openApplication(at: u, configuration: .init())
                    }
                }.buttonStyle(InkCapsuleButton())
            }
            Button("Check again") { model.recheck(); model.checkPluginSource() }.buttonStyle(.borderless)
        }
    }

    private var integrationStep: some View {
        let done = model.installed.contains(.voice)
        let groups = model.installed.map(\.title).sorted()
        return StepCard(number: 3, title: "Install Pulsar into Claude", done: done,
                        status: done ? "Wired in: \(groups.joined(separator: ", "))\(model.pluginInstalled ? ", Pulsar: Chief of Staff" : "")."
                                     : "Choose what to add. You'll see every change before anything is written, and your settings are backed up first.") {
            if done {
                Button("Uninstall") { model.uninstall() }.buttonStyle(.borderless).disabled(model.busy)
            }
        } extra: {
            VStack(alignment: .leading, spacing: 8) {
                groupToggle(.voice)
                groupToggle(.drones)
                groupToggle(.persona)
                Toggle(isOn: Binding(
                    get: { model.options.statusLine != .skip && (model.options.statusLine == .chain || !model.foreignStatusLine) },
                    set: { model.options.statusLine = $0 ? (model.foreignStatusLine ? .chain : .add) : .skip; model.preview = nil })) {
                    optionLabel(.statusLine, extra: model.foreignStatusLine ? "You have your own status line; Pulsar will add itself after it." : nil)
                }
                Toggle(isOn: $model.includePlugin) { optionLabel(.commandCentre, extra: model.pluginInstalled ? "Installed." : nil) }
                    .disabled(!model.pluginSourceReachable)
                    .onChange(of: model.includePlugin) { model.preview = nil }
                if !model.pluginSourceReachable {
                    Text("The Chief of Staff plugin's source isn't reachable (it may be private), so it won't be installed.")
                        .font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Check again") { model.checkPluginSource() }
                        .buttonStyle(.borderless).disabled(model.checkingPluginSource)
                }
                HStack(spacing: 8) {
                    Button("Preview changes") { model.makePreview() }.buttonStyle(.bordered).disabled(!model.claudeCodeReady)
                    Button(done ? "Update" : "Install") { model.install() }
                        .buttonStyle(InkCapsuleButton()).disabled(model.busy || !model.claudeCodeReady)
                    if model.busy { ProgressView().controlSize(.small) }
                }
                if let p = model.preview { previewList(p) }
            }
            .toggleStyle(.checkbox)
        }
    }

    private var workspaceStep: some View {
        let done = CommandCentreConfig.load().0.chiefOfStaffSessionId != nil
        return StepCard(number: 4, title: "Set up my workspace (optional)", done: done,
                        status: done ? "Orchestrator session configured. \(store.snapshot.sections.count) sections."
                                     : "Your Chief of Staff creates a Chief of Staff session and the sections you name, through Claude's own tools.") {
            Button(done ? "Run again" : "Set up my workspace") { model.setUpWorkspace() }
                .buttonStyle(InkCapsuleButton()).disabled(!model.installed.contains(.voice) && !model.claudeCodeReady)
            if model.workspaceSkillInstalled {
                Button("Remove starter") { model.removeWorkspaceSkill() }.buttonStyle(.borderless)
            }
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
        VStack(alignment: .leading, spacing: 1) {
            Text(g.title).font(.system(size: 12.5, weight: .semibold))
            Text([g.detail, extra].compactMap { $0 }.joined(separator: " ")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func previewList(_ changes: [SetupChange]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(changes.contains { $0.isChange } ? "These changes will be made:" : "Nothing to change — already set up.")
                .font(.system(size: 11.5, weight: .semibold))
            ForEach(SetupGroup.allCases, id: \.self) { g in
                let items = changes.filter { $0.group == g }
                if !items.isEmpty {
                    Text(g.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 2)
                    ForEach(items) { c in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: c.isChange ? "plus.circle" : "equal.circle").foregroundStyle(c.isChange ? Color.primary : .secondary)
                            Text(c.text).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(c.isChange ? Color.primary : .secondary)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func note(_ text: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle().fill(done ? Color.green : Color.primary.opacity(0.08)).frame(width: 26, height: 26)
                    if done { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white) }
                    else { Text("\(number)").font(.system(size: 12, weight: .semibold)) }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    Text(status).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) { actions }
            }
            extra.padding(.leading, 38)
        }
        .padding(14)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(done ? 0.12 : 0.2)))
    }
}
