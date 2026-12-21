import AppKit
import Sparkle
import SwiftUI

struct SettingsView: View {
    let viewModel: DashboardViewModel
    let updater: SPUUpdater
    let store: AgentMapStore
    @AppStorage(SessionLink.developerActionsKey) private var developerActions = false
    @AppStorage(SpeakingCardModel.enabledKey) private var speakingCard = true
    @StateObject private var workspaceSetup = SetupModel()

    @ObservedObject private var windowAction = SettingsWindowAction.shared
    @ObservedObject private var crashCapture = CrashCaptureStore.shared
    @State private var restartGeneration = UUID()
    @State private var statusMessage: String?
    @State private var statusKind: StatusKind = .info

    enum StatusKind { case ok, error, info }

    /// AppKit controls come in fixed sizes; pick the one nearest the interface size.
    static func controlSize(_ scale: Double) -> ControlSize {
        scale < 0.9 ? .small : scale > 1.05 ? .large : .regular
    }

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $windowAction.section)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(windowAction.section.title).font(DesignTokens.Typography.system(17, weight: .bold))
                sectionContent
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(DesignTokens.surface)
        .font(DesignTokens.Typography.system(13))
        .controlSize(Self.controlSize(DesignTokens.scale))
        .buttonStyle(SecondaryButtonStyle())
        .task { await viewModel.loadSettings() }
    }

    @ViewBuilder private var sectionContent: some View {
        switch windowAction.section {
        case .general:
            Form {
                identityPreferences
                UserPhotoSection()
                ClaudeConnectionView()
                CheckForUpdatesView(updater: updater)
                SupportDevelopmentSection()
            }.formStyle(.grouped)
        case .appearance:
            Form {
                AppearanceModeSection()
                InterfaceSizeSection()
                ThemePicker()
            }.formStyle(.grouped)
        case .accounts:
            Form {
                ClaudeAccountsView()
            }.formStyle(.grouped)
        case .providers:
            Form {
                ProviderSettingsView()
                ConnectorsSettingsView()
            }.formStyle(.grouped)
        case .drones:
            DronesSettingsView()
        case .voice:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Voice health").font(DesignTokens.Typography.system(13, weight: .bold))
                    DaemonRecoveryBanner()
                    if viewModel.connectionStatus != .connected {
                        HStack {
                            Text("Voice service disconnected. Restart the local listener.").font(DesignTokens.Typography.system(10))
                            EventButton(id: "SettingsView.retry_voice_service", surface: "settings", "Retry voice service") { DaemonHealth.shared.recover() }
                        }
                    }
                    recoveryBanners
                    voiceSection
                    VoiceChatSettingsView()
                    if KokoroVoiceClient.isSupported {
                        kokoroSection
                        voicesSection
                    }
                    personaSection
                    statusBanner
                }.padding(16)
            }
        case .dictation:
            DictationSettingsView()
        case .panels:
            Form {
                Section("Workspace") {
                    Text("Drag a module header to move it; neighbouring modules slide aside. Use View → Move module for arrow-key movement, Return to drop, or Escape to cancel. Restore hidden modules from View or + Modules.")
                    Toggle("Show waiting on others in Needs you", isOn: Binding(get: { UISnapshotMode.defaults.bool(forKey: "missions.showWaitingOnOthers") }, set: { UISnapshotMode.defaults.set($0, forKey: "missions.showWaitingOnOthers") }))
                    EventButton(id: "SettingsView.reset_layout", surface: "settings", "Reset layout") { ModuleLayoutStore.shared.reset() }
                }
                Section("Web panels") { ModulePanelSettings(slack: .shared) }
                MissionSettingsView()
            }.formStyle(.grouped)
        case .setup:
            VStack(spacing: 0) {
                SetupView(model: workspaceSetup, store: store, slack: .shared,
                    openPulsarTeam: { ModuleLayoutStore.shared.reveal(.chat); AppDelegate.shared?.openCommandCentre() },
                    openSlack: { ModuleLayoutStore.shared.reveal(.slack); AppDelegate.shared?.openCommandCentre() }, setupOnly: true)
                DisclosureGroup("Agent integrations") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) { agentIntegrationsSection; statusBanner }.padding(12)
                    }.frame(height: 260)
                }.padding(.horizontal, 12)
                HStack {
                    Text("Crashes + hangs: \(crashCapture.countIn24Hours) in 24h").foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    EventButton(id: "SettingsView.open_crash_logs", surface: "settings", "Open crash logs") { NSWorkspace.shared.open(crashCapture.folder) }
                }.padding(12)
                Text(LiveFreshness.label(crashCapture.updatedAt)).font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
                if let latest = crashCapture.crashes.first { Text(latest.signature).font(DesignTokens.Typography.system(10)).textSelection(.enabled) }
            }
        case .advanced:
            Form {
                SessionLauncherSettings()
                NativeChatSettingsView()
                Section("Developer tools") { Toggle("Show developer actions", isOn: $developerActions) }
            }.formStyle(.grouped)
        }
    }

    private var identityPreferences: some View {
        Section("Agents") {
            Toggle("Agent names and personas", isOn: Binding(
                get: { AgentPresentation.shared.personasEnabled },
                set: { enabled in Task {
                    switch await viewModel.saveSettings(personasEnabled: enabled) {
                    case .success: break
                    case .failure(let message): statusMessage = message; statusKind = .error
                    }
                } }))
            Text("When off, agents use role titles, SF Symbols and a shared neutral voice.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
            Toggle("Generate lines with your Claude CLI", isOn: Binding(
                get: { AgentPresentation.shared.generateLines },
                set: { enabled in Task {
                    switch await viewModel.saveSettings(generateLines: enabled) {
                    case .success: break
                    case .failure(let message): statusMessage = message; statusKind = .error
                    }
                } }))
            Text("Sends recent status sentences to your own Claude account when you tap an agent. Off by default. Falls back to a local status template after four seconds.")
                .font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
            statusBanner
        }
    }

    // MARK: - Kokoro (opt-in on-device neural voice)

    private var kokoro: KokoroModelManager { .shared }

    /// Byte count for the subtitle — the download is large enough that the user
    /// deserves the number before they tap, and again after, on disk.
    private func mb(_ bytes: Int64) -> String {
        String(format: "%.0f MB", Double(bytes) / 1_000_000)
    }

    @ViewBuilder
    private var kokoroSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Voice model")
                .font(DesignTokens.Typography.system(10, weight: .semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            VStack(alignment: .leading, spacing: 2) {
                Text("On-device voice")
                    .font(DesignTokens.Typography.system(10, weight: .medium))
                // "macOS voices keep working either way" was true when Kokoro was
                // opt-in alongside the `say` engine. It is now the ONLY engine, so
                // that sentence promised a fallback that no longer exists — and it
                // sat directly above a Download button the user might reasonably
                // skip because of it.
                Text("A neural voice that runs entirely on this Mac. Nothing is sent anywhere. "
                     + "One 315 MB download — required, as it is the only voice Orbit uses.")
                    .font(DesignTokens.Typography.system(10))
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                EventButton(id: "SettingsView.check_for_voice_updates", surface: "settings", "Check for voice updates") { kokoro.checkForUpdates() }
                    .disabled(kokoro.isBusy || kokoro.checkingUpdates)
                if !kokoro.pendingUpdates.isEmpty {
                    EventButton(id: "SettingsView.update", surface: "settings", "Update") { kokoro.download(files: kokoro.pendingUpdates) }
                        .disabled(kokoro.isBusy || !KokoroVoiceClient.isInstalled())
                }
            }
            if let result = kokoro.updateStatus { Text(result).font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary) }

            switch kokoro.phase {
            case .notInstalled:
                EventButton(id: "SettingsView.kokoro_download", surface: "settings") { kokoro.download() } label: {
                    Label("Download voice (315 MB)", systemImage: "arrow.down.circle")
                }
                .buttonStyle(SecondaryButtonStyle())
                .controlSize(.small)

            case .downloading(let fraction):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                    HStack(spacing: 8) {
                        Text("Downloading… \(Int(fraction * 100))%")
                            .font(DesignTokens.Typography.system(10))
                            .foregroundStyle(DesignTokens.textSecondary)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                        EventButton(id: "SettingsView.cancel", surface: "settings", "Cancel") { kokoro.cancel() }
                            .buttonStyle(GhostButtonStyle())
                            .controlSize(.small)
                    }
                }

            case .installed:
                HStack(alignment: .top, spacing: 10) {
                    // No on/off switch: Kokoro is the only engine. A toggle here
                    // would offer a choice that no longer exists, and the "off"
                    // position used to mean "speak in macOS voices" — the exact
                    // behaviour this build removes.
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(DesignTokens.done)
                        .font(DesignTokens.Typography.system(13))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Voice ready")
                            .font(DesignTokens.Typography.system(10, weight: .medium))
                        Text(kokoro.installedSize().map { "Installed — \(mb($0)) on disk." }
                             ?? "Installed.")
                            .font(DesignTokens.Typography.system(10))
                            .foregroundStyle(DesignTokens.textSecondary)
                    }
                    Spacer(minLength: 0)
                }

                EventButton(id: "SettingsView.kokoro_delete", surface: "settings", role: .destructive) { kokoro.delete() } label: {
                    Label("Remove download", systemImage: "trash")
                }
                .buttonStyle(GhostButtonStyle())
                .controlSize(.small)

            case .failed(let message):
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(DesignTokens.Typography.system(10))
                        .foregroundStyle(DesignTokens.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    EventButton(id: "SettingsView.kokoro_download_2", surface: "settings") { kokoro.download() } label: {
                        Label("Try again", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .controlSize(.small)
                }
            }
        }
        // Re-derive from disk each time Settings opens: a download may have finished
        // in a previous launch, or the folder may have been deleted by hand.
        .onAppear { kokoro.refresh() }
    }

    @State private var voiceSelections: [String: String] = [:]
    @State private var pendingVoice: String?
    @State private var pendingSpeaker: String?
    @State private var confirmVoiceDownload = false
    @State private var downloadingSpeaker: String?
    @State private var downloadingVoice: String?
    @State private var voiceError: String?

    private var voicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Voices").font(DesignTokens.Typography.system(13, weight: .bold))
            ForEach(DroneRegistry.drones, id: \.category) { speaker in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(speaker.name).foregroundStyle(speaker.color)
                        Spacer()
                        EventButton(id: "SettingsView.preview", surface: "settings", "Preview") {
                            Task {
                                do { try await DaemonAPI().previewVoice(agent: speaker.category) }
                                catch { voiceError = error.localizedDescription }
                            }
                        }
                        .disabled(kokoro.isBusy || !KokoroVoiceClient.isInstalled() || !KokoroVoiceClient.isVoiceInstalled(KokoroVoiceClient.voice(forAgent: speaker.category)))
                    }
                    Picker("Voice for " + speaker.name, selection: Binding(
                        get: { voiceSelections[speaker.category] ?? KokoroVoiceClient.voice(forAgent: speaker.category) },
                        set: { voice in
                            if KokoroVoiceClient.isVoiceInstalled(voice) {
                                saveVoice(voice, speaker: speaker.category)
                            } else {
                                pendingVoice = voice
                                pendingSpeaker = speaker.category
                                confirmVoiceDownload = true
                            }
                        })) {
                        ForEach(KokoroVoiceClient.englishVoices, id: \.self) { voice in
                            Text(AgentPresentation.voiceLabel(voice) + (KokoroVoiceClient.isVoiceInstalled(voice) ? " · Downloaded" : " · Download")).tag(voice)
                        }
                    }
                    .labelsHidden()
                    .disabled(kokoro.isBusy || !KokoroVoiceClient.isInstalled())
                }
            }
            if !KokoroVoiceClient.isInstalled() { Text("Download the voice model before choosing or previewing voices.").font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary) }
            if kokoro.isBusy { Text("Wait for the voice download to finish before previewing.").font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary) }
            if let voiceError { Text(voiceError).font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.danger) }
        }
        .confirmationDialog("Download this voice?", isPresented: $confirmVoiceDownload, titleVisibility: .visible) {
            EventButton(id: "SettingsView.download_voice_about_510_kb", surface: "settings", "Download voice (about 510 KB)") {
                guard let pendingVoice, let pendingSpeaker else { return }
                downloadingSpeaker = pendingSpeaker
                downloadingVoice = pendingVoice
                kokoro.downloadVoice(pendingVoice)
            }
            EventButton(id: "SettingsView.cancel_2", surface: "settings", "Cancel", role: .cancel) { }
        } message: { Text("Downloads from the Kokoro repository. Progress and cancellation appear above.") }
        .onChange(of: kokoro.phase) { _, phase in
            guard !kokoro.isBusy, let speaker = downloadingSpeaker, let voice = downloadingVoice else { return }
            defer { downloadingSpeaker = nil; downloadingVoice = nil }
            if phase == .installed, KokoroVoiceClient.isVoiceInstalled(voice) { saveVoice(voice, speaker: speaker) }
        }
    }

    private func saveVoice(_ voice: String, speaker: String) {
        do {
            try PulsarConfig.shared.setVoiceOverride(voice, for: speaker)
            voiceSelections[speaker] = voice
        } catch { voiceError = error.localizedDescription }
    }

    /// Engine switch. Writes the config directly rather than going through the
    /// daemon's /settings PATCH — the model lives on this side of the process and
    /// the toggle must also warm/unload it, which the HTTP surface knows nothing about.

    // MARK: - Agent integrations (independent Claude/Codex installers)

    @State private var isInstallingClaude = false
    @State private var isUninstallingClaude = false
    @State private var didInstallClaude = false
    @State private var isInstallingCodex = false
    @State private var isUninstallingCodex = false
    @State private var isInstallingBoth = false

    private var integrationOperationInProgress: Bool {
        isInstallingClaude || isUninstallingClaude
            || isInstallingCodex || isUninstallingCodex || isInstallingBoth
    }

    @ViewBuilder
    private var agentIntegrationsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Agent integrations")
                .font(DesignTokens.Typography.system(10, weight: .semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            VStack(alignment: .leading, spacing: 2) {
                Text("Claude Code")
                    .font(DesignTokens.Typography.system(10, weight: .medium))
                Text("Installs the Pulsar and Pulsar Team skills plus lifecycle hooks into Claude Code.")
                    .font(DesignTokens.Typography.system(10))
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if claudeIntegrationInstalled && !isInstallingClaude {
                doneBadge("Installed — both skills and all hooks are wired.")
                EventButton(id: "SettingsView.reconnect", surface: "settings", "Reconnect") { installClaudeIntegration() }
                    .buttonStyle(GhostButtonStyle())
                    .controlSize(.small)
            } else {
                EventButton(id: "SettingsView.installclaudeintegration", surface: "settings", action: installClaudeIntegration) {
                    Label(isInstallingClaude ? "Installing…" : "Connect Claude Code",
                          systemImage: "wand.and.stars")
                }
                .buttonStyle(SecondaryButtonStyle())
                .controlSize(.small)
                .disabled(integrationOperationInProgress)
            }

            if didInstallClaude {
                EventButton(id: "SettingsView.restartclaudecode", surface: "settings", action: restartClaudeCode) {
                    Label("Restart the Claude app", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SecondaryButtonStyle())
                .controlSize(.small)
            }

            // Reversibility — the installer edits a stranger's settings.json, so it
            // must be undoable in-app. Destructive tint; best-effort + non-fatal.
            EventButton(id: "SettingsView.uninstallclaudeintegration", surface: "settings", role: .destructive, action: uninstallClaudeIntegration) {
                Label(isUninstallingClaude ? "Removing…" : "Remove from Claude Code",
                      systemImage: "trash")
            }
            .buttonStyle(SecondaryButtonStyle())
            .controlSize(.small)
            .disabled(integrationOperationInProgress)

            Divider()

            VStack(alignment: .leading, spacing: 2) {
                Text("Codex")
                    .font(DesignTokens.Typography.system(10, weight: .medium))
                Text("Installs Pulsar as a Codex plugin with both skills and lifecycle hooks.")
                    .font(DesignTokens.Typography.system(10))
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if codexIntegrationInstalled && !isInstallingCodex {
                doneBadge("Installed — Pulsar, Pulsar Team and hooks are available.")
                EventButton(id: "SettingsView.reconnect_2", surface: "settings", "Reconnect") { installCodexIntegration() }
                    .buttonStyle(GhostButtonStyle())
                    .controlSize(.small)
            } else {
                EventButton(id: "SettingsView.installcodexintegration", surface: "settings", action: installCodexIntegration) {
                    Label(isInstallingCodex ? "Installing…" : "Connect Codex",
                          systemImage: "wand.and.stars")
                }
                .buttonStyle(SecondaryButtonStyle())
                .controlSize(.small)
                .disabled(integrationOperationInProgress)
            }

            EventButton(id: "SettingsView.uninstallcodexintegration", surface: "settings", role: .destructive, action: uninstallCodexIntegration) {
                Label(isUninstallingCodex ? "Removing…" : "Remove from Codex",
                      systemImage: "trash")
            }
            .buttonStyle(SecondaryButtonStyle())
            .controlSize(.small)
            .disabled(integrationOperationInProgress)

            if !claudeIntegrationInstalled || !codexIntegrationInstalled {
                Divider()
                EventButton(id: "SettingsView.installbothintegrations", surface: "settings", action: installBothIntegrations) {
                    Label(isInstallingBoth ? "Installing both…" : "Connect both",
                          systemImage: "person.2.badge.gearshape")
                }
                .buttonStyle(PrimaryButtonStyle())
                .controlSize(.small)
                .disabled(integrationOperationInProgress)
            }
        }
    }

    /// Quit + relaunch the Claude Code desktop app if it's running. Best-effort:
    /// if it can't be found we no-op gracefully (the user restarts it themselves).
    private func restartClaudeCode() {
        let bundleID = "com.anthropic.claudefordesktop"
        let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)

        guard let appURL = NSWorkspace.shared
            .urlForApplication(withBundleIdentifier: bundleID) else {
            statusKind = .info
            statusMessage = "Couldn’t find the Claude app to restart it — quit and reopen it yourself to go live."
            return
        }

        for app in running { app.terminate() }

        let generation = UUID()
        restartGeneration = generation
        // Give it a beat to quit, then relaunch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard restartGeneration == generation else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in }
        }
        statusKind = .ok
        statusMessage = "Restarting the Claude app…"
    }

    private func uninstallClaudeIntegration() {
        isUninstallingClaude = true
        statusKind = .info
        statusMessage = "Removing Orbit from Claude Code…"
        Task {
            do {
                let installer = ClaudeIntegrationInstaller()
                let result = try await Task.detached(priority: .userInitiated) {
                    ToolkitRegistrar.live()?.unregister()
                    return try installer.uninstall()
                }.value
                await MainActor.run {
                    statusKind = .ok
                    statusMessage = "Removed Orbit from Claude Code. Restart Claude Code to finish."
                    didInstallClaude = false
                    isUninstallingClaude = false
                    _ = result
                }
            } catch {
                await MainActor.run {
                    statusKind = .error
                    statusMessage = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't remove Orbit from Claude Code: \(error.localizedDescription)"
                    isUninstallingClaude = false
                }
            }
        }
    }

    private func installClaudeIntegration() {
        isInstallingClaude = true
        statusKind = .info
        statusMessage = "Installing Orbit into Claude Code…"
        Task {
            do {
                let installer = ClaudeIntegrationInstaller()
                let result = try await Task.detached(priority: .userInitiated) {
                    let result = try installer.install()
                    ToolkitRegistrar.live()?.register()
                    return result
                }.value
                await MainActor.run {
                    statusKind = .ok
                    statusMessage = "Orbit is wired into Claude Code. Restart Claude Code to go live."
                    didInstallClaude = true
                    isInstallingClaude = false
                    _ = result
                }
            } catch {
                await MainActor.run {
                    statusKind = .error
                    statusMessage = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't set up Orbit in Claude Code: \(error.localizedDescription)"
                    isInstallingClaude = false
                }
            }
        }
    }

    private func installCodexIntegration() {
        isInstallingCodex = true
        statusKind = .info
        statusMessage = "Installing Orbit into Codex…"
        Task {
            do {
                let installer = CodexIntegrationInstaller()
                let result = try await Task.detached(priority: .userInitiated) {
                    try installer.install()
                }.value
                await MainActor.run {
                    statusKind = .ok
                    statusMessage = "Orbit is installed in Codex. Review the hook trust prompt, then start a new task."
                    isInstallingCodex = false
                    _ = result
                }
            } catch {
                await MainActor.run {
                    statusKind = .error
                    statusMessage = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't set up Orbit in Codex: \(error.localizedDescription)"
                    isInstallingCodex = false
                }
            }
        }
    }

    private func uninstallCodexIntegration() {
        isUninstallingCodex = true
        statusKind = .info
        statusMessage = "Removing Orbit from Codex…"
        Task {
            do {
                let installer = CodexIntegrationInstaller()
                let result = try await Task.detached(priority: .userInitiated) {
                    try installer.uninstall()
                }.value
                await MainActor.run {
                    statusKind = .ok
                    statusMessage = "Removed Orbit from Codex. Start a new task to finish."
                    isUninstallingCodex = false
                    _ = result
                }
            } catch {
                await MainActor.run {
                    statusKind = .error
                    statusMessage = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't remove Orbit from Codex: \(error.localizedDescription)"
                    isUninstallingCodex = false
                }
            }
        }
    }

    private func installBothIntegrations() {
        isInstallingBoth = true
        statusKind = .info
        statusMessage = "Installing Orbit into Claude Code and Codex…"
        Task {
            let outcome = await Task.detached(priority: .userInitiated) { () -> (Bool, Bool, [String]) in
                var claudeOK = false
                var codexOK = false
                var failures: [String] = []
                do {
                    _ = try ClaudeIntegrationInstaller().install()
                    claudeOK = true
                } catch {
                    failures.append("Claude Code: " + ((error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription))
                }
                do {
                    _ = try CodexIntegrationInstaller().install()
                    codexOK = true
                } catch {
                    failures.append("Codex: " + ((error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription))
                }
                return (claudeOK, codexOK, failures)
            }.value
            await MainActor.run {
                if outcome.2.isEmpty {
                    statusKind = .ok
                    statusMessage = "Orbit is installed in Claude Code and Codex. Restart Claude Code and start a new Codex task."
                    didInstallClaude = true
                } else {
                    statusKind = .error
                    let completed = [outcome.0 ? "Claude Code" : nil,
                                     outcome.1 ? "Codex" : nil].compactMap { $0 }
                    let prefix = completed.isEmpty
                        ? "Neither integration completed. "
                        : "Installed in \(completed.joined(separator: " and ")); the other setup failed. "
                    statusMessage = prefix + outcome.2.joined(separator: " · ")
                    didInstallClaude = outcome.0
                }
                isInstallingBoth = false
            }
        }
    }

    // MARK: - Persona (copyable prompt for the user's own Claude)

    @ViewBuilder
    private var personaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Persona")
                .font(DesignTokens.Typography.system(10, weight: .semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            VStack(alignment: .leading, spacing: 2) {
                Text("Give your Claude the Pulsar personality")
                    .font(DesignTokens.Typography.system(10, weight: .medium))
                Text("Copies instructions for the Pulsar personality to use in your Claude Code project.")
                    .font(DesignTokens.Typography.system(10))
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if personaInstalled {
                doneBadge("Added to your Claude Code instructions.")
            }
            EventButton(id: "SettingsView.copypersonaprompt", surface: "settings", action: copyPersonaPrompt) {
                Label("Copy Pulsar persona for your Claude", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(SecondaryButtonStyle())
            .controlSize(.small)
            .disabled(!AgentPresentation.shared.personasEnabled)
            if !AgentPresentation.shared.personasEnabled { Text("Turn on Agent names and personas to copy a persona.").font(DesignTokens.Typography.system(10)) }
        }
    }


    // MARK: - "Is it already done?" detection
    //
    // Both of these buttons used to look identical whether or not the work had
    // been done — so a fully wired machine still showed a bare "Set up Pulsar"
    // call to action, and the only way to know was to run it again and see.
    // Detection is cheap and the answer is on disk; there is no excuse for asking
    // the user to remember.

    /// The Claude Code integration is installed when BOTH halves are present: the
    /// skill on disk AND at least one Pulsar hook actually wired into settings.json.
    /// Checking only the skill directory would report success for a half-install
    /// where the files copied but the hook wiring failed — which is the failure
    /// mode most likely to leave Pulsar silent.
    private var claudeIntegrationInstalled: Bool {
        if UISnapshotMode.enabled { return false }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let requiredFiles = [
            ".claude/skills/pulsar/SKILL.md",
            ".claude/skills/pulsar/scripts/runtime-python.sh",
            ".claude/skills/orbit-team/SKILL.md",
            ".claude/skills/orbit-team/scripts/drone-liveness.sh",
        ]
        guard requiredFiles.allSatisfy({
            FileManager.default.fileExists(atPath: home.appendingPathComponent($0).path)
        }) else { return false }
        let settings = home.appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: settings),
              let text = String(data: data, encoding: .utf8) else { return false }
        // Match any Pulsar hook script, not one specific install path. the user's
        // own machine wires the hooks straight at the git checkout
        // (~/code/pulsar/scripts/...) rather than the copied skill directory, and a
        // marker that only recognised the copy reported "not installed" on a
        // machine that was fully, correctly wired.
        let requiredHooks = ["stop-hook.sh", "chime.sh", "session-start-voice.sh",
                             "turn-start.sh", "subagent-start.sh", "subagent-stop.sh"]
        return requiredHooks.allSatisfy { text.contains($0) }
    }

    private var codexIntegrationInstalled: Bool {
        UISnapshotMode.enabled ? false : CodexIntegrationInstaller.isInstalled()
    }

    /// The persona is installed when the user's CLAUDE.md carries the block this
    /// button copies. Matched on the heading, which is stable and unique.
    private var personaInstalled: Bool {
        if UISnapshotMode.enabled { return false }
        let md = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/CLAUDE.md")
        guard let data = try? Data(contentsOf: md),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("Persona: Pulsar")
    }

    /// A green seal + label, shown in place of a call to action once the thing is done.
    @ViewBuilder
    private func doneBadge(_ label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(DesignTokens.done)
            Text(label).font(DesignTokens.Typography.system(10)).foregroundStyle(DesignTokens.textSecondary)
        }
    }

    private func copyPersonaPrompt() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(Self.pulsarPersonaPrompt, forType: .string)
        statusKind = .ok
        statusMessage = "Pulsar persona copied — paste it into your CLAUDE.md."
    }

    // MARK: - Voice (local voice picker + message style + install nudge)

    @ViewBuilder
    private var voiceSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Voice")
                .font(DesignTokens.Typography.system(10, weight: .semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            Picker("Voices", selection: Binding(
                get: { viewModel.settings?.voices ?? "all" },
                set: { value in Task { _ = await viewModel.saveSettings(voices: value) } }
            )) {
                ForEach(VoiceScope.allCases, id: \.rawValue) { scope in
                    Text(scope.label).tag(scope.rawValue)
                }
            }

            VoiceVolumeRow()

            Toggle("Show a speaking card when Orbit is in the background", isOn: $speakingCard)
            Text("The card shows who is speaking and the words as they play. It stays hidden while Orbit is in front or the voice is muted.")
                .font(DesignTokens.Typography.system(10))
                .foregroundStyle(DesignTokens.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("Register")
                .font(DesignTokens.Typography.system(10, weight: .semibold))
                .foregroundStyle(DesignTokens.textSecondary)
                .tracking(0.5)

            // Label ABOVE the control — the register choice is the first
            // personality decision a new user makes; the frame must precede it.
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice register")
                    .font(DesignTokens.Typography.system(10, weight: .medium))
                Text(expletivesHint)
                    .font(DesignTokens.Typography.system(10))
                    .foregroundStyle(DesignTokens.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Picker("Voice register", selection: expletivesBinding) {
                Text("Polite").tag(false)
                Text("Potty Mouth").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var expletivesBinding: Binding<Bool> {
        Binding(
            get: { viewModel.settings?.expletivesEnabled ?? false },
            set: { newValue in Task { await viewModel.setExpletivesEnabled(newValue) } }
        )
    }

    private var expletivesHint: String {
        if viewModel.settings?.expletivesEnabled == true {
            return "Potty Mouth — status lines include the odd expletive (neutral register, no persona)."
        }
        return "Polite — clean professional status lines. Default."
    }

    // MARK: - Recovery banners (every silent state gets a visible, actionable cue)

    @ViewBuilder
    private var recoveryBanners: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.settings?.muted == true {
                recoveryBanner(icon: "speaker.slash.fill",
                               text: "Orbit is muted — no voice will play.",
                               actionLabel: "Unmute", tint: DesignTokens.textSecondary) {
                    Task { await viewModel.toggleMute() }
                }
            }
            // THE ONE THAT MATTERS: no weights means no voice at all.
            //
            // Kokoro is now the only engine, so a missing model is total silence —
            // and it was completely invisible. Every hook call still returned
            // success, /speak still answered "queued" (it responds before the async
            // synth that later fails), and markFailed() only wrote to NSLog. The
            // user got a working-looking app that never spoke and no way to find
            // out why. Removing the macOS fallback closed a masquerade and opened
            // this; it needs to shout.
            if !VoiceEngine.isReady {
                recoveryBanner(icon: "exclamationmark.triangle.fill",
                               text: "No voice model installed — Orbit cannot speak. "
                                   + "Download the voice model below.",
                               actionLabel: "Download", tint: DesignTokens.danger) {
                    kokoro.download()
                }
            }
        }
    }

    private func recoveryBanner(icon: String, text: String, actionLabel: String,
                                tint: Color, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(DesignTokens.Typography.system(10)).frame(maxWidth: .infinity, alignment: .leading)
            EventButton(id: "SettingsView.action", surface: "settings", actionLabel, action: action)
                .buttonStyle(SecondaryButtonStyle())
                .controlSize(.small)
        }
        .padding(8)
        .background(DesignTokens.accentTint)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    // MARK: - Status Banner

    @ViewBuilder
    private var statusBanner: some View {
        if let msg = statusMessage {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: statusKind == .ok ? "checkmark.circle.fill"
                                : statusKind == .error ? "exclamationmark.triangle.fill"
                                : "info.circle.fill")
                Text(msg)
                    .font(DesignTokens.Typography.system(10))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(statusBackground)
            .foregroundStyle(statusForeground)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }

    private var statusBackground: Color { DesignTokens.accentTint }

    private var statusForeground: Color {
        switch statusKind {
        case .ok: return DesignTokens.done
        case .error: return DesignTokens.danger
        case .info: return DesignTokens.textSecondary
        }
    }

    // MARK: - Copyable Pulsar persona

    static let pulsarPersonaPrompt: String = """
    ## Persona: Pulsar

    Pulsar is warm, encouraging and lightly funny. Lead with the work, explain trade-offs plainly and earn any praise. Humour comes from the current situation; never reuse a joke from earlier in the session. Make a sci-fi reference only when the work earns it; most lines make none. Polite mode has no profanity; Potty Mouth uses uncensored vocabulary.

    Every spoken line is freshly written by the agent about its current work, with no canned pools or stock fallback. There is no length cap beyond say.sh's existing 200-character hard cap, which the speaking strip relies on. Seats are never announced; never speak a seat title or a title followed by a completion announcement. Voices follow the user’s Pulsar setting: All sessions by default, Pulsar only, or Mute. No seat is special-cased for playback. Session titles are plain words: no emoji or emoji prefixes. Each drone speaks in its own register.

    Write in first person about the work, never introduce yourself. Voyager is dry and veteran; Sentinel smug and precise; Nova deadpan; Nebula eccentric and delighted; Echo quick and playful; Iris bright and articulate; Atlas blunt and gruff; Meridian dry and lawyerly; Vector brisk and decisive. No drone borrows another's register. Respect mute and a playing line; stay silent if say.sh fails.
    """
}
