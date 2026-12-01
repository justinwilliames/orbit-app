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
    @ObservedObject var sessions: LiveSessionStore
    @ObservedObject private var inbox = AnswerInbox.shared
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
    @State private var viewed: [String: Date] = [:]
    @State private var newLines = false

    static func resolvedCategory(_ category: String?) -> String { DroneRegistry.resolvedCategory(category) }
    static func speakerCategory(isSpeaking: Bool, agent: String?, last: String = "pulsar") -> String {
        guard isSpeaking else { return "pulsar" }
        let raw = agent?.isEmpty == false ? agent! : "pulsar"
        if SeatMarkIdentity(category: raw) == .commandCentre { return "command-centre" }
        return resolvedCategory(raw)
    }
    static func clampedWidth(_ width: Double) -> Double { min(420, max(260, width)) }
    private var category: String {
        Self.speakerCategory(isSpeaking: viewModel.playback.isPlaying, agent: viewModel.playback.currentAgentCategory)
    }
    private var color: Color { droneColor(for: category) }
    private var speakerName: String { category == "command-centre" ? "Command Centre" : DroneRegistry.speaker(for: category).name }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    if expanded { Text("Agents").font(.headline); LiveCapsule(count: sessions.snapshot.sessionCount); Spacer() }
                    Button { expanded.toggle() } label: { Image(systemName: "sidebar.left") }
                        .buttonStyle(GhostButtonStyle())
                        .help("Toggle agent bar (⌘⇧A)")
                        .accessibilityLabel(expanded ? "Collapse agent bar" : "Expand agent bar")
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                }.padding(expanded ? 12 : 8)
                if expanded {
                    head
                    Divider()
                    transcript
                    Divider()
                    ClaudeConnectionGate(feature: .liveSessions) { liveRows }
                } else {
                    rail
                }
            }
            .frame(width: expanded ? Self.clampedWidth(width) : 72)
            .background(DesignTokens.raised)
            if expanded {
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
        .background(FlowWindowVisibility { windowVisible = $0 })
        .animation(reduceMotion || !windowVisible ? nil : .easeInOut(duration: 0.2), value: expanded)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            if expanded { Task { await viewModel.playback.loadSpokenHistory() } }
        }
    }

    private var head: some View {
        VStack(spacing: 6) {
            FaceView(category: category, size: 120,
                amplitude: viewModel.playback.isPlaying && !reduceMotion ? viewModel.lipSync.amplitude : 0,
                portraitManager: viewModel.portraitManager, animated: windowVisible && viewModel.playback.isPlaying)
                .modifier(SpeakingRing(category: category, amplitude: viewModel.playback.isPlaying && !reduceMotion ? viewModel.lipSync.amplitude : 0))
            Text(speakerName).font(.headline).foregroundStyle(color)
            Text(category == "command-centre" ? "Router" : DroneRegistry.role(for: category))
                .font(.caption).foregroundStyle(color)
        }.padding(12)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            OverlayScrollView {
                TimelineView(VisibilityTimelineSchedule(active: windowVisible)) { clock in
                    LazyVStack(alignment: .leading, spacing: 12) {

                        if viewModel.playback.recentLines.isEmpty {
                            Text("No spoken lines yet").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        }
                        ForEach(Array(viewModel.playback.recentLines.reversed().enumerated()), id: \.element.id) { index, line in
                            if SpokenHistory.startsDay(line.timestamp, after: index > 0 ? Array(viewModel.playback.recentLines.reversed())[index - 1].timestamp : nil) {
                                HStack {
                                    Rectangle().frame(height: 1)
                                    Text(line.timestamp.formatted(date: .abbreviated, time: .omitted)).font(.caption2)
                                    Rectangle().frame(height: 1)
                                }.foregroundStyle(DesignTokens.textSecondary)
                            }
                            HStack(alignment: .top, spacing: 8) {
                                DroneFace(category: line.category, size: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(sessions.title(sessionRef: line.sessionRef, fallback: line.sessionTitle) ?? DroneRegistry.speaker(for: line.category).name)
                                            .font(.caption.bold()).foregroundStyle(droneColor(for: line.category))
                                        Text(SpokenHistory.timeLabel(line.timestamp, now: clock.date))
                                            .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                                    }
                                    Text(viewModel.playback.isPlaying && line.id == viewModel.playback.currentId
                                         ? viewModel.playback.revealedText : line.text)
                                        .font(.system(size: 13)).textSelection(.enabled)
                                }
                            }.id(line.id)
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    Color.clear.frame(height: 1).id("newest")
                    }.padding(12)
                }
            }
            .overlay(alignment: .bottom) {
                if newLines && !followingTranscript {
                    Button("New lines below") { followingTranscript = true; newLines = false; proxy.scrollTo("newest", anchor: .bottom) }
                        .buttonStyle(SecondaryButtonStyle()).padding(8)
                }
            }
            .background(TranscriptScrollObserver { followingTranscript = false })
            .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { _ in followingTranscript = false })
            .onChange(of: viewModel.playback.recentLines.first?.id) { _, _ in
                if !followingTranscript { newLines = true }
                if followingTranscript { withAnimation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo("newest", anchor: .bottom) } }
            }
            .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2), value: viewModel.playback.recentLines.first?.id)
            .onAppear { followingTranscript = true; proxy.scrollTo("newest", anchor: .bottom) }
            .task { await viewModel.playback.loadSpokenHistory() }
        }.frame(minHeight: 80, maxHeight: .infinity)
    }

    private var liveRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(sessions.snapshot.countLabel).font(.caption.bold()).foregroundStyle(DesignTokens.textSecondary)
                .padding(.horizontal, 12)
            Text(sessions.freshnessLabel).font(.caption2).foregroundStyle(DesignTokens.textSecondary).padding(.horizontal, 12)
            if let error = sessions.readerError {
                LiveReaderBanner(error: error, freshness: sessions.freshnessLabel) { sessions.retry() }
            }
            if let stopError { Text(stopError).font(.caption).padding(.horizontal, 12) }
            OverlayScrollView {
                TimelineView(VisibilityTimelineSchedule(active: windowVisible)) { clock in
                    // Lazy, so only on-screen rows are built however many sessions are live.
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if sessions.snapshot.live.isEmpty { Text("No sessions running").font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                        ForEach(sessions.snapshot.rows(collapsed: collapsedSessions)) { row in
                            let state = activity(row, now: clock.date)
                            let depth = sessions.snapshot.depth(of: row)
                            let hasChildren = sessions.snapshot.parentIDs.contains(row.id)
                            HStack(alignment: .center, spacing: 4) {
                                if hasChildren {
                                    Button {
                                        if !collapsedSessions.insert(row.id).inserted { collapsedSessions.remove(row.id) }
                                    } label: {
                                        Image(systemName: collapsedSessions.contains(row.id) ? "chevron.right" : "chevron.down")
                                            .font(.system(size: 9)).frame(width: 12)
                                    }.buttonStyle(GhostButtonStyle())
                                        .accessibilityLabel((collapsedSessions.contains(row.id) ? "Expand " : "Collapse ") + row.displayTitle)
                                }
                                Button { viewed[row.id] = row.lastActivityAt; SessionLink.open(row.openSessionId) } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        FaceView(category: row.castCategory, size: row.id.contains("/agent-") ? 24 : 32)
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(SessionTitle.plain(row.displayTitle)).font(.system(size: 12, weight: (viewed[row.id] ?? .distantPast) < row.lastActivityAt ? .semibold : .regular)).lineLimit(2)
                                                if row.isHeadless { HeadlessSessionTag() }
                                                Spacer(minLength: 0)
                                                if state == .waiting { WaitingOnYou() } else {
                                                    Label(state.rawValue, systemImage: state.symbol)
                                                        .font(.caption2).foregroundStyle(stateColor(state))
                                                        .accessibilityLabel(state.rawValue)
                                                }
                                            }
                                            if state != .waiting {
                                                Text(row.isRetired ? "retired seat · " + row.status : row.status).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(2)
                                            }
                                            Text(row.updatedLabel(now: clock.date)).font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                                        }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(GhostButtonStyle()).help("Open session in Pulsar")
                                if row.parentId == nil, UUID(uuidString: row.cliSessionId ?? row.id) != nil {
                                    VStack(alignment: .trailing, spacing: 4) {
                                        if stoppingID == row.id {
                                            Text("Stop this session?").font(.caption2)
                                            HStack {
                                                Button(stopBusy ? "Stopping…" : "Stop") {
                                                    stopBusy = true
                                                    Task {
                                                        defer { stopBusy = false }
                                                        stopError = await SessionLauncherService.shared.stop(row)
                                                        stoppingID = nil
                                                    }
                                                }
                                                .disabled(stopBusy)
                                                Button("Cancel") { stoppingID = nil }.disabled(stopBusy)
                                            }.font(.caption2)
                                        } else {
                                            Button("Stop") { stoppingID = row.id; stopError = nil }.font(.caption2)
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
                            .padding(.leading, CGFloat(depth) * 20)
                            .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                removal: WorkloadPoof.transition(color: droneColor(for: row.droneCategory), reduceMotion: reduceMotion || !windowVisible)))
                        }
                    }
                    .padding(.horizontal, 12)
                    .animation(WorkloadPoof.animation(reduceMotion: reduceMotion || !windowVisible), value: sessions.snapshot.visibleRows)
                    .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: 0.2), value: collapsedSessions)
                }
            }.frame(maxHeight: 300)
        }.padding(.vertical, 12)
    }

    private var rail: some View {
        VStack(spacing: 8) {
            FaceView(category: category, size: 32)
                .modifier(SpeakingRing(category: category, amplitude: viewModel.playback.isPlaying && !reduceMotion ? viewModel.lipSync.amplitude : 0))
            if viewModel.playback.isPlaying {
                HStack(spacing: -6) {
                    ForEach(Array(sessions.snapshot.live.prefix(3))) { row in FaceView(category: row.castCategory, size: 16) }
                }.accessibilityLabel("Speaking huddle")
            }
            OverlayScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(connection.connected ? sessions.snapshot.rows : []) { row in
                        Button { viewed[row.id] = row.lastActivityAt; SessionLink.open(row.openSessionId) } label: {
                            VStack(spacing: 4) {
                                FaceView(category: row.castCategory, size: 32)
                                    .overlay(alignment: .topTrailing) {
                                        if activity(row, now: Date()) == .waiting { Circle().fill(DesignTokens.warning).frame(width: 10, height: 10).accessibilityLabel("Needs you") }
                                    }
                                Text(activity(row, now: Date()).rawValue).font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(stateColor(activity(row, now: Date())))
                            }
                        }.buttonStyle(GhostButtonStyle()).help(row.displayTitle + ": " + row.status)
                            .accessibilityLabel(SessionTitle.plain(row.displayTitle) + ". " + activity(row, now: Date()).rawValue)
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(.top, 8)
    }
    private func activity(_ row: LiveSession, now: Date) -> LiveSession.Activity {
        row.activity(now: now, stale: sessions.readerError != nil)
            .resolving(waitingOnYou: inbox.snapshot.waiting(local: row.id, cli: row.cliSessionId))
    }
    private func stateColor(_ activity: LiveSession.Activity) -> Color {
        switch activity {
        case .waiting, .stale: return DesignTokens.warning
        case .working: return DesignTokens.success
        case .idle, .done: return DesignTokens.textSecondary
        }
    }
    static func titleEmoji(_ title: String) -> String {
        title.first(where: { $0.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127) } }).map(String.init) ?? ""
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

/// Hidden windows get one static timestamp and schedule no subsequent ticks.
struct VisibilityTimelineSchedule: TimelineSchedule {
    var active: Bool
    func entries(from startDate: Date, mode: Mode) -> AnySequence<Date> {
        if !active { return AnySequence([startDate]) }
        return AnySequence(PeriodicTimelineSchedule(from: startDate, by: 30).entries(from: startDate, mode: mode))
    }
}
