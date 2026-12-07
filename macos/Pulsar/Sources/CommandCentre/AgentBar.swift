import SwiftUI

enum AgentBarStatus {
    static func label(activeCount: Int, speakingDrone: String?) -> String {
        if let speakingDrone { return speakingDrone }
        return activeCount == 0 ? "Quiet" : plural(activeCount, "active", "active")
    }
}

/// A permanent part of the window layout. Speaker identity always belongs to the line.
struct AgentBar: View {
    let viewModel: DashboardViewModel
    @WindowObservedObject var sessions: LiveSessionStore
    var embedded = false
    @Environment(\.webPanelVisible) private var moduleVisible
    @ObservedObject var workLog: WorkLogStore = .shared
    @AppStorage(StallRecovery.setting) private var recoveryEnabled = false
    @ObservedObject private var recovery = StallRecoveryService.shared
    @ObservedObject private var talk = VoiceChatService.shared.talk
    @ObservedObject var meeting = MeetingAutoMute.shared
    @ObservedObject private var connection = ClaudeConnection.shared
    @AppStorage("agentBar.expanded") private var expanded = true
    @AppStorage("agentBar.width") private var width = 300.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowVisible = false
    @State private var dragWidth: Double?
    @State private var followingTranscript = true
    @State private var stoppingID: String?
    @State private var stopBusy = false
    @State private var stopError: String?
    @State private var collapsedSessions = Set<String>()

    static func resolvedCategory(_ category: String?) -> String { DroneRegistry.resolvedCategory(category) }
    static func speakerCategory(isSpeaking: Bool, agent: String?, last: String = "pulsar") -> String {
        guard isSpeaking else { return resolvedCategory(last) }
        let raw = agent?.isEmpty == false ? agent! : "pulsar"
        if SeatMarkIdentity(category: raw) == .commandCentre { return "command-centre" }
        return resolvedCategory(raw)
    }
    static func clampedWidth(_ width: Double) -> Double { min(420, max(260, width)) }
    private var category: String {
        Self.speakerCategory(isSpeaking: viewModel.playback.speechAnimationActive, agent: viewModel.playback.currentAgentCategory, last: viewModel.playback.stage.category)
    }
    private var color: Color { droneColor(for: category) }
    private var speakerName: String { category == "command-centre" ? "Command Centre" : DroneRegistry.speaker(for: category).name }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    if embedded || expanded { Text("Agents").font(.headline); LiveCapsule(count: sessions.snapshot.sessionCount, agents: sessions.snapshot.agentCount); Spacer() }
                    if !embedded {
                    EventButton(id: "AgentBar.expanded_toggle", surface: "cast") { expanded.toggle() } label: { Image(systemName: "sidebar.left") }
                        .buttonStyle(GhostButtonStyle())
                        .help("Toggle agent bar (⌘⇧A)")
                        .accessibilityLabel(expanded ? "Collapse agent bar" : "Expand agent bar")
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                    }
                }.padding(expanded ? 12 : 8)
                if embedded || expanded {
                    // Nothing here while nobody speaks: the transcript has the room.
                    head.fixedSize(horizontal: false, vertical: true)
                    LaunchFYINotices()
                    transcript
                    Divider()
                    if connection.connected { liveRows }
                    else { Label("Claude Code disconnected", systemImage: "exclamationmark.circle")
                        .font(.caption).padding(12) }
                } else {
                    rail
                }
            }
            .frame(width: embedded ? nil : expanded ? Self.clampedWidth(width) : 44)
            .frame(maxWidth: embedded ? .infinity : nil)
            .background(SidebarMaterial())
            if expanded && !embedded {
                Rectangle().fill(DesignTokens.border).frame(width: 4)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture().onChanged { drag in
                        if dragWidth == nil { dragWidth = Self.clampedWidth(width) }
                        width = Self.clampedWidth((dragWidth ?? width) + drag.translation.width)
                    }.onEnded { _ in dragWidth = nil })
                    .accessibilityLabel("Agent bar width")
                    .accessibilityAdjustableAction { direction in
                        width = Self.clampedWidth(width + (direction == .increment ? 20 : -20))
                    }
            }
        }
        .frame(maxHeight: .infinity)
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(FlowWindowVisibility { windowVisible = $0 })
        .onAppear { workLog.start() }
        .animation(reduceMotion || !windowVisible ? nil : .easeInOut(duration: 0.2), value: expanded)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if expanded || embedded { Task { await viewModel.playback.loadSpokenHistory() } }
        }
    }

    private var head: some View {
        VStack(spacing: 0) {
            CastStageView(viewModel: viewModel, active: windowVisible && moduleVisible)
            if talk.isListening { Label("Listening", systemImage: "mic.fill").font(.caption) }
            if meeting.isMuted { Text("Muted · in a meeting").font(.caption) }
            if let notice = talk.notice { Text(notice).font(.caption2).foregroundStyle(DesignTokens.textSecondary).textSelection(.enabled) }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            OverlayScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Color.clear.frame(height: 1).id("newest")
                    if viewModel.playback.recentLines.isEmpty {
                        Text("No spoken lines yet").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                    }
                    ForEach(Array(viewModel.playback.recentLines.enumerated()), id: \.element.id) { index, line in
                        // Newest first: each day's heading sits above that day's lines, today's included.
                        if index == 0 ? line.timestamp != .distantPast : SpokenHistory.startsDay(line.timestamp, after: viewModel.playback.recentLines[index - 1].timestamp) {
                            HStack {
                                Rectangle().frame(height: 1)
                                Text(SpokenHistory.dayLabel(line.timestamp)).font(.caption2)
                                Rectangle().frame(height: 1)
                            }.foregroundStyle(DesignTokens.textSecondary)
                        }
                        HStack(alignment: .top, spacing: 8) {
                            AgentBarPortrait(viewModel: viewModel, category: line.category, visible: windowVisible && moduleVisible && line.id == viewModel.playback.currentId, size: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    // The speaker first; the session it spoke for after it.
                                    Text(DroneRegistry.speaker(for: line.category).name)
                                        .font(.caption.bold()).foregroundStyle(droneColor(for: line.category))
                                    if let session = sessions.title(sessionRef: line.sessionRef, fallback: line.sessionTitle),
                                       session.caseInsensitiveCompare(DroneRegistry.speaker(for: line.category).name) != .orderedSame {
                                        Text(session).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                                    }
                                    MinuteTimelineText(active: windowVisible && moduleVisible) { SpokenHistory.timeLabel(line.timestamp, now: $0) }
                                        .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                                }
                                if let status = line.status { Text(UserFacingText.line(status)).font(.caption2).foregroundStyle(DesignTokens.textSecondary) }
                                Text(viewModel.playback.speechAnimationActive && line.id == viewModel.playback.currentId
                                     ? viewModel.playback.revealedText : line.text)
                                    .font(.system(size: 13)).textSelection(.enabled)
                            }
                        }.id(line.id)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }.padding(12)
            }
            .background(TranscriptScrollObserver { followingTranscript = false })
            .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { _ in followingTranscript = false })
            .onChange(of: viewModel.playback.recentLines.first?.id) { _, _ in
                if followingTranscript { withAnimation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("newest", anchor: .top) } }
            }
            .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2), value: viewModel.playback.recentLines.first?.id)
            .onAppear { followingTranscript = true; proxy.scrollTo("newest", anchor: .top) }
            .task { await viewModel.playback.loadSpokenHistory() }
        }.frame(minHeight: 80, maxHeight: .infinity)
    }

    private var waits: UserWaits { UserWaits(log: workLog.log, sessions: sessions.snapshot.sessions) }
    private var liveRows: some View {
        let waits = waits
        return VStack(alignment: .leading, spacing: 8) {
            Text(sessions.snapshot.countLabel).font(.caption.bold()).foregroundStyle(DesignTokens.textSecondary)
                .padding(.horizontal, 12)
            Text(sessions.freshnessLabel).font(.caption2).foregroundStyle(DesignTokens.textSecondary).padding(.horizontal, 12)
            if let error = sessions.readerError {
                LiveReaderBanner(error: error, freshness: sessions.freshnessLabel) { sessions.retry() }
            }
            if let stopError { Text(stopError).font(.caption).padding(.horizontal, 12) }
            OverlayScrollView {
                // Lazy, so only on-screen rows are built however many sessions are live.
                LazyVStack(alignment: .leading, spacing: 8) {
                    if sessions.snapshot.live.isEmpty { Text("No sessions running").font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                    ForEach(sessions.snapshot.rows(collapsed: collapsedSessions)) { row in
                        let state = activity(row, waits, now: Date())
                        let depth = sessions.snapshot.depth(of: row)
                        let hasChildren = sessions.snapshot.parentIDs.contains(row.id)
                        AgentBarLiveRow(key: .init(row: row, depth: depth, hasChildren: hasChildren,
                            state: state, collapsed: collapsedSessions.contains(row.id), stopping: stoppingID == row.id,
                            busy: stopBusy, windowVisible: windowVisible, moduleVisible: moduleVisible,
                            reduceMotion: reduceMotion, recovery: recovery.labels[row.cliSessionId ?? row.id])) {
                        HStack(alignment: .center, spacing: 4) {
                            if hasChildren {
                                EventButton(id: "AgentBar.press", surface: "cast") {
                                    if !collapsedSessions.insert(row.id).inserted { collapsedSessions.remove(row.id) }
                                } label: {
                                    Image(systemName: collapsedSessions.contains(row.id) ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 9)).frame(width: 12)
                                }.buttonStyle(GhostButtonStyle())
                                    .accessibilityLabel((collapsedSessions.contains(row.id) ? "Expand " : "Collapse ") + row.displayTitle)
                            }
                            EventButton(id: "AgentBar.sessionlink_ask", surface: "cast") { SessionLink.ask(title: row.displayTitle, status: row.status, sessionID: row.openSessionId) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    AgentRowFace(viewModel: viewModel, row: row, category: row.castCategory, size: row.id.contains("/agent-") ? 24 : 32, visible: windowVisible && moduleVisible, sessions: sessions)
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(UserFacingText.line(LiveMapGraph.title(row))).font(.caption.bold()).lineLimit(1)
                                            AccountNameTag(name: row.account)
                                            if row.isHeadless { HeadlessSessionTag() }
                                            Spacer(minLength: 0)
                                            if state == .waiting { WaitingOnYou() } else {
                                                Label(state.rawValue, systemImage: state.symbol)
                                                    .font(.caption2).foregroundStyle(stateColor(state))
                                                    .accessibilityLabel(state.rawValue)
                                            }
                                        }
                                        if state != .waiting && state != .stale {
                                            Text(UserFacingText.line(row.isRetired ? "retired seat · " + row.activityLine(state, now: Date()) : row.activityLine(state, now: Date()))).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                                        }
                                        if let route = row.routeLine {
                                            Text(UserFacingText.line(route)).font(.caption2).foregroundStyle(DesignTokens.textSecondary).lineLimit(1).help(UserFacingText.line(route))
                                        }
                                        if recoveryEnabled, let label = recovery.labels[row.cliSessionId ?? row.id] {
                                            Text(UserFacingText.recovery(label)).font(.caption2).foregroundStyle(DesignTokens.warning)
                                        }
                                        MinuteTimelineText(active: windowVisible && moduleVisible) { now in
                                            state == .stale ? sessions.presentation(for: row, now: now).timeLabel(now: now) : row.updatedLabel(now: now)
                                        }.font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                                    }
                                }.contentShape(Rectangle())
                            }.buttonStyle(GhostButtonStyle()).help("Ask Orchestrator")
                            if row.parentId == nil, UUID(uuidString: row.cliSessionId ?? row.id) != nil {
                                VStack(alignment: .trailing, spacing: 4) {
                                    if stoppingID == row.id {
                                        Text("Stop this session?").font(.caption2)
                                        HStack {
                                            EventButton(id: "AgentBar.press_2", surface: "cast", stopBusy ? "Stopping…" : "Stop") {
                                                stopBusy = true
                                                Task {
                                                    defer { stopBusy = false }
                                                    stopError = await SessionLauncherService.shared.stop(row)
                                                    stoppingID = nil
                                                }
                                            }
                                            .disabled(stopBusy)
                                            EventButton(id: "AgentBar.cancel", surface: "cast", "Cancel") { stoppingID = nil }.disabled(stopBusy)
                                        }.font(.caption2)
                                    } else {
                                        EventButton(id: "AgentBar.stop", surface: "cast", "Stop") { stoppingID = row.id; stopError = nil }.font(.caption2)
                                    }
                                }
                            }
                        }
                        .overlay(alignment: .leading) {
                            if depth > 0 {
                                Path { path in
                                    path.move(to: CGPoint(x: -10, y: -8))
                                    path.addLine(to: CGPoint(x: -10, y: 18))
                                    path.addLine(to: CGPoint(x: -2, y: 18))
                                }.stroke(DesignTokens.border, lineWidth: 1).allowsHitTesting(false)
                            }
                        }
                        .eventTarget(row.id)
                        .padding(.leading, CGFloat(depth) * 20)
                        .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                            removal: WorkloadPoof.transition(color: droneColor(for: row.droneCategory), reduceMotion: reduceMotion || !windowVisible)))
                        }.equatable()
                    }
                }
                .padding(.horizontal, 12)
                .animation(WorkloadPoof.animation(reduceMotion: reduceMotion || !windowVisible), value: Set(sessions.snapshot.visibleRows.map(\.id)))
                .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2), value: collapsedSessions)
            }.frame(maxHeight: 300)
        }.padding(.vertical, 12)
    }


    private var rail: some View {
        let waits = waits
        return VStack(spacing: 10) {
            FaceView(category: "pulsar", size: 32)
            ForEach(connection.connected ? sessions.snapshot.rows : []) { row in
                EventButton(id: "AgentBar.sessionlink_ask_2", surface: "cast") { SessionLink.ask(title: row.displayTitle, status: row.status, sessionID: row.openSessionId) } label: {
                    AgentRowFace(viewModel: viewModel, row: row, category: row.castCategory, size: row.id.contains("/agent-") ? 24 : 32, visible: windowVisible && moduleVisible, sessions: sessions)
                        .modifier(AgentBarPulse(active: windowVisible && moduleVisible && activity(row, waits, now: Date()) == .waiting, reduceMotion: reduceMotion))
                }.eventTarget(row.id).buttonStyle(GhostButtonStyle()).help(UserFacingText.line(row.displayTitle + ": " + row.status))
                    .accessibilityLabel(SessionTitle.plain(row.displayTitle) + ". " + activity(row, waits, now: Date()).rawValue)
            }
            Spacer(minLength: 0)
        }.padding(.top, 8)
    }
    private func activity(_ row: LiveSession, _ waits: UserWaits, now: Date) -> LiveSession.Activity {
        sessions.presentation(for: row, now: now,
            waitingOnYou: waits.contains(row)).activity
    }
    private func stateColor(_ activity: LiveSession.Activity) -> Color {
        activity.colour
    }
    static func titleEmoji(_ title: String) -> String {
        title.first(where: { $0.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127) } }).map(String.init) ?? ""
    }
}

/// Lip-sync samples invalidate only the face, never the transcript/session lists.
private struct AgentBarPortrait: View {
    let viewModel: DashboardViewModel
    let category: String
    let visible: Bool
    var size: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        FaceView(category: category, size: size,
            amplitude: visible && viewModel.playback.speechAnimationActive && !reduceMotion ? viewModel.lipSync.amplitude : 0,
            portraitManager: viewModel.portraitManager, animated: visible && viewModel.playback.speechAnimationActive)
    }
}

private struct AgentBarPulse: ViewModifier {
    let active: Bool
    let reduceMotion: Bool
    @State private var pulse = false
    private var shouldPulse: Bool { active && !reduceMotion }
    func body(content: Content) -> some View {
        content.opacity(active && pulse ? 0.45 : 1)
            .onChange(of: shouldPulse, initial: true) { _, on in
                if on {
                    withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
                } else {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { pulse = false }
                }
            }
    }
}

/// Trackpad and mouse-wheel scrollback stop automatic following until the bar is shown again.
private struct TranscriptScrollObserver: NSViewRepresentable {
    let scrolled: () -> Void
    func makeNSView(context: Context) -> Probe { Probe(scrolled: scrolled) }
    func updateNSView(_ view: Probe, context: Context) { view.scrolled = scrolled }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }
    final class Probe: NSView {
        var scrolled: () -> Void
        private var monitor: Any?
        init(scrolled: @escaping () -> Void) { self.scrolled = scrolled; super.init(frame: .zero) }
        /// Watches only: never takes a click or a scroll from the content it sits on.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                if let self, event.window === self.window,
                   self.bounds.contains(self.convert(event.locationInWindow, from: nil)), event.scrollingDeltaY != 0 {
                    self.scrolled()
                }
                return event
            }
        }
        func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    }
}

/// Time-dependent text owns its clock; ticking never rebuilds the surrounding list.
struct MinuteTimelineText: View {
    let active: Bool
    let text: (Date) -> String
    var body: some View {
        TimelineView(VisibilityTimelineSchedule(active: active, interval: 60)) { clock in
            Text(text(clock.date))
        }
    }
}

/// Hidden windows get one static timestamp and schedule no subsequent ticks. A finite
/// deadline lets live effects stop themselves, including one final frame at expiry.
struct VisibilityTimelineSchedule: TimelineSchedule {
    var active: Bool
    var interval: TimeInterval = 30
    var until: Date? = nil
    func entries(from startDate: Date, mode: Mode) -> AnySequence<Date> {
        guard active else { return AnySequence([startDate]) }
        return AnySequence {
            var next: Date? = startDate
            return AnyIterator<Date> {
                guard let date = next else { return nil }
                if let until, date >= until { next = nil }
                else { next = min(date.addingTimeInterval(interval), until ?? .distantFuture) }
                return date
            }
        }
    }
}

/// Keep unaffected visible rows out of SwiftUI's layout work when one session changes.
private struct AgentBarLiveRowKey: Equatable {
    var row: LiveSession
    var depth: Int
    var hasChildren: Bool
    var state: LiveSession.Activity
    var collapsed: Bool
    var stopping: Bool
    var busy: Bool
    var windowVisible: Bool
    var moduleVisible: Bool
    var reduceMotion: Bool
    var recovery: String?
}
private struct AgentBarLiveRow<Content: View>: View, Equatable {
    var key: AgentBarLiveRowKey
    @ViewBuilder var content: () -> Content
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }
    var body: some View { content() }
}
