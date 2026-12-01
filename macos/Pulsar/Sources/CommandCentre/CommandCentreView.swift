import AppKit
import SwiftUI

struct CommandCentreView: View {
    enum Tab: String, CaseIterable { case chief = "Orchestrator", programs = "Missions", commandCentre = "Command Centre" }

    @ObservedObject private var permissions = PermissionCenter.shared
    @ObservedObject private var inbox = AnswerInbox.shared
    @State private var initialLandingChosen = false
    @ObservedObject private var headlessLogs = HeadlessSessionLogs.shared
    @ObservedObject private var connection = ClaudeConnection.shared
    @ObservedObject private var liveSessions = LiveSessionStore.shared
    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var setup: SetupModel
    let viewModel: DashboardViewModel
    let inboxAskID: String?
    let inboxShowCompleted: Bool

    // Dev-only screenshot aid (unset in normal use): PULSAR_CC_TAB selects a Tab rawValue
    // when the Command Centre window opens; the selection is never persisted.
    static let showWaiting = Notification.Name("Pulsar.showWaiting")
    static let windowOpened = Notification.Name("Pulsar.commandCentreWindowOpened")
    @StateObject private var selection: CommandCentreSelection

    init(store: AgentMapStore, slack: SlackWebModel, setup: SetupModel,
         viewModel: DashboardViewModel, initialTab: Tab? = nil, presentation: WorkloadPresentation? = nil,
         inboxAskID: String? = nil, inboxShowCompleted: Bool = false) {
        self.inboxAskID = inboxAskID; self.inboxShowCompleted = inboxShowCompleted
        self.store = store; self.slack = slack; self.setup = setup; self.viewModel = viewModel
        _workload = StateObject(wrappedValue: presentation ?? WorkloadPresentation())
        _initialLandingChosen = State(initialValue: initialTab != nil)
        _selection = StateObject(wrappedValue: initialTab.map { CommandCentreSelection(tab: $0) } ?? CommandCentreSelection())
    }
    private var tab: Tab {
        get { selection.tab }
        nonmutating set { selection.tab = newValue }
    }
    @State private var showsSettings = false
    @State private var waitingRequest = 0
    @StateObject private var workload: WorkloadPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("agentBar.expanded") private var agentBarExpanded = true
    @AppStorage("agentBar.width") private var agentBarWidth = 300.0
    private var barWidth: CGFloat { agentBarExpanded ? AgentBar.clampedWidth(agentBarWidth) + 4 : 44 }
    @AppStorage(NativeChatSettings.key) private var useNativeChat = NativeChatSettings.defaultEnabled
    @AppStorage("commandCentre.showSlack") private var showSlack = true
    @AppStorage("onboarding.complete") private var onboardingComplete = false
    @AppStorage("onboarding.skipped") private var onboardingSkipped = false
    @State private var onboardingChecked = false
    @State private var onboardingPanel: OnboardingPanel?

    /// Slack's share of the window (0.5 = 50/50), so the split holds as the window resizes.
    @AppStorage("commandCentre.slackRatio") private var slackRatio = 0.5
    @State private var windowWidth: CGFloat = DesignTokens.Layout.windowWidth
    @State private var dragStartWidth: CGFloat?
    @State private var dividerHovered = false

    private var currentSlackWidth: CGFloat {
        Self.clampSplit(panesWidth * slackRatio, window: panesWidth)
    }

    private var panesWidth: CGFloat {
        windowWidth - barWidth - (sideInspector ? DesignTokens.Layout.inspector + DesignTokens.Space.sm : 0)
            - (slackVisible && !onboarding ? DesignTokens.Layout.dividerHitArea : 0)
    }

    /// Either side can be the big one; each keeps at least 320pt.
    private func clampedSlackWidth(_ w: CGFloat) -> CGFloat {
        Self.clampSplit(w, window: panesWidth)
    }

    static func clampSplit(_ w: CGFloat, window: CGFloat) -> CGFloat {
        min(max(DesignTokens.Layout.minimumPane, w), max(DesignTokens.Layout.minimumPane, window - DesignTokens.Layout.minimumPane))
    }

    private var onboarding: Bool { !onboardingComplete && !onboardingSkipped }
    private var chiefVisible: Bool { onboarding ? onboardingPanel == .team : tab == .chief }
    private var inspectorVisible: Bool { connection.connected && !onboarding && tab == .programs && workload.selection != nil }
    private var sideInspector: Bool { inspectorVisible && windowWidth >= DesignTokens.Layout.inspectorBreakpoint }
    private var compactDetail: Bool { inspectorVisible && !sideInspector }
    private var compactSlack: Bool { !onboarding && showSlack && !inspectorVisible && windowWidth < 972 }
    private var slackVisible: Bool {
        if onboarding { return onboardingPanel == .slack }
        return showSlack && !inspectorVisible && (windowWidth >= 972 || compactSlack)
    }

    var body: some View {
        VStack(spacing: 0) {
            DaemonRecoveryBanner()
            if onboarding {
                HStack {
                    if onboardingPanel != nil { Button("Back to setup") { onboardingPanel = nil } }
                    Spacer()
                    Button("Skip optional setup for now") { onboardingSkipped = true }
                        .disabled(!connection.connected)
                }.padding(.horizontal, DesignTokens.Space.twenty)
            }
            if compactSlack {
                HStack {
                    Button("Back to " + tab.rawValue) { showSlack = false }.buttonStyle(SecondaryButtonStyle())
                    Text("Slack").pulsarText(.title)
                    Spacer()
                }.padding(.horizontal, 16)
            }
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    AgentBar(viewModel: viewModel, sessions: liveSessions)
                    ZStack {
                        RetainedTabStack(selection: onboarding ? .chief : tab, orchestratorVisible: chiefVisible,
                            orchestrator: OrchestratorChatSlot()
                                .environment(\.webPanelVisible, chiefVisible && !compactSlack && !compactDetail),
                            missions: ProgramsBoard(store: store, presentation: workload, waitingRequest: waitingRequest, initialAskID: inboxAskID, showCompleted: inboxShowCompleted)
                                .onAppear { PulsarPerformance.preloadFinished("Missions") },
                            centre: RoutingFlowView(store: store, open: openMission))
                            .opacity(onboarding && !chiefVisible ? 0 : 1)
                            .allowsHitTesting(!onboarding || chiefVisible)
                            .accessibilityHidden(onboarding && !chiefVisible)
                        // Setup overlays the retained tabs instead of replacing them.
                        if onboarding {
                            mainContent
                        }
                    }
                    .frame(minWidth: DesignTokens.Layout.minimumPane, maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: (onboarding && slackVisible) || compactDetail || compactSlack ? 0 : nil)
                    .clipped()
                    if slackVisible && !onboarding && !compactSlack { slackDivider }
                    SlackPanel(model: slack)
                        .overlay(TabFrameProbe(tab: "Slack").allowsHitTesting(false))
                        .environment(\.webPanelVisible, slackVisible)
                        // Keep a usable WebKit viewport even when the outer slot collapses.
                        .frame(width: slackVisible ? (onboarding || compactSlack ? max(0, geometry.size.width - barWidth) : currentSlackWidth) : 0)
                        .opacity(slackVisible ? 1 : 0)
                        .allowsHitTesting(slackVisible)
                        .accessibilityHidden(!slackVisible)
                        .clipped()
                    if let item = workload.selection {
                        WorkloadInspector(item: item, store: store, presentation: workload)
                            .frame(width: sideInspector ? DesignTokens.Layout.inspector : geometry.size.width - barWidth - 16)
                            .padding(.vertical, DesignTokens.Space.sm)
                            .padding(.trailing, DesignTokens.Space.sm)
                            .frame(width: inspectorVisible ? nil : 0)
                            .opacity(inspectorVisible ? 1 : 0)
                            .allowsHitTesting(inspectorVisible)
                            .disabled(!inspectorVisible)
                            .accessibilityHidden(!inspectorVisible)
                            .clipped()
                    }
                }
                .coordinateSpace(name: "commandCentre")
                .onAppear { windowWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in windowWidth = width }
            }
        }
        .background {
            Button("Reload panel") { reloadPanel()
            }.keyboardShortcut("r", modifiers: .command).hidden()
        }
        .sheet(item: $headlessLogs.selected, onDismiss: { headlessLogs.close() }) { row in
            HeadlessSessionLogPane(model: headlessLogs, row: row)
        }
        .background(UnifiedToolbar(title: tab.rawValue,
            // fixedSize: the toolbar host sizes items from their intrinsic width, which collapses
            // for flexible SwiftUI content and clipped the tabs.
            navigation: AnyView(SegmentedNav(selection: $selection.tab, items: [
                (.chief, "Orchestrator", 0), (.programs, "Missions", inbox.unavailable ? -1 : inbox.snapshot.attentionCount(liveSessions.snapshot) + permissions.unrepresentedCount(in: liveSessions.snapshot)), (.commandCentre, "Command Centre", 0)
            ]).fixedSize()), trailing: AnyView(headerControls.fixedSize())))
        .background {
            Group {
                Button("Orchestrator") { tab = .chief }.keyboardShortcut("1", modifiers: [.command, .option])
                Button("Missions") { tab = .programs }.keyboardShortcut("2", modifiers: [.command, .option])
                Button("Command Centre") { tab = .commandCentre }.keyboardShortcut("3", modifiers: [.command, .option])
                Button("Toggle Slack", action: toggleSlack).keyboardShortcut("\\", modifiers: .command)
                Button("Settings") { showsSettings = true }.keyboardShortcut(",", modifiers: .command)
            }.hidden()
        }
        .sheet(isPresented: $showsSettings) {
            CommandCentreSettingsSheet(setup: setup, store: store, slack: slack,
                done: { showsSettings = false },
                openPulsarTeam: { showsSettings = false; tab = .chief },
                openSlack: { showsSettings = false; showSlack = true })
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.navigate)) { notification in
            guard let route = notification.object as? String else { return }
            if let area = Tab(rawValue: route) { tab = area }
            else if route == "Slack" { toggleSlack() }
            else if route == "Settings" { showsSettings = true }
            else if route == "Voice" { Task { await viewModel.saveSettings(muted: !viewModel.isMuted) } }
            else if route == "Reload" { reloadPanel() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.showWaiting)) { _ in
            tab = .programs
            waitingRequest += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("Pulsar.showNeedsYou"))) { _ in
            tab = .programs
            waitingRequest += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.windowOpened)) { _ in
            let route = ProcessInfo.processInfo.environment["PULSAR_CC_TAB"] ?? ""
            if route == "Needs you" { tab = .programs; waitingRequest += 1 }
            else if let selected = Tab(rawValue: route) { tab = selected }
        }
        .onReceive(NotificationCenter.default.publisher(for: SessionLink.showOrchestrator)) { _ in
            tab = .chief
            if !onboardingComplete && !onboardingSkipped { onboardingPanel = .team }
        }
        .onChange(of: useNativeChat) { _, _ in transferFocus() }
        .onChange(of: tab) { _, _ in transferFocus() }
        .onChange(of: slackVisible) { _, visible in
            if visible { PulsarPerformance.beginSwitch("Slack") }
            transferFocus()
        }
        .onChange(of: compactDetail) { _, _ in transferFocus() }
        .environment(viewModel)
        .task(id: true) {
            await inbox.refresh()
            if !initialLandingChosen {
                initialLandingChosen = true
                let route = ProcessInfo.processInfo.environment["PULSAR_CC_TAB"] ?? ""
                tab = route == "Needs you" ? .programs : Tab(rawValue: route) ?? (inbox.snapshot.needsYou.isEmpty ? .chief : .programs)
            }
            let status = await setup.recheck(slack: slack)
            if status.requiredDone { onboardingComplete = true }
            onboardingChecked = true
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            guard !onboardingComplete && !onboardingSkipped else { return }
            Task {
                let status = await setup.recheck(slack: slack)
                if status.requiredDone { onboardingComplete = true }
            }
        }
        .frame(minWidth: DesignTokens.Layout.minimumWindow, minHeight: DesignTokens.Layout.minimumHeight)
        .background(DesignTokens.surface)
        .foregroundStyle(DesignTokens.textPrimary)
        .tint(DesignTokens.accent)
    }

    @ViewBuilder private var mainContent: some View {
        if onboarding {
            if !onboardingChecked {
                SkeletonLayout(text: "Checking setup…")
            } else if onboardingPanel == nil {
                ScrollView {
                    OnboardingView(setup: setup, slack: slack, store: store,
                        openPulsarTeam: { tab = .chief; onboardingPanel = .team },
                        openSlack: { onboardingPanel = .slack })
                        .frame(maxWidth: DesignTokens.Layout.onboardingWidth).frame(maxWidth: .infinity)
                }
            }
        }

    }


    private func openMission(_ node: AgentNode) {
        if inbox.snapshot.waiting(local: node.id, cli: node.cliIds.first) {
            tab = .programs; waitingRequest += 1
        } else { SessionLink.open(node) }
    }

    private var slackDivider: some View {
        let accent = DesignTokens.accent
        return Color.clear
            .frame(width: DesignTokens.Layout.dividerHitArea)
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(dividerHovered || dragStartWidth != nil ? accent : DesignTokens.border)
                        .frame(width: dividerHovered || dragStartWidth != nil ? DesignTokens.Layout.dividerActive : DesignTokens.Layout.border)
                    if dividerHovered || dragStartWidth != nil {
                        Icon(.gripVertical)
                        .foregroundStyle(DesignTokens.surface)
                        .padding(.vertical, DesignTokens.Space.xs).padding(.horizontal, DesignTokens.Space.xxs)
                        .background(accent, in: Capsule())
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                }
                .animation(DesignTokens.Motion.animation(reduceMotion: reduceMotion), value: dividerHovered)
            }
            .contentShape(Rectangle())
            .accessibilityLabel("Slack split width")
            .accessibilityAdjustableAction { direction in
                slackRatio = min(0.75, max(0.25, slackRatio + (direction == .increment ? 0.1 : -0.1)))
            }
            .contextMenu {
                Button("Equal panes") { slackRatio = 0.5 }
                Button("Wider Missions") { slackRatio = 0.33 }
                Button("Wider Slack") { slackRatio = 0.67 }
            }
            .help("Drag to resize Slack, double-click for 50/50")
            .onHover { hovering in
                guard hovering != dividerHovered else { return }
                dividerHovered = hovering
                if hovering { NSCursor.resizeLeftRight.push() }
                else { NSCursor.pop() }
            }
            .onDisappear {
                if dividerHovered { NSCursor.pop(); dividerHovered = false }
            }
            .gesture(DragGesture(minimumDistance: DesignTokens.Layout.selection, coordinateSpace: .named("commandCentre"))
                .onChanged { value in
                    if dragStartWidth == nil { dragStartWidth = currentSlackWidth }
                    let w = clampedSlackWidth(dragStartWidth! - value.translation.width)
                    slackRatio = panesWidth > 0 ? Double(w / panesWidth) : 0.5
                }
                .onEnded { _ in dragStartWidth = nil })
            // Simultaneous so the drag recogniser never swallows the double-click.
            .simultaneousGesture(TapGesture(count: 2).onEnded { slackRatio = 0.5 })
    }

    static let navigate = Notification.Name("Pulsar.navigate")

    private func transferFocus() {
        (ChiefOfStaffWebModel.shared.webView as? PanelWebView)?.setPanelVisible(!useNativeChat && chiefVisible && !compactSlack && !compactDetail)
        (slack.webView as? PanelWebView)?.setPanelVisible(slackVisible)
    }
    /// Reloads the web pane that has focus. ⌘R only acts on a focused pane; the header button
    /// (`fallback`) reloads the visible Orchestrator pane, else Slack, when neither has focus.
    private func reloadPanel(fallback: Bool = false) {
        let responder = NSApp.keyWindow?.firstResponder as? NSView
        let chief = ChiefOfStaffWebModel.shared.webView
        let chiefShown = !useNativeChat && chiefVisible && !compactSlack && chief != nil
        if slackVisible, let responder, responder === slack.webView || responder.isDescendant(of: slack.webView) {
            slack.webView.reload()
        } else if chiefShown, let responder, let chief, responder === chief || responder.isDescendant(of: chief) {
            ChiefOfStaffWebModel.shared.reloadPreservingDraft()
        } else if fallback {
            if chiefShown { ChiefOfStaffWebModel.shared.reloadPreservingDraft() }
            else if slackVisible { slack.webView.reload() }
        }
    }

    private func reloadBothPanels() {
        if !useNativeChat, ChiefOfStaffWebModel.shared.webView != nil { ChiefOfStaffWebModel.shared.reloadPreservingDraft() }
        slack.webView.reload()
    }

    private func toggleSlack() {
        showSlack.toggle()
        AppLedger.panel(surface: "slack", visible: showSlack)
    }

    private var headerControls: some View {
        HStack(spacing: DesignTokens.Space.xs) {
            Button {
                Task { await viewModel.saveSettings(muted: !viewModel.isMuted) }
            } label: {
                HStack(spacing: DesignTokens.Space.xs) {
                    Icon(viewModel.isMuted ? .volumeX : .volume2, size: .medium)
                    Text("Voice")
                }
            }
            .buttonStyle(SecondaryButtonStyle(selected: !viewModel.isMuted))
            .help("Toggle voice").accessibilityLabel("Voice")
            .accessibilityValue(viewModel.isMuted ? "Off" : "On")
            Button(action: toggleSlack) {
                HStack(spacing: DesignTokens.Space.xs) {
                    SlackAppIcon(size: DesignTokens.Layout.inlineIcon)
                    if slack.unread > 0 { Text("\(slack.unread)").pulsarText(.mono) }
                    else if slack.hasUnread { StatusDot(color: DesignTokens.accent) }
                }
            }
            .buttonStyle(SecondaryButtonStyle(selected: showSlack))
            .contextMenu {
                Button("Go to Slack home") { slack.goHome() }
                Button("Equal panes") { slackRatio = 0.5 }
                Button("Wider Missions") { slackRatio = 0.33 }
                Button("Wider Slack") { slackRatio = 0.67 }
            }
            .help("Toggle Slack (⌘\\)")
            .accessibilityLabel("Slack")
            .accessibilityValue(slack.unread > 0 ? "\(slack.unread) unread" : slack.hasUnread ? "Unread messages" : "No unread messages")
            HeaderReloadButton(orchestrator: .shared, slack: slack,
                               reloadFocused: { reloadPanel(fallback: true) }, reloadBoth: reloadBothPanels)
            Button { showsSettings = true } label: { Icon(.settings, size: .medium) }
                .buttonStyle(GhostButtonStyle())
                .help("Settings (⌘,)").accessibilityLabel("Settings")
        }
    }
}

/// Shared by the app sheet and offscreen review captures, including its header and sizing.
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
                Button("Done", action: done).buttonStyle(SecondaryButtonStyle())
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
        .background(droneColor(for: c).opacity(speaking ? DesignTokens.Opacity.droneSpeaking : DesignTokens.Opacity.droneFill), in: Capsule())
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
                if let error = snap.error { Text(error).foregroundStyle(DesignTokens.textSecondary) }
                if let cos = snap.chiefOfStaff {
                    group("Orchestrator") { AgentRow(node: cos) }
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
    let node: AgentNode

    var body: some View {
        Button { SessionLink.open(node) } label: {
            AgentCard(drone: node.agents.first, emphasis: node.state == .running) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.sm) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(SessionTitle.plain(node.title)).pulsarText(.title).lineLimit(1)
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
                        Text(node.detail).pulsarText(.label).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                    }
                    AgentChips(node: node)
                }
            }
            .opacity(node.state == .idle || node.state == .done ? DesignTokens.Opacity.subdued : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open “\(node.title)” in Pulsar")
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

    init(store: AgentMapStore, viewModel: DashboardViewModel) {
        self.store = store
        self.viewModel = viewModel
    }

    /// Realise the hosting tree while ordered out. No activation or first-open dependency.
    func preload() {
        guard window == nil else { return }
        let slackEnabled = UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true
        PulsarPerformance.preloadStarted(slackEnabled: slackEnabled)
        _ = ChiefOfStaffWebModel.shared
        if slackEnabled { slack.preload() }
        window = makeWindow()
        window?.contentView?.layoutSubtreeIfNeeded()
        window?.contentView?.displayIfNeeded()
        PulsarPerformance.logPreloadMemory()
    }

    func show(activate: Bool = true) {
        guard activate else { restoreInBackground(); return }
        if UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true {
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
        savedWindow.save(open: savedWindow.wasOpen, frame: window.frame)
    }
    func windowDidMove(_ notification: Notification) { if window?.isVisible == true { saveWindowState() } }
    func windowDidResize(_ notification: Notification) { if window?.isVisible == true { saveWindowState() } }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: DesignTokens.Layout.windowWidth, height: DesignTokens.Layout.windowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.title = "Orchestrator"
        w.toolbarStyle = .unified
        w.titlebarAppearsTransparent = true
        w.minSize = NSSize(width: DesignTokens.Layout.minimumWindow, height: DesignTokens.Layout.minimumHeight)
        installNavigationMenu()
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("PulsarCommandCentre")
        w.contentView = NSHostingView(rootView: CommandCentreView(
            store: store, slack: slack, setup: setup, viewModel: viewModel))
        if let frame = savedWindow.frame { w.setFrame(frame, display: false) }
        else if !w.setFrameUsingName("PulsarCommandCentre") { w.center() }
        return w
    }

    private func installNavigationMenu() {
        let menu = NSApp.mainMenu ?? NSMenu()
        NSApp.mainMenu = menu
        guard menu.item(withTitle: "View") == nil else { return }
        let item = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "View")
        for (title, key) in [("Orchestrator", "1"), ("Missions", "2"), ("Command Centre", "3"), ("Slack", "\\"), ("Voice", ""), ("Settings", ","), ("Reload", "r")] {
            let command = NSMenuItem(title: title, action: #selector(navigate(_:)), keyEquivalent: key)
            command.keyEquivalentModifierMask = .command
            command.target = self
            submenu.addItem(command)
        }
        item.submenu = submenu
        menu.addItem(item)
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
        if let window { savedWindow.save(open: false, frame: window.frame) }
        window?.orderOut(nil)
        store.windowClosed()
        if UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true {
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
        Button {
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

/// Pulsar ships as a menu-bar agent (LSUIElement) and becomes a regular app, with a Dock
/// icon and a ⌘-Tab entry, whenever its window is open, including a window restored in the
/// background after a relaunch.
enum DockPresence {
    static func policy(windowOpen: Bool) -> NSApplication.ActivationPolicy { windowOpen ? .regular : .accessory }
}
