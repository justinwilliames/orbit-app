import AppKit
import SwiftUI

struct CommandCentreView: View {
    enum Tab: String, CaseIterable { case chief = "Orchestrator", home = "Home", programs = "Workload", map = "Command Centre", setup = "Setup" }

    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var setup: SetupModel
    let viewModel: DashboardViewModel

    // Dev-only screenshot aid (unset in normal use): PULSAR_CC_TAB selects a Tab rawValue
    // when the Command Centre window opens; the selection is never persisted.
    static let showWaiting = Notification.Name("Pulsar.showWaiting")
    static let windowOpened = Notification.Name("Pulsar.commandCentreWindowOpened")
    @State private var tab = Tab(rawValue: ProcessInfo.processInfo.environment["PULSAR_CC_TAB"] ?? "") ?? .chief
    @State private var previousTab: Tab = .programs
    @AppStorage("feature.home") private var homeEnabled = false
    @State private var waitingRequest = 0
    @AppStorage("commandCentre.showSlack") private var showSlack = true
    @AppStorage("onboarding.complete") private var onboardingComplete = false
    @AppStorage("onboarding.skipped") private var onboardingSkipped = false
    @State private var onboardingChecked = false
    @State private var onboardingPanel: OnboardingPanel?

    /// Slack's share of the window (0.5 = 50/50), so the split holds as the window resizes.
    @AppStorage("commandCentre.slackRatio") private var slackRatio = 0.5
    @State private var windowWidth: CGFloat = 1280
    @State private var dragStartWidth: CGFloat?
    @State private var dividerHovered = false

    private var currentSlackWidth: CGFloat {
        clampedSlackWidth(windowWidth * slackRatio)
    }

    /// Either side can be the big one; each keeps at least 320pt.
    private func clampedSlackWidth(_ w: CGFloat) -> CGFloat {
        Self.clampSplit(w, window: windowWidth)
    }

    static func clampSplit(_ w: CGFloat, window: CGFloat) -> CGFloat {
        min(max(320, w), max(320, window - 320))
    }

    private var onboarding: Bool { !onboardingComplete && !onboardingSkipped }
    private var chiefVisible: Bool { onboarding ? onboardingPanel == .team : tab == .chief }
    private var slackVisible: Bool { onboarding ? onboardingPanel == .slack : showSlack }

    var body: some View {
        VStack(spacing: 0) {
            if !onboarding { header }
            SpeakingStrip(viewModel: viewModel)
                .padding(.horizontal, DesignTokens.Space.lg)
                .padding(.bottom, DesignTokens.Space.sm)
            if onboarding {
                HStack {
                    if onboardingPanel != nil { Button("Back to setup") { onboardingPanel = nil } }
                    Spacer()
                    Button("Skip setup for now") { onboardingSkipped = true }
                }.padding(.horizontal, 22)
            }
            Divider()
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    ZStack {
                        ChiefOfStaffPanel(model: .shared)
                            .opacity(chiefVisible ? 1 : 0)
                            .allowsHitTesting(chiefVisible)
                            .accessibilityHidden(!chiefVisible)
                        Group {
                            if onboarding {
                                if !onboardingChecked {
                                    ProgressView("Checking setup…").frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else if onboardingPanel == nil {
                                    ScrollView {
                                        OnboardingView(setup: setup, slack: slack, store: store,
                                            openPulsarTeam: { tab = .chief; onboardingPanel = .team },
                                            openSlack: { onboardingPanel = .slack })
                                            .frame(maxWidth: 760).frame(maxWidth: .infinity)
                                    }
                                }
                            } else {
                                switch tab {
                                case .chief: EmptyView()
                                case .home:
                                    if homeEnabled { HomeView(snapshot: store.snapshot) }
                                case .programs:
                                    if store.loading { SurfaceLoading(message: "Reading workload…") }
                                    else if let error = store.snapshot.error {
                                        SurfaceError(message: error) { store.refresh() }
                                    } else { ProgramsBoard(store: store, waitingRequest: waitingRequest) }
                                case .map: RoutingFlowView()
                                case .setup:
                                    SetupView(model: setup, store: store, slack: slack, openPulsarTeam: { tab = .chief }, openSlack: { showSlack = true })
                                }
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: onboarding && slackVisible ? 0 : nil)
                    .clipped()
                    if slackVisible && !onboarding { slackDivider }
                    SlackPanel(model: slack)
                        .frame(width: slackVisible ? (onboarding ? geometry.size.width : currentSlackWidth) : 0)
                        .opacity(slackVisible ? 1 : 0)
                        .allowsHitTesting(slackVisible)
                        .accessibilityHidden(!slackVisible)
                        .clipped()
                }
                .coordinateSpace(name: "commandCentre")
                .onAppear { windowWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in windowWidth = width }
            }
        }
        .background {
            Button("Reload panel") {
                if slackVisible, let responder = NSApp.keyWindow?.firstResponder as? NSView,
                   responder === slack.webView || responder.isDescendant(of: slack.webView) {
                    slack.webView.reload()
                } else if chiefVisible { ChiefOfStaffWebModel.shared.webView?.reload() }
                else if slackVisible { slack.webView.reload() }
            }.keyboardShortcut("r", modifiers: .command).hidden()
        }
        .onAppear { if tab == .home && !homeEnabled { tab = .chief } }
        .onChange(of: homeEnabled) { _, enabled in
            if !enabled {
                if tab == .home { tab = .chief }
                if previousTab == .home { previousTab = .chief }
            }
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
            else if let selected = Tab(rawValue: route), selected != .home || homeEnabled { tab = selected }
        }
        .onReceive(NotificationCenter.default.publisher(for: SessionLink.showOrchestrator)) { _ in
            tab = .chief
            if !onboardingComplete && !onboardingSkipped { onboardingPanel = .team }
        }
        .environment(viewModel)
        .task {
            let status = await setup.recheck(slack: slack)
            if status.requiredDone { onboardingComplete = true }
            onboardingChecked = true
            while !onboardingComplete && !onboardingSkipped && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                let status = await setup.recheck(slack: slack)
                if status.requiredDone { onboardingComplete = true }
            }
        }
        .frame(minWidth: showSlack ? 640 : 520, minHeight: 520)
        .background(DesignTokens.surface)
        .foregroundStyle(DesignTokens.textPrimary)
        .tint(DesignTokens.accent)
    }

    private var slackDivider: some View {
        let accent = DesignTokens.accent
        return Color.clear
            .frame(width: 10)
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(dividerHovered || dragStartWidth != nil ? accent : DesignTokens.border)
                        .frame(width: dividerHovered || dragStartWidth != nil ? 3 : 1)
                    if dividerHovered || dragStartWidth != nil {
                        Icon(.gripVertical)
                        .foregroundStyle(DesignTokens.surface)
                        .padding(.vertical, 5).padding(.horizontal, DesignTokens.Space.xxs)
                        .background(accent, in: Capsule())
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.12), value: dividerHovered)
            }
            .contentShape(Rectangle())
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
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("commandCentre"))
                .onChanged { value in
                    if dragStartWidth == nil { dragStartWidth = currentSlackWidth }
                    let w = clampedSlackWidth(dragStartWidth! - value.translation.width)
                    slackRatio = windowWidth > 0 ? Double(w / windowWidth) : 0.5
                }
                .onEnded { _ in dragStartWidth = nil })
            // Simultaneous so the drag recogniser never swallows the double-click.
            .simultaneousGesture(TapGesture(count: 2).onEnded { slackRatio = 0.5 })
    }

    // MARK: Header

    private var header: some View {
        let snap = store.snapshot
        let live = snap.allNodes.filter { $0.state != .archived }
        let titleBlock = VStack(alignment: .leading, spacing: DesignTokens.Space.xxs) {
            Text("Command Centre").font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
            Text("\(live.count) sessions · \(live.filter { $0.state == .running }.count) firing · \(snap.stalledCount) stalled")
                .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).monospacedDigit()
                .lineLimit(1).truncationMode(.tail)
        }
        .layoutPriority(1)
        let tabPicker = Picker("", selection: $tab) {
            ForEach(Tab.allCases.filter { $0 != .setup && ($0 != .home || homeEnabled) }, id: \.self) { t in
                Text(t.rawValue).tag(t)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                PulsarMark(size: 30)
                titleBlock
                Spacer(minLength: 12)
                tabPicker.fixedSize()
                Spacer(minLength: 12)
                headerControls(showLabels: true)
            }
            HStack(spacing: 14) {
                PulsarMark(size: 30)
                titleBlock
                Spacer(minLength: 12)
                tabPicker.fixedSize()
                Spacer(minLength: 12)
                headerControls(showLabels: false)
            }
            VStack(spacing: 10) {
                HStack(spacing: 14) {
                    PulsarMark(size: 30)
                    titleBlock
                    Spacer(minLength: 12)
                    headerControls(showLabels: false)
                }
                tabPicker.frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func headerControls(showLabels: Bool) -> some View {
        HStack(spacing: 6) {
            ChromeToggle(isOn: Binding(
                get: { !viewModel.isMuted },
                set: { enabled in Task { await viewModel.saveSettings(muted: !enabled) } }
            ), label: "Voice", showLabel: showLabels)
                .help("Voice: hear the Orchestrator when it speaks.")
            Button { showSlack.toggle(); AppLedger.panel(surface: "slack", visible: showSlack) } label: {
                SlackAppIcon(size: 18)
                    .frame(height: 14)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(showSlack ? DesignTokens.border : DesignTokens.raisedSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(showSlack ? DesignTokens.textTertiary : DesignTokens.border, lineWidth: 1))
                    .overlay(alignment: .topTrailing) {
                        if slack.unread > 0 {
                            Text("\(slack.unread)").font(.system(size: DesignTokens.TypeSize.caption, weight: .bold))
                                .foregroundStyle(DesignTokens.surface)
                                .padding(.horizontal, DesignTokens.Space.xs).padding(.vertical, 1)
                                .background(DesignTokens.textPrimary, in: Capsule())
                        } else if slack.hasUnread {
                            Text("•").font(.system(size: DesignTokens.TypeSize.caption, weight: .bold))
                                .foregroundStyle(DesignTokens.surface)
                                .frame(width: 10, height: 10)
                                .background(DesignTokens.textPrimary, in: Capsule())
                        }
                    }
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button("Go to Slack home") { slack.goHome() }
            }
            .help(showSlack ? "Hide Slack" : "Show Slack")
            .accessibilityLabel(showSlack ? "Hide Slack" : "Show Slack")
            .accessibilityValue(slack.unread > 0 ? "\(slack.unread) unread" : slack.hasUnread ? "Unread messages" : "No unread messages")
            Button {
                if tab == .setup { tab = previousTab }
                else { previousTab = tab; tab = .setup }
            } label: {
                Icon(.settings)
                    .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(tab == .setup ? DesignTokens.surface : DesignTokens.textPrimary)
                    .background(tab == .setup ? DesignTokens.textPrimary : DesignTokens.raisedSurface, in: Capsule())
                    .overlay(alignment: .topTrailing) {
                        if !setup.requiredDone {
                            Circle().fill(DesignTokens.textPrimary).frame(width: 5, height: 5)
                        }
                    }
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .help("Settings")
            .accessibilityLabel("Settings")
        }
    }

}

private struct ChromeToggle: View {
    @Binding var isOn: Bool
    let label: String
    var showLabel = true
    var body: some View {
        Button { isOn.toggle() } label: {
            Group {
                if showLabel { HStack(spacing: DesignTokens.Space.xs) { Icon(isOn ? .volume2 : .volumeX); Text(label) } }
                else { Icon(isOn ? .volume2 : .volumeX) }
            }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .foregroundStyle(isOn ? DesignTokens.surface : DesignTokens.textPrimary)
                .background(isOn ? DesignTokens.textPrimary : DesignTokens.raisedSurface, in: Capsule())
                .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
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
            .padding(DesignTokens.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DesignTokens.raisedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium, style: .continuous)
                    .strokeBorder(drone.map { droneColor(for: $0) }
                                  ?? DesignTokens.border, lineWidth: emphasis ? 2 : 1.5))
    }
}

struct StatePill: View {
    let state: AgentNode.State
    var body: some View {
        HStack(spacing: DesignTokens.Space.xs) {
            Circle().fill(state.color).frame(width: 6, height: 6)
            Text(state.label)
        }
        .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
        .foregroundStyle(DesignTokens.textSecondary)
        .padding(.horizontal, 7).padding(.vertical, DesignTokens.Space.xxs)
        .background(DesignTokens.raisedSurface, in: Capsule())
    }
}

struct DroneFace: View {
    let category: String
    let size: CGFloat
    var body: some View {
        Group {
            if let img = NSImage(named: "\(category)-mouth-0") {
                Image(nsImage: img).resizable().interpolation(.high).scaledToFit()
            } else {
                Circle().fill(droneColor(for: category))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .strokeBorder(droneColor(for: category), lineWidth: max(1, size / 18)))
        .help("\(category.capitalized) · \(droneRole(for: category))")
    }
}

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
            .frame(height: 20)
        }
    }

    private func neutralChip(_ name: String) -> some View {
        Text(name).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, DesignTokens.Space.xxs)
            .background(DesignTokens.raisedSurface, in: Capsule())
            .lineLimit(1).fixedSize()
    }

    private func chip(_ c: String, speaking: Bool) -> some View {
        HStack(spacing: DesignTokens.Space.xs) {
            DroneFace(category: c, size: 16)
            Text(c.capitalized).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            if speaking { Icon(.audioLines) }
        }
        .padding(.leading, DesignTokens.Space.xxs).padding(.trailing, 7).padding(.vertical, DesignTokens.Space.xxs)
        .background(droneColor(for: c).opacity(speaking ? DesignTokens.Opacity.droneSpeaking : DesignTokens.Opacity.droneFill), in: Capsule())
        .overlay(Capsule().strokeBorder(droneColor(for: c).opacity(speaking ? 1 : 0), lineWidth: 1.5))
        .lineLimit(1).fixedSize()
        .help("\(c.capitalized) is working in this session")
    }
}

private struct RunCount: View {
    let node: AgentNode
    var body: some View {
        if node.runCount > 1 {
            Text("×\(node.runCount) runs").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                .lineLimit(1).fixedSize()
        }
    }
}

private func ago(_ ms: Double) -> String {
    let m = max(0, (Date().timeIntervalSince1970 * 1000 - ms) / 60_000)
    if m < 1 { return "now" }
    if m < 60 { return "\(Int(m))m" }
    if m < 60 * 24 { return "\(Int(m / 60))h" }
    return "\(Int(m / 1440))d"
}

private struct EmptyState: View {
    let icon: Icon.Name
    let title: String, detail: String
    var body: some View {
        VStack(spacing: DesignTokens.Space.sm) {
            Icon(icon, size: .large).foregroundStyle(DesignTokens.textTertiary)
            Text(title).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold))
            Text(detail).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 360).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NeedsRow: View {
    let item: NeedsItem
    let source: SessionSource?
    private var kindIcon: Icon.Name {
        switch item.kind {
        case .question: return .circleHelp
        case .reviewReady, .pr: return .clipboardCheck
        case .proposal: return .listTodo
        case .blocked: return .ban
        }
    }

    var body: some View {
        let n = item.session
        AgentCard {
            HStack(alignment: .top, spacing: DesignTokens.Space.md) {
                Icon(kindIcon, size: .medium)
                    .foregroundStyle(item.kind == .blocked ? DesignTokens.danger : DesignTokens.textSecondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(item.kind.rawValue.uppercased())
                            .font(.system(size: DesignTokens.TypeSize.caption, weight: .bold)).tracking(0.6)
                            .foregroundStyle(item.kind == .blocked ? DesignTokens.danger : DesignTokens.textSecondary)
                        Text("·").foregroundStyle(DesignTokens.textTertiary)
                        Text(n.title).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)).lineLimit(1)
                        RunCount(node: n)
                        Spacer(minLength: 4)
                        Text("waiting \(ago(item.since))").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).monospacedDigit()
                    }
                    Text(item.text).font(.system(size: DesignTokens.TypeSize.body)).lineLimit(1).fixedSize(horizontal: false, vertical: true)
                    if let source, let section = source.section, section != n.title {
                        SessionSourceChip(source: source, showsTitle: false)
                    }
                    if !n.detail.isEmpty && n.detail != item.text {
                        Text(n.detail).font(.system(size: DesignTokens.TypeSize.caption)).lineLimit(1)
                    }
                    SessionActions(node: n, ask: item.text, suggestion: n.proposals.first { item.id.hasSuffix(":proposal:" + $0.id) }?.title)
                    AgentChips(node: n)
                }
                VStack(spacing: 6) {
                    if let link = item.link {
                        Button("PR") { NSWorkspace.shared.open(link) }.buttonStyle(.borderless).font(.system(size: DesignTokens.TypeSize.caption))
                    }
                }
            }
        }
    }
}

private struct SessionActions: View {
    let node: AgentNode
    var ask: String? = nil
    var section: String? = nil
    var suggestion: String? = nil
    @ObservedObject private var panel = ChiefOfStaffWebModel.shared

    private func chat() {
        var context = node.context
        context.ask = ask ?? context.ask
        context.section = section ?? context.section
        context.suggestedReply = suggestion ?? context.suggestedReply
        SessionLink.chat(context)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
            if let suggested = suggestion ?? node.proposals.first?.title {
                Text(suggested).font(.system(size: DesignTokens.TypeSize.caption))
                    .foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
            }
            HStack(spacing: DesignTokens.Space.sm) {
                Button { chat() } label: {
                    HStack(spacing: DesignTokens.Space.xs) { Icon(.messagesSquare); Text("Chat") }
                }.buttonStyle(SessionActionButton())
                if !node.proposals.isEmpty { Button("Accept") { chat() }.buttonStyle(SessionActionButton()) }
                if panel.contextSessionId == node.id, let notice = panel.pasteNotice {
                    Text(notice).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                }
                Spacer(minLength: 0)
                Button { SessionLink.openInClaudeApp(node.id) } label: {
                    Icon(.squareArrowOutUpRight).foregroundStyle(DesignTokens.textTertiary)
                }
                .buttonStyle(.plain).help("Open in Claude app").accessibilityLabel("Open in Claude app")
            }
        }
    }
}

struct SessionActionButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: DesignTokens.TypeSize.caption))
            .padding(.horizontal, DesignTokens.Space.sm).padding(.vertical, DesignTokens.Space.xs)
            .background(DesignTokens.raisedSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.small))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.small).strokeBorder(DesignTokens.border))
            .opacity(configuration.isPressed ? DesignTokens.Opacity.pressed : 1)
    }
}

struct InkCapsuleButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
            .foregroundStyle(DesignTokens.surface)
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(DesignTokens.textPrimary.opacity(configuration.isPressed ? DesignTokens.Opacity.pressed : 1), in: Capsule())
    }
}

// MARK: - Programs board

struct ProgramsBoard: View {
    @ObservedObject var store: AgentMapStore
    var waitingRequest = 0
    @State private var expanded = Set<Column>()
    @State private var filter: Filter = .active

    private enum Filter: String, CaseIterable { case active = "Active", tucked = "Tucked away", all = "All" }
    private enum Column: String, CaseIterable {
        case waiting = "Waiting on you", moving = "Moving", stalled = "Stalled", idle = "Idle"
        case done = "Done", quiet = "Gone quiet", tucked = "Tucked away"
        var folded: Bool { self == .done || self == .quiet || self == .tucked }
    }

    private func column(_ node: AgentNode, needsIDs: Set<String>) -> Column {
        if needsIDs.contains(node.id) { return .waiting }
        if store.isTucked(node.id) { return .tucked }
        if (node.state == .done || node.state == .idle),
           Date().timeIntervalSince1970 * 1000 - node.lastActivityAt > TuckAway.quietPeriod { return .quiet }
        switch node.state {
        case .running: return .moving
        case .stalled: return .stalled
        case .done, .archived: return .done
        case .idle: return .idle
        case .waiting: return .idle
        case .blocked: return .stalled
        }
    }

    var body: some View {
        let needs = store.snapshot.needsSessions()
        let needsIDs = Set(needs.map(\.id))
        let nodes = needs + store.snapshot.workloadNodes.filter { !needsIDs.contains($0.id) }
        let tuckedCount = nodes.filter { store.isTucked($0.id) }.count
        let links = CommandCentreConfig.load().0.programLinks
        VStack(alignment: .leading, spacing: 0) {
            Text("Workload").font(.system(size: DesignTokens.TypeSize.title, weight: .semibold))
                .padding(.horizontal, 18).padding(.top, 14)
            Text("Your sessions, grouped")
                .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                .padding(.horizontal, 18).padding(.top, 4)
            if let error = store.tuckError {
                HStack {
                    Text(error).font(.system(size: DesignTokens.TypeSize.caption))
                    Button("Retry") { store.windowOpened() }
                }.padding(.horizontal, 18)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Column.allCases, id: \.self) { col in
                            columnView(col, cards: nodes.filter { column($0, needsIDs: needsIDs) == col }, links: links)
                                .id(col)
                        }
                    }.padding(DesignTokens.Space.lg)
                }
                .onAppear { if waitingRequest > 0 { filter = .active; proxy.scrollTo(Column.waiting, anchor: .leading) } }
                .onChange(of: waitingRequest) { _, _ in filter = .active; proxy.scrollTo(Column.waiting, anchor: .leading) }
            }
            HStack(spacing: 6) {
                ForEach(Filter.allCases, id: \.self) { choice in
                    if choice != .active { Text("·").foregroundStyle(DesignTokens.textTertiary) }
                    Button(choice == .tucked ? "Tucked away (\(tuckedCount))" : choice.rawValue) {
                        filter = choice
                        if choice == .tucked { expanded.insert(.tucked) }
                    }
                        .buttonStyle(.plain)
                        .font(.system(size: DesignTokens.TypeSize.caption, weight: filter == choice ? .bold : .regular))
                        .foregroundStyle(filter == choice ? DesignTokens.textPrimary : DesignTokens.textSecondary)
                }
            }.padding(.horizontal, 18).padding(.bottom, 10)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { _ in store.workloadScrolling(true) }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { _ in store.workloadScrolling(false) }
        .onDisappear { store.workloadScrolling(false) }
    }

    private func columnView(_ col: Column, cards: [AgentNode], links: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if expanded.contains(col) { expanded.remove(col) } else {
                    expanded.insert(col)
                    if (col == .tucked && filter == .active) || (col != .tucked && filter == .tucked) { filter = .all }
                }
            } label: {
                HStack {
                    Text("\(col.rawValue) (\(cards.count))")
                    Spacer()
                    if col.folded { Text(expanded.contains(col) ? "−" : "+") }
                }
                .font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                .monospacedDigit()
            }.buttonStyle(.plain).disabled(!col.folded)
            if !cards.isEmpty && (!col.folded || expanded.contains(col)) && (filter == .all || (filter == .tucked ? col == .tucked : col != .tucked)) {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(cards) { node in
                            VStack(spacing: 10) {
                                if col == .waiting {
                                    ForEach(store.snapshot.needs.filter { $0.session.id == node.id }) { item in
                                        NeedsRow(item: item, source: store.snapshot.source(for: node.id))
                                    }
                                } else {
                                    ProgramCard(section: section(node.id), node: node, state: node.state,
                                                link: links[node.id].flatMap(URL.init(string:)))
                                    ForEach(store.snapshot.quietNeeds.filter { $0.session.id == node.id }) { item in
                                        NeedsRow(item: item, source: store.snapshot.source(for: node.id))
                                    }
                                }
                            }.contextMenu { cardMenu(node) }
                        }
                    }
                }
            }
        }.frame(width: cards.isEmpty ? 120 : 260, alignment: .topLeading)
    }

    private func section(_ id: String) -> String {
        func contains(_ node: AgentNode) -> Bool {
            node.id == id || node.olderRuns.contains { $0.id == id } || node.children.contains(where: contains)
        }
        return store.snapshot.sections.first { $0.roots.contains(where: contains) }?.name ?? "Session"
    }

    @ViewBuilder
    private func cardMenu(_ node: AgentNode) -> some View {
        if store.isTucked(node.id) {
            Button("Bring back") { store.bringBack(node.id) }
        } else {
            Button("Tuck away") { store.tuck(node.id) }
                .disabled(!store.snapshot.tuckSessions.contains { $0.id == node.id && TuckAway.canTuck($0, record: store.cleared[node.id]) })
        }
        Toggle("Keep", isOn: Binding(
            get: { store.cleared[node.id]?.keep == true },
            set: { _ in store.keep(node.id) }))
    }

}

private struct ProgramCard: View {
    let section: String
    let node: AgentNode
    let state: AgentNode.State
    let link: URL?
    var body: some View {
        AgentCard(drone: node.agents.first) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(section.uppercased()).font(.system(size: DesignTokens.TypeSize.caption, weight: .bold)).tracking(0.6).foregroundStyle(DesignTokens.textSecondary)
                    Spacer()
                    StatePill(state: state)
                }
                HStack {
                    Text(node.title).font(.system(size: DesignTokens.TypeSize.body, weight: .semibold)).lineLimit(2)
                    RunCount(node: node)
                }
                if !node.detail.isEmpty {
                    Text(node.detail).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                }
                SessionActions(node: node, section: section)
                AgentChips(node: node)
                HStack(spacing: DesignTokens.Space.sm) {
                    Text(ago(node.lastActivityAt) == "now" ? "just now" : "\(ago(node.lastActivityAt)) ago").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textTertiary)
                    if !node.children.isEmpty {
                        Text("\(node.children.count) sub-session\(node.children.count == 1 ? "" : "s")")
                            .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textTertiary)
                    }
                    Spacer()
                    ForEach(node.prs.filter { $0.state == "OPEN" }, id: \.number) { pr in
                        Button("#\(pr.number)") { if let u = pr.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(u) } }
                            .buttonStyle(.borderless).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold))
                    }
                    if let link {
                        Button("Tracker") { NSWorkspace.shared.open(link) }
                            .buttonStyle(.borderless).font(.system(size: DesignTokens.TypeSize.caption))
                    }
                }
            }
        }
    }
}

// MARK: - Map

struct AgentMapList: View {
    @ObservedObject var store: AgentMapStore

    var body: some View {
        let snap = store.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Legend()
                if let error = snap.error { Text(error).foregroundStyle(DesignTokens.textSecondary) }
                if let cos = snap.chiefOfStaff {
                    group("Orchestrator") { AgentRow(node: cos) }
                }
                ForEach(snap.sections) { section in
                    group(section.name) {
                        if section.roots.isEmpty {
                            Text("No sessions").font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textTertiary)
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
            Text(title).font(.system(size: DesignTokens.TypeSize.caption, weight: .semibold)).foregroundStyle(DesignTokens.textSecondary)
            content()
        }
    }
}

private struct Legend: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach([AgentNode.State.running, .idle, .stalled, .waiting, .blocked, .done], id: \.self) { s in
                HStack(spacing: 5) {
                    Circle().fill(s.color).frame(width: 7, height: 7)
                    Text(s.label).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        }
    }
}

private struct AgentTree: View {
    let node: AgentNode
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AgentRow(node: node)
            if !node.children.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(node.children) { AgentTree(node: $0) }
                }
                .padding(.leading, 18)
            }
        }
    }
}

struct AgentRow: View {
    let node: AgentNode

    var body: some View {
        Button { SessionLink.open(node) } label: {
            AgentCard(drone: node.agents.first, emphasis: node.state == .running) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: DesignTokens.Space.sm) {
                        Text(node.title).font(.system(size: DesignTokens.TypeSize.body, weight: node.depth == 0 ? .semibold : .regular)).lineLimit(1)
                        RunCount(node: node)
                        if let r = node.region {
                            Text(r).font(.system(size: DesignTokens.TypeSize.caption, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(DesignTokens.raisedSurface, in: Capsule())
                        }
                        Spacer(minLength: 6)
                        if node.openPRs > 0 {
                            HStack(spacing: DesignTokens.Space.xs) { Icon(.gitPullRequest); Text("\(node.openPRs)") }
                                .font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary)
                        }
                        StatePill(state: node.state)
                    }
                    if !node.detail.isEmpty {
                        Text(node.detail).font(.system(size: DesignTokens.TypeSize.caption)).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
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
final class CommandCentreWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    var onSurfaceChanged: (() -> Void)?
    var speechSurface: SpeechSurface {
        SpeechSurface.current(windowIsKey: window?.isKeyWindow == true,
                              appIsActive: NSApp.isActive,
                              windowVisible: window?.isVisible == true && window?.isMiniaturized == false)
    }
    private let store: AgentMapStore
    private let viewModel: DashboardViewModel
    private let slack = SlackWebModel.shared
    private let setup = SetupModel()

    init(store: AgentMapStore, viewModel: DashboardViewModel) {
        self.store = store
        self.viewModel = viewModel
    }

    func show(activate: Bool = true) {
        if UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true {
            AppLedger.panel(surface: "slack", visible: true)
        }
        let window = self.window ?? makeWindow()
        self.window = window
        // A menu-bar (accessory) app can't own a full-screen window or appear in
        // the Dock / ⌘-Tab, so become a regular app while the window is open.
        NSApp.setActivationPolicy(.regular)
        store.windowOpened()
        Task { await setup.recheck(slack: slack) }
        window.orderFrontRegardless()
        NotificationCenter.default.post(name: CommandCentreView.windowOpened, object: nil)
        guard activate else { return }
        // The policy change only takes effect on the next run-loop pass; activating
        // in the same pass leaves the window behind whatever app was frontmost
        // (seen with the menu-bar button). So bring it forward on the next tick,
        // and once more shortly after in case the first pass was still too early.
        DispatchQueue.main.async {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if !window.isKeyWindow {
                    NSApp.activate()
                    window.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        w.title = "Pulsar Command Centre"
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("PulsarCommandCentre")
        w.contentView = NSHostingView(rootView: CommandCentreView(
            store: store, slack: slack, setup: setup, viewModel: viewModel))
        if !w.setFrameUsingName("PulsarCommandCentre") { w.center() }
        return w
    }

    func windowDidBecomeKey(_ notification: Notification) { onSurfaceChanged?() }
    func windowDidResignKey(_ notification: Notification) { onSurfaceChanged?() }
    func windowDidMiniaturize(_ notification: Notification) { onSurfaceChanged?() }
    func windowDidDeminiaturize(_ notification: Notification) { onSurfaceChanged?() }

    func windowWillClose(_ notification: Notification) {
        window?.orderOut(nil)
        onSurfaceChanged?()
        store.windowClosed()
        if UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true {
            AppLedger.panel(surface: "slack", visible: false)
        }
        // Back to a menu-bar-only app once the window is gone. The store keeps
        // polling: the menu-bar count and spoken updates don't need the window.
        NSApp.setActivationPolicy(.accessory)
    }
}
