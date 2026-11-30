import AppKit
import SwiftUI

/// The Command Centre window. Black-and-white chrome; the only colour comes from
/// the drones, so a card's border says which named agent it belongs to.
///
/// Three views over the same live data — Needs you (default), Workload, Map —
/// with Slack docked as a phone-width panel on the right.
struct CommandCentreView: View {
    enum Tab: String, CaseIterable { case chief = "Orchestrator", needs = "Needs you", programs = "Workload", map = "Command Centre", setup = "Setup" }

    @ObservedObject var store: AgentMapStore
    @ObservedObject var slack: SlackWebModel
    @ObservedObject var setup: SetupModel
    let viewModel: DashboardViewModel

    @State private var tab: Tab = .needs
    @State private var previousTab: Tab = .needs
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

    var body: some View {
        Group {
            if !onboardingChecked && !onboardingComplete && !onboardingSkipped {
                VStack {
                    HStack {
                        Spacer()
                        Button("Skip setup for now") { onboardingSkipped = true }
                    }
                    ProgressView("Checking setup…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }.padding(22)
            } else if !onboardingComplete && !onboardingSkipped {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        if onboardingPanel != nil { Button("Back to setup") { onboardingPanel = nil } }
                        Spacer()
                        Button("Skip setup for now") { onboardingSkipped = true }
                    }
                    if onboardingPanel == .team {
                        if setup.message == "Paste into the Orchestrator and send" {
                            Text("Paste into the Orchestrator and send").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        ChiefOfStaffPanel(model: .shared)
                    } else if onboardingPanel == .slack {
                        SlackPanel(model: slack)
                    } else {
                        ScrollView {
                            OnboardingView(setup: setup, slack: slack, store: store,
                                openPulsarTeam: { tab = .chief; onboardingPanel = .team },
                                openSlack: { onboardingPanel = .slack })
                                .frame(maxWidth: 760).frame(maxWidth: .infinity)
                        }
                    }
                }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    header
                    Divider()
                    GeometryReader { geometry in
                        HStack(spacing: 0) {
                            Group {
                                switch tab {
                                case .chief:
                                    VStack(spacing: 8) {
                                        if setup.message == "Paste into the Orchestrator and send" {
                                            Text("Paste into the Orchestrator and send").font(.system(size: 12)).foregroundStyle(.secondary)
                                        }
                                        ChiefOfStaffPanel(model: .shared)
                                    }
                                case .needs: NeedsYouView(store: store)
                                case .programs: ProgramsBoard(store: store)
                                case .map: RoutingFlowView()
                                case .setup:
                                    SetupView(model: setup, store: store, slack: slack, openPulsarTeam: { tab = .chief }, openSlack: { showSlack = true })
                                }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            if showSlack {
                                slackDivider
                                SlackPanel(model: slack).frame(width: currentSlackWidth)
                            }
                        }
                        .coordinateSpace(name: "commandCentre")
                        .onAppear { windowWidth = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, width in windowWidth = width }
                    }
                }
            }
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
        .background(Color.paper)
        .tint(.primary)
    }

    private var slackDivider: some View {
        let accent = Color(nsColor: .controlAccentColor)
        return Color.clear
            .frame(width: 10)
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(dividerHovered || dragStartWidth != nil ? accent : Color.primary.opacity(0.2))
                        .frame(width: dividerHovered || dragStartWidth != nil ? 3 : 1)
                    if dividerHovered || dragStartWidth != nil {
                        // Grip: three dots centred on the bar.
                        VStack(spacing: 3) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle().fill(Color.paper).frame(width: 3, height: 3)
                            }
                        }
                        .padding(.vertical, 5).padding(.horizontal, 2)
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
        let titleBlock = VStack(alignment: .leading, spacing: 2) {
            Text("Command Centre").font(.system(size: 15, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
            Text("\(live.count) sessions · \(live.filter { $0.state == .running }.count) firing · \(snap.stalledCount) stalled")
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                .lineLimit(1).truncationMode(.tail)
        }
        .layoutPriority(1)
        let tabPicker = Picker("", selection: $tab) {
            ForEach(Tab.allCases.filter { $0 != .setup }, id: \.self) { t in
                Text(t == .needs && snap.needsSessionCount > 0 ? "\(t.rawValue)  \(snap.needsSessionCount)"
                     : t.rawValue).tag(t)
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
            ), icon: "waveform", label: "Voice", showLabel: showLabels)
                .help("Voice: hear the Orchestrator when it speaks.")
            Button { showSlack.toggle(); AppLedger.panel(surface: "slack", visible: showSlack) } label: {
                SlackAppIcon(size: 18)
                    .frame(height: 14)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.primary.opacity(showSlack ? 0.18 : 0.07), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(showSlack ? 1 : 0), lineWidth: 1))
                    .overlay(alignment: .topTrailing) {
                        if slack.unread > 0 {
                            Text("\(slack.unread)").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.paper)
                                .padding(.horizontal, 4).padding(.vertical, 1)
                                .background(Color.ink, in: Capsule())
                        } else if slack.hasUnread {
                            Text("•").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.paper)
                                .frame(width: 10, height: 10)
                                .background(Color.ink, in: Capsule())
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
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .foregroundStyle(tab == .setup ? Color.paper : Color.primary)
                    .background(tab == .setup ? Color.ink : Color.primary.opacity(0.07), in: Capsule())
                    .overlay(alignment: .topTrailing) {
                        if !setup.requiredDone {
                            Circle().fill(Color.primary).frame(width: 5, height: 5)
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
    let icon: String
    let label: String
    var showLabel = true
    var body: some View {
        Button { isOn.toggle() } label: {
            Group {
                if showLabel { Label(label, systemImage: icon) }
                else { Image(systemName: icon) }
            }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .foregroundStyle(isOn ? Color.paper : Color.primary)
                .background(isOn ? Color.ink : Color.primary.opacity(0.07), in: Capsule())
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
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(drone.map { droneColor(for: $0).opacity(emphasis ? 1 : 0.85) }
                                  ?? Color.primary.opacity(0.12), lineWidth: emphasis ? 2 : 1.5))
    }
}

struct StatePill: View {
    let state: AgentNode.State
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(state.color).frame(width: 6, height: 6)
            Text(state.label)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Color.primary.opacity(0.06), in: Capsule())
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
                HStack(spacing: 4) {
                    if node.hasClaude { neutralChip("Claude") }
                    ForEach(node.agents, id: \.self) { chip($0, speaking: speaking == $0) }
                    if node.hasCodex { neutralChip("Codex") }
                }
            }
            .frame(height: 20)
        }
    }

    private func neutralChip(_ name: String) -> some View {
        Text(name).font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .lineLimit(1).fixedSize()
    }

    private func chip(_ c: String, speaking: Bool) -> some View {
        HStack(spacing: 4) {
            DroneFace(category: c, size: 16)
            Text(c.capitalized).font(.system(size: 10.5, weight: .semibold))
            if speaking { Image(systemName: "waveform").font(.system(size: 9, weight: .bold)).symbolEffect(.variableColor.iterative) }
        }
        .padding(.leading, 2).padding(.trailing, 7).padding(.vertical, 2)
        .background(droneColor(for: c).opacity(speaking ? 0.28 : 0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(droneColor(for: c).opacity(speaking ? 1 : 0), lineWidth: 1.5))
        .lineLimit(1).fixedSize()
        .help("\(c.capitalized) is working in this session")
    }
}

private struct RunCount: View {
    let node: AgentNode
    var body: some View {
        if node.runCount > 1 {
            Text("×\(node.runCount) runs").font(.system(size: 11)).foregroundStyle(.secondary)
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
    let icon: String, title: String, detail: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 28)).foregroundStyle(.tertiary)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 360).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Needs you

struct NeedsYouView: View {
    @ObservedObject var store: AgentMapStore
    @State private var quietExpanded = false
    var body: some View {
        let items = store.snapshot.needs
        let quietItems = store.snapshot.quietNeeds
        if store.loading {
            ProgressView("Reading Claude sessions…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty && quietItems.isEmpty {
            EmptyState(icon: "checkmark.circle", title: "Nothing needs you",
                       detail: "Questions, blocks, proposals and PRs from any session show up here.")
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(items) { item in NeedsRow(item: item) }
                    if !quietItems.isEmpty {
                        DisclosureGroup("Gone quiet (\(Set(quietItems.map { $0.session.id }).count))", isExpanded: $quietExpanded) {
                            LazyVStack(spacing: 10) {
                                ForEach(quietItems) { item in NeedsRow(item: item) }
                            }
                            .padding(.top, 10)
                        }
                    }
                }
                .padding(18)
            }
        }
    }
}

private struct NeedsRow: View {
    let item: NeedsItem
    var body: some View {
        let n = item.session
        AgentCard(drone: n.agents.first, emphasis: item.kind == .blocked) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(item.kind.rawValue.uppercased())
                            .font(.system(size: 9.5, weight: .bold)).tracking(0.6)
                            .foregroundStyle(item.kind == .blocked ? Color.red : .secondary)
                        Text("·").foregroundStyle(.tertiary)
                        Text(n.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        RunCount(node: n)
                        Spacer(minLength: 4)
                        Text("waiting \(ago(item.since))").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Text(item.text).font(.system(size: 13)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    AgentChips(node: n)
                }
                VStack(spacing: 6) {
                    Button("Open") { SessionLink.openHostSession(n.id) }
                        .buttonStyle(InkCapsuleButton())
                    if let link = item.link {
                        Button("PR") { NSWorkspace.shared.open(link) }.buttonStyle(.borderless).font(.system(size: 11))
                    }
                }
            }
        }
    }
}

struct InkCapsuleButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.paper)
            .padding(.horizontal, 14).padding(.vertical, 5)
            .background(Color.ink.opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
    }
}

// MARK: - Programs board

/// One card per non-archived session, in columns or stacked sections by state.
/// Read-only; links out to the user's own tracker when they've configured one.
struct ProgramsBoard: View {
    @ObservedObject var store: AgentMapStore

    private enum Column: String, CaseIterable {
        case waiting = "Waiting on you", moving = "Moving", stalled = "Stalled", idle = "Idle", done = "Done"
        static func of(_ s: AgentNode.State) -> Column {
            switch s {
            case .running: return .moving
            case .stalled: return .stalled
            case .waiting, .blocked: return .waiting
            case .done, .archived: return .done
            case .idle: return .idle
            }
        }
    }

    var body: some View {
        let snap = store.snapshot
        let needsIds = Set(snap.needs.map { $0.session.id })
        var programs: [(String, AgentNode)] {
            var result: [(String, AgentNode)] = []
            func walk(_ n: AgentNode, section: String) {
                if n.state != .archived { result.append((section, n)) }
                n.children.forEach { walk($0, section: section) }
            }
            if let chief = snap.chiefOfStaff { walk(chief, section: "Orchestrator") }
            snap.sections.forEach { section in section.roots.forEach { walk($0, section: section.name) } }
            return result
        }
        let groups = Column.allCases.map { col in
            (col, programs.filter { needsIds.contains($0.1.id) ? col == .waiting : Column.of($0.1.state) == col })
        }
        let counts = groups.map { $0.1.count }
        // Same number as the Needs you badge: waiting = sessions with an active ask; the rest of the column went quiet.
        let activeWaiting = groups[0].1.filter { needsIds.contains($0.1.id) }.count
        let quietWaiting = counts[0] - activeWaiting
        let summary = "\(programs.count) sessions · \(activeWaiting) waiting · \(quietWaiting) quiet · \(counts[1]) moving · \(counts[2]) stalled · \(counts[3]) idle · \(counts[4]) done"
        let links = CommandCentreConfig.load().0.programLinks
        VStack(alignment: .leading, spacing: 0) {
            GeometryReader { geo in
                if geo.size.width >= 36 + 220 * 5 + 14 * 4 {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(groups, id: \.0) { col, cards in
                            VStack(alignment: .leading, spacing: 10) {
                                sectionHeader(col, count: col == .waiting ? activeWaiting : cards.count, quiet: col == .waiting ? quietWaiting : 0)
                                ScrollView {
                                    LazyVStack(spacing: 10) {
                                        ForEach(cards, id: \.1.id) { pair in
                                            ProgramCard(section: pair.0, node: pair.1, state: pair.1.state,
                                                        link: links[pair.1.id].flatMap(URL.init(string:)))
                                        }
                                    }
                                }
                            }
                            .frame(width: columnWidth(geo.size.width), alignment: .topLeading)
                        }
                    }
                    .padding(18)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            ForEach(groups, id: \.0) { col, cards in
                                VStack(alignment: .leading, spacing: 10) {
                                    sectionHeader(col, count: col == .waiting ? activeWaiting : cards.count, quiet: col == .waiting ? quietWaiting : 0)
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240))], spacing: 10) {
                                        ForEach(cards, id: \.1.id) { pair in
                                            ProgramCard(section: pair.0, node: pair.1, state: pair.1.state,
                                                        link: links[pair.1.id].flatMap(URL.init(string:)))
                                        }
                                    }
                                }
                            }
                        }
                        .padding(18)
                    }
                }
            }
            Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.bottom, 10)
        }
    }

    private func sectionHeader(_ column: Column, count: Int, quiet: Int = 0) -> some View {
        Text("\(column.rawValue) \(count)" + (quiet > 0 ? " · \(quiet) quiet" : "")).font(.system(size: 12, weight: .semibold))
            .monospacedDigit().padding(.horizontal, 4)
    }

    /// Keep the existing column widths when all five fit.
    private func columnWidth(_ total: CGFloat) -> CGFloat {
        let n = CGFloat(Column.allCases.count)
        return max(220, (total - 36 - 14 * (n - 1)) / n)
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
                    Text(section.uppercased()).font(.system(size: 9.5, weight: .bold)).tracking(0.6).foregroundStyle(.secondary)
                    Spacer()
                    StatePill(state: state)
                }
                Button { SessionLink.openHostSession(node.id) } label: {
                    HStack {
                        Text(node.title).font(.system(size: 13, weight: .semibold)).multilineTextAlignment(.leading)
                        RunCount(node: node)
                    }
                }.buttonStyle(.plain)
                if !node.detail.isEmpty {
                    Text(node.detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(3)
                }
                AgentChips(node: node)
                HStack(spacing: 8) {
                    Text(ago(node.lastActivityAt) == "now" ? "just now" : "\(ago(node.lastActivityAt)) ago").font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    if !node.children.isEmpty {
                        Text("\(node.children.count) sub-session\(node.children.count == 1 ? "" : "s")")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    ForEach(node.prs.filter { $0.state == "OPEN" }, id: \.number) { pr in
                        Button("#\(pr.number)") { if let u = pr.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(u) } }
                            .buttonStyle(.borderless).font(.system(size: 10.5, weight: .semibold))
                    }
                    if let link {
                        Button { NSWorkspace.shared.open(link) } label: { Image(systemName: "arrow.up.right.square") }
                            .buttonStyle(.borderless).help("Open in your tracker")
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
                if let error = snap.error { Text(error).foregroundStyle(.secondary) }
                if let cos = snap.chiefOfStaff {
                    group("Orchestrator") { AgentRow(node: cos) }
                }
                ForEach(snap.sections) { section in
                    group(section.name) {
                        if section.roots.isEmpty {
                            Text("No sessions").font(.system(size: 12)).foregroundStyle(.tertiary)
                        }
                        ForEach(section.roots) { AgentTree(node: $0) }
                    }
                }
            }
            .padding(18)
        }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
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
                    Text(s.label).font(.system(size: 11)).foregroundStyle(.secondary)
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
        Button { SessionLink.openHostSession(node.id) } label: {
            AgentCard(drone: node.agents.first, emphasis: node.state == .running) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(node.title).font(.system(size: 13, weight: node.depth == 0 ? .semibold : .regular)).lineLimit(1)
                        RunCount(node: node)
                        if let r = node.region {
                            Text(r).font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        Spacer(minLength: 6)
                        if node.openPRs > 0 {
                            Label("\(node.openPRs)", systemImage: "arrow.triangle.pull")
                                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        StatePill(state: node.state)
                    }
                    if !node.detail.isEmpty {
                        Text(node.detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                    }
                    AgentChips(node: node)
                }
            }
            .opacity(node.state == .idle || node.state == .done ? 0.82 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open “\(node.title)” in Claude")
    }
}

// MARK: - Window

@MainActor
final class CommandCentreWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let store: AgentMapStore
    private let viewModel: DashboardViewModel
    private let slack = SlackWebModel()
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
        store.refresh()
        ChiefOfStaffWebModel.shared.refreshSeat()
        Task { await setup.recheck(slack: slack) }
        window.orderFrontRegardless()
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

    func windowWillClose(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: "commandCentre.showSlack") as? Bool ?? true {
            AppLedger.panel(surface: "slack", visible: false)
        }
        // Back to a menu-bar-only app once the window is gone. The store keeps
        // polling: the menu-bar count and spoken updates don't need the window.
        NSApp.setActivationPolicy(.accessory)
    }
}
