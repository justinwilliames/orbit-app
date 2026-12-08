import AppKit
import SwiftUI

/// The window has one workspace; Tab remains a route identifier for existing links.
struct CommandCentreView: View {
    enum Tab: String, CaseIterable {
        case chief = "Pulsar", programs = "Missions", commandCentre = "Command Centre"
        /// Routes still accept the seat's old name, so `PULSAR_CC_TAB=Orchestrator` keeps working.
        init?(route: String) { self.init(rawValue: route == "Orchestrator" ? "Pulsar" : route) }
    }
    static let showWaiting = Notification.Name("Pulsar.showWaiting")
    static let windowOpened = Notification.Name("Pulsar.commandCentreWindowOpened")
    static let navigate = Notification.Name("Pulsar.commandCentreNavigate")
    let store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var setup: SetupModel
    let viewModel: DashboardViewModel
    private let modules = ModuleLayoutStore.shared
    @ObservedObject private var headlessLogs = HeadlessSessionLogs.shared
    @Environment(\.openSettings) private var openSettings
    @State private var savePreset = false
    @State private var presetName = ""
    @State private var renamingView: String?
    @State private var showRequests = false
    @AppStorage("onboarding.complete") private var onboardingComplete = false
    @AppStorage("onboarding.skipped") private var onboardingSkipped = false
    @State private var onboardingPanel: OnboardingPanel?
    @State private var checked = false
    private let meeting: MeetingAutoMute
    private let initialTab: Tab?

    init(store: AgentMapStore, slack: SlackWebModel, setup: SetupModel,
         viewModel: DashboardViewModel, initialTab: Tab? = nil, presentation: WorkloadPresentation? = nil,
         meeting: MeetingAutoMute = .shared) {
        self.meeting = meeting
        self.store = store; self.slack = slack; self.setup = setup; self.viewModel = viewModel; self.initialTab = initialTab
    }
    static func clampSplit(_ w: CGFloat, window: CGFloat) -> CGFloat {
        min(max(DesignTokens.Layout.minimumPane, w), max(DesignTokens.Layout.minimumPane, window - DesignTokens.Layout.minimumPane))
    }
    var body: some View {
        VStack(spacing: 0) {
            // Banners sit beside the window buttons: the window has no title bar row.
            DaemonRecoveryBanner().padding(.leading, ModuleGridGeometry.windowButtons.width)
            if onboardingSkipped && !onboardingComplete {
                HStack {
                    Text("Finish connecting Orbit to unlock live work.").font(.caption)
                    Spacer()
                    EventButton(id: "CommandCentreView.finish_setup", surface: "CommandCentreView", "Finish setup") { onboardingSkipped = false }
                }.padding(8).padding(.leading, ModuleGridGeometry.windowButtons.width).background(DesignTokens.surfaceAlt)
            }
            if !onboardingComplete && !onboardingSkipped && onboardingPanel != nil {
                HStack {
                    EventButton(id: "CommandCentreView.back_to_setup", surface: "CommandCentreView", "Back to setup") { onboardingPanel = nil }
                    Spacer()
                }.buttonStyle(SecondaryButtonStyle()).padding(8).padding(.leading, ModuleGridGeometry.windowButtons.width)
            }
            ModuleWorkspace(store: modules, nav: { placement in
                let actions = ModuleMenu(store: modules)
                actions.toggleVoice = { [viewModel] in Task { await viewModel.toggleMute() } }
                let host = NSHostingView(rootView: NavRailView(store: modules, placement: placement, actions: actions, viewModel: viewModel, meeting: meeting,
                    openSettings: { NotificationCenter.default.post(name: CommandCentreView.navigate, object: "Settings") })
                    .interfaceScaleRoot())
                host.sizingOptions = []
                return host
            }) { id, visibility in
                NSHostingView.frameSized(rootView: ModuleHostedContent(visibility: visibility, content: moduleContent(id).eventTarget(id.rawValue).environment(viewModel).defaultAppStorage(UISnapshotMode.defaults).interfaceScaleRoot()))
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if !onboardingComplete && !onboardingSkipped && onboardingPanel == nil {
                VStack {
                    if checked {
                        ScrollView {
                            OnboardingView(setup: setup, slack: slack, store: store,
                                openPulsarTeam: { modules.reveal(.chat); onboardingPanel = .team },
                                openSlack: { modules.reveal(.slack); onboardingPanel = .slack }, finish: finishOnboarding)
                                .frame(maxWidth: DesignTokens.Layout.onboardingWidth).frame(maxWidth: .infinity)
                        }
                    } else { SkeletonLayout(text: "Checking setup…") }
                }.padding(.top, ModuleGridGeometry.windowButtons.height).background(DesignTokens.raised)
            }
        }
        .background(SettingsActionBridge())
        .alert(renamingView == nil ? "Save view" : "Rename view", isPresented: $savePreset) {
            TextField("View name", text: $presetName)
            EventButton(id: "CommandCentreView.save", surface: "CommandCentreView", renamingView == nil ? "Save" : "Rename") {
                if let renamingView { modules.renameView(renamingView, to: presetName) } else { modules.savePreset(presetName) }
                presetName = ""
            }.disabled(!modules.canName(presetName, renaming: renamingView))
            EventButton(id: "CommandCentreView.cancel", surface: "CommandCentreView", "Cancel", role: .cancel) { presetName = "" }
        } message: { Text("Keeps which modules show, where they sit and their sizes. Names must be different from each other.") }
        .sheet(isPresented: $showRequests) {
            VStack(spacing: 0) {
                HStack {
                    Text("Requests").font(.headline)
                    Spacer()
                    EventButton(id: "CommandCentreView.close_requests", surface: "CommandCentreView", "Close") { showRequests = false }
                        .buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.cancelAction)
                }.padding(16)
                AnswerInboxView(compact: true)
            }.frame(width: 460, height: 560).background(DesignTokens.surface)
        }
        .sheet(item: $headlessLogs.selected, onDismiss: { headlessLogs.close() }) { row in
            HeadlessSessionLogPane(model: headlessLogs, row: row)
        }
        .overlay(alignment: .bottomTrailing) { DownloadToast() }
        .onReceive(NotificationCenter.default.publisher(for: ModuleMenu.saveRequested)) { note in
            renamingView = note.object as? String; presetName = renamingView ?? ""; savePreset = true
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.navigate)) { note in
            guard let route = note.object as? String else { return }
            switch route {
            case "Settings": showSettings()
            case "Reload": reloadFocused()
            case "Pulsar", "Orchestrator": modules.reveal(.chat)
            case "Missions", "Needs you": revealWaiting()
            case "Voice": Task { await viewModel.toggleMute() }
            case "Command Centre", "Live map": modules.reveal(.map)
            case "Slack": modules.reveal(.slack)
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.showWaiting)) { _ in revealWaiting() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("Pulsar.showNeedsYou"))) { _ in revealWaiting() }
        .onReceive(NotificationCenter.default.publisher(for: Self.windowOpened)) { _ in
            revealEnvironmentRoute()
        }
        .onReceive(NotificationCenter.default.publisher(for: MissionLinks.showSlack)) { _ in modules.reveal(.slack) }
        .onReceive(NotificationCenter.default.publisher(for: SessionLink.showOrchestrator)) { _ in
            modules.reveal(.chat)
            if !onboardingComplete && !onboardingSkipped { onboardingPanel = .team }
        }
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(DesignTokens.surface)
        .environment(viewModel)
        .onReceive(NotificationCenter.default.publisher(for: ClaudeConnection.changed)) { _ in
            guard !onboardingComplete else { return }
            Task {
                _ = await setup.recheck(slack: slack)
            }
        }
        .task {
            if onboardingSkipped && !UISnapshotMode.defaults.bool(forKey: "onboarding.skipConfirmed") { onboardingSkipped = false }
            if let initialTab { modules.reveal(initialTab == .chief ? .chat : initialTab == .programs ? .missions : .map) }
            revealEnvironmentRoute()
            await AnswerInbox.shared.refresh()
            if !UISnapshotMode.enabled {
                _ = await setup.recheck(slack: slack)
            }
            checked = true
        }
        .frame(minWidth: ModuleGeometry.minimumWindowWidth, minHeight: DesignTokens.Layout.minimumHeight)
        .interfaceScaleRoot()
    }
    @ViewBuilder private func moduleContent(_ id: ModuleID) -> some View {
        switch id {
        case .missions: WorkLogView()
        case .chat: OrchestratorChatSlot()
        case .slack: SlackPanel(model: slack)
        case .map: RoutingFlowView(store: store, viewModel: viewModel, open: { node in SessionLink.open(node) })
        case .cast: CastTranscriptModule(viewModel: viewModel, meeting: meeting)
        case .systemHealth: SystemHealthView(embedded: true)
        }
    }
    private func revealWaiting() {
        modules.reveal(.missions)
        // Missions is a log: questions and permission prompts are answered here.
        if AnswerInbox.shared.snapshot.attentionCount(LiveSessionStore.shared.snapshot, permissions: PermissionCenter.shared.pending, recoveryCount: StallRecoveryService.shared.cards.count, hasProposal: ModelWatchService.shared.proposal != nil, healthCount: SystemHealthModel.shared.snapshot.alerts.count, snoozed: AnswerInbox.shared.snoozed) > 0 {
            showRequests = true
        }
        NotificationCenter.default.post(name: AnswerInboxView.focusWaiting, object: nil)
    }
    private func revealEnvironmentRoute() {
        let route = ProcessInfo.processInfo.environment["PULSAR_CC_TAB"] ?? ""
        if route == "Needs you" { revealWaiting() }
        else if let tab = Tab(route: route) { modules.reveal(tab == .chief ? .chat : tab == .programs ? .missions : .map) }
    }
    private func finishOnboarding() {
        onboardingComplete = true; onboardingSkipped = false; onboardingPanel = nil
        if AnswerInbox.shared.snapshot.attentionCount(LiveSessionStore.shared.snapshot, permissions: PermissionCenter.shared.pending, recoveryCount: StallRecoveryService.shared.cards.count, hasProposal: ModelWatchService.shared.proposal != nil, healthCount: SystemHealthModel.shared.snapshot.alerts.count, snoozed: AnswerInbox.shared.snoozed) > 0 {
            revealWaiting()
        } else { modules.reveal(.map) }
    }
    private func showSettings() {
        if !SettingsWindowAction.shared.open() { openSettings() }
    }
    private func reloadFocused() {
        let responder = NSApp.keyWindow?.firstResponder as? NSView
        let chief = ChiefOfStaffWebModel.shared.webView
        if let chief, let responder, responder === chief || responder.isDescendant(of: chief) { ChiefOfStaffWebModel.shared.reloadPreservingDraft() }
        else if let responder, responder === slack.webView || responder.isDescendant(of: slack.webView) { slack.webView.reload() }
        // Typing focus elsewhere: Command-R reloads the module last clicked, when it is a web module.
        else if !ModuleLayoutStore.shared.layout.hidden.contains(ModuleLayoutStore.shared.focused) {
            WebModuleReload.reload(ModuleLayoutStore.shared.focused)
        }
    }
}

struct CastTranscriptModule: View {
    let viewModel: DashboardViewModel
    var meeting: MeetingAutoMute = .shared
    var body: some View {
        GeometryReader { geometry in
            if geometry.size.height < 200 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        DroneFace(category: viewModel.playback.currentAgentCategory ?? "pulsar", size: 32)
                        Text(DroneRegistry.speaker(for: viewModel.playback.currentAgentCategory ?? "pulsar").name)
                            .font(.headline)
                        Spacer()
                    }
                    Text(viewModel.playback.currentText ?? viewModel.playback.recentLines.first?.text ?? "No spoken lines yet")
                        .font(.system(size: 13)).lineLimit(3).textSelection(.enabled)
                    Spacer(minLength: 0)
                }.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // A fixed size from the module. Left to size itself the panel takes its height from
                // the lazy transcript's estimates, and every new line re-estimates it without end.
                OverlayScrollView {
                    AgentBar(viewModel: viewModel, sessions: .shared, embedded: true, meeting: meeting)
                        .frame(width: geometry.size.width, height: max(640, geometry.size.height))
                }
            }
        }.frame(minHeight: 0, maxHeight: .infinity).clipped()
    }
}

/// Legacy setup fixture for offscreen review captures. Live Settings has a single scene in PulsarApp.
struct CommandCentreSettingsSheet: View {
    @ObservedObject var setup: SetupModel
    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    var done: () -> Void
    var openPulsarTeam: () -> Void
    var openSlack: () -> Void
    var installationOptionsExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").pulsarText(.display)
                Spacer()
                EventButton(id: "CommandCentreView.close", surface: "CommandCentreView", "Close", action: done).buttonStyle(SecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }.padding(DesignTokens.Space.twenty)
            SetupView(model: setup, store: store, slack: slack,
                openPulsarTeam: openPulsarTeam, openSlack: openSlack,
                installationOptionsExpanded: installationOptionsExpanded)
        }
        .frame(width: DesignTokens.Layout.settingsWidth, height: DesignTokens.Layout.settingsHeight)
        .background(DesignTokens.raised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl))
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl))
    }
}

// MARK: - Shared pieces

/// A rounded card coloured only by live sub-agent drones.
struct AgentCard<Content: View>: View {
    var drone: String? = nil
    var emphasis = false
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(DesignTokens.Space.card)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(CardStyle(selected: emphasis))
    }
}

struct StatePill: View {
    let state: AgentNode.State
    var body: some View {
        HStack(spacing: DesignTokens.Space.xs) {
            StatusDot(color: state.color)
            Text(state.label)
        }
        .pulsarText(.label)
        .foregroundStyle(DesignTokens.textSecondary)
        .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xxs)
        .background(DesignTokens.raised, in: Capsule())
    }
}

// Compatibility name; every head uses the shared face geometry.
typealias DroneFace = FaceView


/// Visible agents roll up from the session and its descendants.
struct AgentChips: View {
    @Environment(DashboardViewModel.self) private var vm
    let node: AgentNode
    var body: some View {
        if node.hasClaude || node.hasCodex || !node.agents.isEmpty {
            let speaking = node.matches(sessionRef: vm.playback.sessionRef) ? vm.playback.currentAgentCategory?.lowercased() : nil
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Space.xs) {
                    if node.hasClaude { neutralChip("Claude") }
                    ForEach(node.agents, id: \.self) { chip($0, speaking: speaking == $0) }
                    if node.hasCodex { neutralChip("Codex") }
                }
            }
            .frame(height: DesignTokens.Space.twenty)
        }
    }

    private func neutralChip(_ name: String) -> some View {
        Text(name).pulsarText(.label)
            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xxs)
            .background(DesignTokens.raised, in: Capsule())
            .lineLimit(1).fixedSize()
    }

    private func chip(_ c: String, speaking: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.xs) {
            if SeatMarkIdentity(category: c) == .commandCentre {
                CommandCentreMark(size: DesignTokens.Layout.inlineIcon)
            } else {
                DroneFace(category: SeatMarkIdentity(category: c).portraitCategory ?? c, size: DesignTokens.Layout.inlineIcon)
            }
            Text(SeatMarkIdentity(category: c) == .commandCentre ? "Command Centre" : DroneRegistry.speaker(for: c).name).pulsarText(.label).foregroundStyle(droneColor(for: c))
            if speaking { Icon(.audioLines) }
        }
        .padding(.leading, DesignTokens.Space.xxs).padding(.trailing, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xxs)
        .background(DesignTokens.accentTint, in: Capsule())
        .overlay(Capsule().strokeBorder(droneColor(for: c).opacity(speaking ? 1 : 0), lineWidth: DesignTokens.Layout.iconStroke))
        .lineLimit(1).fixedSize()
        .help("\(DroneRegistry.speaker(for: c).name) is working in this session")
    }
}

private struct RunCount: View {
    let node: AgentNode
    var body: some View {
        if node.runCount > 1 {
            Text(plural(node.runCount, "run")).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                .lineLimit(1).fixedSize()
        }
    }
}

// Compatibility names for secondary surfaces still using these shared styles.
struct SessionActionButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SecondaryButtonStyle().makeBody(configuration: configuration)
    }
}
struct InkCapsuleButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PrimaryButtonStyle().makeBody(configuration: configuration)
    }
}

// MARK: - Command Centre

struct AgentMapList: View {
    @ObservedObject var store: AgentMapStore

    var body: some View {
        let snap = store.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.lg) {
                Legend()
                if let error = snap.error { Text(UserFacingText.line(error)).foregroundStyle(DesignTokens.textSecondary) }
                if let cos = snap.chiefOfStaff {
                    group("Pulsar") { AgentRow(node: cos) }
                }
                ForEach(snap.sections) { section in
                    group(section.name) {
                        if section.roots.isEmpty {
                            Text("No sessions").pulsarText(.label).foregroundStyle(DesignTokens.textTertiary)
                        }
                        ForEach(section.roots) { AgentTree(node: $0) }
                    }
                }
            }
            .padding(DesignTokens.Space.lg)
        }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            Text(title).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
            content()
        }
    }
}

private struct Legend: View {
    var body: some View {
        HStack(spacing: DesignTokens.Space.md) {
            ForEach([AgentNode.State.running, .idle, .stalled, .waiting, .blocked, .done], id: \.self) { s in
                HStack(spacing: DesignTokens.Space.xs) {
                    StatusDot(color: s.color)
                    Text(s.label).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        }
    }
}

private struct AgentTree: View {
    let node: AgentNode
    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
            AgentRow(node: node)
            if !node.children.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    ForEach(node.children) { AgentTree(node: $0) }
                }
                .padding(.leading, DesignTokens.Space.lg)
            }
        }
    }
}

struct AgentRow: View {
    @ObservedObject private var sessions = LiveSessionStore.shared
    let node: AgentNode

    var body: some View {
        EventButton(id: "CommandCentreView.sessionlink_open", surface: "CommandCentreView") { SessionLink.open(node) } label: {
            AgentCard(drone: node.agents.first, emphasis: node.state == .running) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(SessionTitle.plain(node.title)).pulsarText(.title).lineLimit(1)
                        AccountNameTag(name: sessions.snapshot.accountName(local: node.id, cli: node.id))
                        RunCount(node: node)
                        if let r = node.region {
                            Text(r).pulsarText(.label)
                                .padding(.horizontal, DesignTokens.Space.xs).padding(.vertical, DesignTokens.Space.xxs)
                                .background(DesignTokens.raised, in: Capsule())
                        }
                        Spacer(minLength: DesignTokens.Space.sm)
                        if node.openPRs > 0 {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.gitPullRequest); Text("\(node.openPRs)") }
                                .pulsarText(.label).foregroundStyle(DesignTokens.textSecondary)
                        }
                        StatePill(state: node.state)
                    }
                    if !node.detail.isEmpty {
                        Text(UserFacingText.line(node.detail)).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    }
                    AgentChips(node: node)
                }
            }
            .opacity(node.state == .idle || node.state == .done ? DesignTokens.Opacity.subdued : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(GhostButtonStyle())
        .help("Open “\(node.title)” in Orbit")
    }
}

// MARK: - Window

@MainActor
final class CommandCentreWindowController: NSObject, NSWindowDelegate, NSMenuItemValidation, WindowPresenting {
    private var window: NSWindow?
    private let savedWindow = CommandCentreWindowState()
    private let store: AgentMapStore
    private let viewModel: DashboardViewModel
    private let slack = SlackWebModel.shared
    private let setup = SetupModel()
    private let moduleMenu = ModuleMenu(store: .shared)

    init(store: AgentMapStore, viewModel: DashboardViewModel) {
        self.store = store
        self.viewModel = viewModel
    }

    /// Whether the layout shows Slack. Used for logging only; the pane's own visibility loads it.
    private var slackShown: Bool { !ModuleLayoutStore.shared.layout.hidden.contains(.slack) }

    /// Realise the hosting tree while ordered out. No activation or first-open dependency.
    func preload() {
        guard window == nil else { return }
        PulsarPerformance.preloadStarted(slackEnabled: slackShown)
        if !NativeChatSettings.enabled() { _ = ChiefOfStaffWebModel.shared }
        window = makeWindow()
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.contentView?.displayIfNeeded()
        PulsarPerformance.logPreloadMemory()
    }

    /// The Command Centre is on screen: shown, not minimised, not covered, Orbit not hidden.
    var isOnScreen: Bool {
        guard let window else { return false }
        return SpeakingCardModel.windowOnScreen(isVisible: window.isVisible, isMiniaturized: window.isMiniaturized,
            occlusionVisible: window.occlusionState.contains(.visible), appHidden: NSApp.isHidden)
    }

    func show(activate: Bool = true) {
        guard activate else { restoreInBackground(); return }
        if slackShown {
            AppLedger.panel(surface: "slack", visible: true)
        }
        preload()
        guard let window else { return }
        // A menu-bar (accessory) app can't own a full-screen window or appear in
        // the Dock / ⌘-Tab, so become a regular app while the window is open.
        NSApp.setActivationPolicy(DockPresence.policy(windowOpen: true))
        store.windowOpened()
        Task { await setup.recheck(slack: slack) }
        savedWindow.save(open: true, frame: window.frame)
        UserWindowPresentation.show(window, activate: false)
        NotificationCenter.default.post(name: CommandCentreView.windowOpened, object: nil)
        // The policy change only takes effect on the next run-loop pass; activating
        // in the same pass leaves the window behind whatever app was frontmost
        // (seen with the menu-bar button). Bring it forward on the next tick.
        // The deferred request is cancelled when the window has been closed.
        DispatchQueue.main.async {
            guard window.isVisible else { return }
            UserWindowPresentation.show(window)
        }
    }

    func restoreInBackground() {
        preload()
        guard let window else { return }
        NSApp.setActivationPolicy(DockPresence.policy(windowOpen: true))
        if let frame = savedWindow.frame { window.setFrame(frame, display: false) }
        window.orderBack(nil)
        savedWindow.save(open: true, frame: window.frame)
        store.windowOpened()
        NotificationCenter.default.post(name: CommandCentreView.windowOpened, object: nil)
    }

    func saveWindowState() {
        guard let window else { return }
        // The full-screen frame is the screen, not the user's window. Saving it would reopen
        // the window at screen size, under the menu bar, after a relaunch.
        guard !FullScreenChrome.isFullScreen(window) else { return }
        savedWindow.save(open: savedWindow.wasOpen, frame: window.frame)
    }
    func windowDidMove(_ notification: Notification) { if window?.isVisible == true { saveWindowState() } }
    func windowDidResize(_ notification: Notification) { if window?.isVisible == true { saveWindowState() } }

    /// The menu bar hides in full screen, so the modules and the nav take the whole screen.
    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions = []) -> NSApplication.PresentationOptions {
        FullScreenChrome.options(proposedOptions, alwaysShowToolbar: FullScreenChrome.alwaysShowToolbar)
    }
    func windowDidExitFullScreen(_ notification: Notification) { saveWindowState() }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: DesignTokens.Layout.windowWidth, height: DesignTokens.Layout.windowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        w.title = AppName.name
        w.tabbingMode = .disallowed
        // Full-window content: no toolbar and no title, only the window buttons at the top left.
        // The nav bar and the modules start at the top edge; the workspace keeps them clear of the buttons.
        Self.applyChrome(w)
        w.minSize = NSSize(width: ModuleGeometry.minimumWindowWidth, height: DesignTokens.Layout.minimumHeight)
        installNavigationMenu()
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("PulsarCommandCentre")
        w.contentView = NSHostingView.frameSized(rootView: CommandCentreView(
            store: store, slack: slack, setup: setup, viewModel: viewModel))
        if let frame = savedWindow.frame { w.setFrame(frame, display: false) }
        else if !w.setFrameUsingName("PulsarCommandCentre") { w.center() }
        return w
    }

    static func applyChrome(_ window: NSWindow) {
        window.styleMask.insert(.fullSizeContentView)
        window.toolbar = nil
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
    }

    private func installNavigationMenu() {
        let menu = NSApp.mainMenu ?? NSMenu()
        NSApp.mainMenu = menu
        moduleMenu.installViewMenu(in: menu)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.title == "Reload" else { return true }
        guard let responder = window?.firstResponder as? NSView else { return false }
        let panels = [ChiefOfStaffWebModel.shared.webView, slack.webView].compactMap { $0 }
        return panels.contains { !$0.isHiddenOrHasHiddenAncestor && (responder === $0 || responder.isDescendant(of: $0)) }
    }

    @objc private func navigate(_ sender: NSMenuItem) {
        NotificationCenter.default.post(name: CommandCentreView.navigate, object: sender.title)
    }


    func windowWillClose(_ notification: Notification) {
        if let window {
            savedWindow.save(open: false, frame: FullScreenChrome.isFullScreen(window) ? savedWindow.frame ?? window.frame : window.frame)
        }
        window?.orderOut(nil)
        store.windowClosed()
        if slackShown {
            AppLedger.panel(surface: "slack", visible: false)
        }
        // Back to a menu-bar-only app once the window is gone. The store keeps
        // polling: the menu-bar count and spoken updates don't need the window.
        NSApp.setActivationPolicy(DockPresence.policy(windowOpen: false))
    }
}

/// One reload control for the web panes, left of Settings. Click reloads the focused pane;
/// Option-click reloads both. It spins while either pane is loading.
struct HeaderReloadButton: View {
    @ObservedObject var orchestrator: ChiefOfStaffWebModel
    @ObservedObject var slack: SlackWebModel
    let reloadFocused: () -> Void
    let reloadBoth: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle = 0.0

    /// A pane counts only once it has a page; a pane never opened would otherwise spin forever.
    private var loading: Bool {
        (orchestrator.loading && orchestrator.webView?.url != nil) || (slack.loading && slack.webView.url != nil)
    }

    var body: some View {
        EventButton(id: "CommandCentreView.press", surface: "CommandCentreView") {
            if NSEvent.modifierFlags.contains(.option) { reloadBoth() } else { reloadFocused() }
        } label: {
            Icon(.rotateCw, size: .medium).rotationEffect(.degrees(angle))
        }
        .buttonStyle(GhostButtonStyle())
        .help("Reload (Option-click reloads both)")
        .accessibilityLabel("Reload").accessibilityHint("Option-click reloads both panes")
        .accessibilityValue(loading ? "Loading" : "")
        .onChange(of: loading, initial: true) { _, isLoading in
            guard !reduceMotion else { return }
            if isLoading {
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { angle = 360 }
            } else {
                withAnimation(.default) { angle = 0 }
            }
        }
    }
}

/// Full-screen behaviour for the main window. On a display with a camera housing macOS keeps
/// the strip beside it black in full screen; the space the app can win back is the toolbar's.
@MainActor
enum FullScreenChrome {
    static let alwaysShowToolbarKey = "fullScreen.alwaysShowToolbar"
    /// AppKit adds its own Enter Full Screen item to the View menu unless this is false.
    nonisolated static let appKitMenuItemKey = "NSFullScreenMenuItemEverywhere"
    static var alwaysShowToolbar: Bool {
        get { UserDefaults.standard.bool(forKey: alwaysShowToolbarKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: alwaysShowToolbarKey)
            // Presentation options are read on entry; apply a change made while in full screen now.
            if NSApp.windows.contains(where: isFullScreen) {
                NSApp.presentationOptions = options(NSApp.presentationOptions, alwaysShowToolbar: newValue)
            }
        }
    }
    static func isFullScreen(_ window: NSWindow) -> Bool { window.styleMask.contains(.fullScreen) }
    nonisolated static func options(_ proposed: NSApplication.PresentationOptions, alwaysShowToolbar: Bool) -> NSApplication.PresentationOptions {
        // autoHideToolbar is only valid alongside fullScreen and autoHideMenuBar.
        var options = proposed.union([.fullScreen, .autoHideMenuBar])
        if alwaysShowToolbar { options.remove(.autoHideToolbar) } else { options.insert(.autoHideToolbar) }
        return options
    }
}

/// Pulsar ships as a menu-bar agent (LSUIElement) and becomes a regular app, with a Dock
/// icon and a ⌘-Tab entry, whenever its window is open, including a window restored in the
/// background after a relaunch.
enum DockPresence {
    static func policy(windowOpen: Bool) -> NSApplication.ActivationPolicy { windowOpen ? .regular : .accessory }
}
