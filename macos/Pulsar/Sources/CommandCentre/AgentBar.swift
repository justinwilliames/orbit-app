import SwiftUI

enum AgentBarStatus {
    static func label(activeCount: Int, speakingDrone: String?) -> String {
        if let speakingDrone { return speakingDrone }
        return activeCount == 0 ? "Quiet" : plural(activeCount, "active", "active")
    }
}

/// A permanent part of the window layout. Speaker identity always belongs to the line.
struct AgentBar: View {
    static let title = ModuleID.cast.title
    let viewModel: DashboardViewModel
    @WindowObservedObject var sessions: LiveSessionStore
    var embedded = false
    @Environment(\.webPanelVisible) private var moduleVisible
    @ObservedObject var workLog: WorkLogStore = .shared
    @ObservedObject private var talk = VoiceChatService.shared.talk
    @ObservedObject var meeting = MeetingAutoMute.shared
    @ObservedObject private var connection = ClaudeConnection.shared
    @AppStorage("agentBar.expanded") private var expanded = true
    @AppStorage("agentBar.width") private var width = 300.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowVisible = false
    @State private var dragWidth: Double?
    @State private var followingTranscript = true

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
                    if embedded || expanded {
                        // In the workspace the module bar already says Agents; the count stays here.
                        if !embedded { Text(Self.title).font(.headline) }
                        liveCount; Spacer()
                    }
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
                    // Activity lives on the live map; this module is the transcript only.
                    if !connection.connected {
                        Divider()
                        Label("Claude Code disconnected", systemImage: "exclamationmark.circle")
                            .font(.caption).padding(12)
                    }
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

    /// The count reads as a real zero until the first scan, so it waits for one.
    private var liveCount: some View {
        ModuleLoadingGate(ready: sessions.scanned, fetching: "Finding live sessions…",
                          timedOut: "Live sessions didn’t load.", compact: true) {
            LiveCapsule(count: sessions.snapshot.sessionCount, agents: sessions.snapshot.agentCount)
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            OverlayScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    Color.clear.frame(height: 1).id("newest")
                    if viewModel.playback.recentLines.isEmpty {
                        // Before the history is read, an empty list is not "no lines".
                        ModuleLoadingGate(ready: viewModel.playback.historyLoaded, fetching: "Reading spoken lines…",
                                          timedOut: "Spoken lines couldn’t be read.", compact: true) {
                            Text("No spoken lines yet").font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        }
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
                            AgentBarPortrait(viewModel: viewModel, category: line.category, visible: windowVisible && moduleVisible && line.id == viewModel.playback.currentId, size: DesignTokens.transcriptPortrait)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    // The speaker first; the session it spoke for after it.
                                    Text(DroneRegistry.speaker(for: line.category).name)
                                        .font(.caption.bold()).foregroundStyle(droneColor(for: line.category))
                                    if let session = sessions.lineSource(sessionRef: line.sessionRef, fallback: line.sessionTitle),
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
/// Hovering it shows a larger portrait with the drone's name and role.
struct AgentBarPortrait: View {
    let viewModel: DashboardViewModel
    let category: String
    let visible: Bool
    var size: CGFloat = 56
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        FaceView(category: category, size: size,
            amplitude: visible && viewModel.playback.speechAnimationActive && !reduceMotion ? viewModel.lipSync.amplitude : 0,
            portraitManager: viewModel.portraitManager, animated: visible && viewModel.playback.speechAnimationActive,
            ringWidth: DesignTokens.portraitRing)
            .background(AgentPortraitHover(category: category, portraitManager: viewModel.portraitManager))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AgentPortraitCard.label(for: category))
    }
}

/// The enlarged portrait, name and role.
struct AgentPortraitCard: View {
    static let portraitSize: CGFloat = 96
    let category: String
    var portraitManager: PortraitManager?
    static func label(for category: String) -> String {
        "\(DroneRegistry.speaker(for: category).name), \(DroneRegistry.role(for: category))"
    }
    var body: some View {
        VStack(spacing: 8) {
            FaceView(category: category, size: Self.portraitSize, portraitManager: portraitManager, ringWidth: DesignTokens.portraitRing)
            Text(DroneRegistry.speaker(for: category).name).font(.headline).foregroundStyle(droneColor(for: category))
            Text(DroneRegistry.role(for: category)).font(.caption).foregroundStyle(DesignTokens.textSecondary)
        }
        .padding(16).frame(minWidth: 150)
        .foregroundStyle(DesignTokens.text)
    }
}

/// A popover is not clipped by the transcript's scroll view. An explicit `.activeAlways`
/// tracking area, not SwiftUI's `.onHover`, so it works while another app is in front.
struct AgentPortraitHover: NSViewRepresentable {
    let category: String
    var portraitManager: PortraitManager?
    func makeNSView(context: Context) -> Probe { Probe(category: category, portraitManager: portraitManager) }
    func updateNSView(_ view: Probe, context: Context) { view.category = category; view.portraitManager = portraitManager }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.hideCard() }
    @MainActor final class Probe: NSView {
        var category: String
        var portraitManager: PortraitManager?
        private(set) var popover: NSPopover?
        init(category: String, portraitManager: PortraitManager?) {
            self.category = category; self.portraitManager = portraitManager
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        /// Watches only: never takes a click from the portrait or the line.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        }
        override func mouseEntered(with event: NSEvent) { showCard() }
        override func mouseExited(with event: NSEvent) { hideCard() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { hideCard() } }
        func showCard() {
            guard window != nil, popover == nil else { return }
            let card = NSPopover()
            card.behavior = .applicationDefined; card.animates = false
            let host = NSHostingController(rootView: AgentPortraitCard(category: category, portraitManager: portraitManager))
            card.contentViewController = host
            card.show(relativeTo: bounds, of: self, preferredEdge: .maxX)
            popover = card
        }
        func hideCard() { popover?.close(); popover = nil }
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
