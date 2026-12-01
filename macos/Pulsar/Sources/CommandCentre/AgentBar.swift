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
    @AppStorage("agentBar.expanded") private var expanded = true
    @AppStorage("agentBar.width") private var width = 300.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragWidth: Double?
    @State private var followingTranscript = true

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
                    if expanded { Text("Agents").font(.headline); Spacer() }
                    Button { expanded.toggle() } label: { Image(systemName: "sidebar.left") }
                        .buttonStyle(.plain)
                        .help("Toggle agent bar (⌘⇧A)")
                        .accessibilityLabel(expanded ? "Collapse agent bar" : "Expand agent bar")
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                }.padding(expanded ? 12 : 8)
                if expanded {
                    head
                    Divider()
                    transcript
                    Divider()
                    liveRows
                } else {
                    rail
                }
            }
            .frame(width: expanded ? Self.clampedWidth(width) : 44)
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: expanded)
    }

    private var head: some View {
        VStack(spacing: 6) {
            if category == "command-centre" {
                CommandCentreMark(size: 120)
            } else {
                PortraitView(voiceName: speakerName,
                             amplitude: viewModel.playback.isPlaying && !reduceMotion ? viewModel.lipSync.amplitude : 0,
                             size: 120, voiceColor: color, portraitManager: viewModel.portraitManager,
                             droneName: category, animated: viewModel.playback.isPlaying)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(color, lineWidth: 4))
            }
            Text(speakerName).font(.headline).foregroundStyle(color)
            Text(category == "command-centre" ? "Router" : DroneRegistry.role(for: category))
                .font(.caption).foregroundStyle(color)
        }.padding(12)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if viewModel.playback.recentLines.isEmpty {
                        Text("No spoken lines yet").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(viewModel.playback.recentLines.reversed())) { line in
                        HStack(alignment: .top, spacing: 8) {
                            DroneFace(category: line.category, size: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(DroneRegistry.speaker(for: line.category).name)
                                    .font(.caption.bold()).foregroundStyle(droneColor(for: line.category))
                                Text(viewModel.playback.isPlaying && line.id == viewModel.playback.recentLines.first?.id
                                     ? viewModel.playback.revealedText : line.text)
                                    .font(.system(size: 13)).textSelection(.enabled)
                            }
                        }.id(line.id)
                    }
                    Color.clear.frame(height: 1).id("latest")
                }.padding(12)
            }
            .background(TranscriptScrollObserver { followingTranscript = false })
            .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { _ in followingTranscript = false })
            .overlay(alignment: .bottomTrailing) {
                if !followingTranscript {
                    Button("Latest") { followingTranscript = true; proxy.scrollTo("latest", anchor: .bottom) }
                        .buttonStyle(.bordered).controlSize(.mini).padding(8)
                }
            }
            .onChange(of: viewModel.playback.recentLines.first?.id) { _, _ in
                if followingTranscript { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onChange(of: viewModel.playback.revealedText) { _, _ in
                if viewModel.playback.isPlaying && followingTranscript { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onAppear { proxy.scrollTo("latest", anchor: .bottom) }
        }.frame(minHeight: 80, maxHeight: .infinity)
    }

    private var liveRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Live sessions · \(sessions.snapshot.live.count)").font(.caption.bold()).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if sessions.snapshot.live.isEmpty { Text("No sessions running").font(.caption).foregroundStyle(.secondary) }
                    ForEach(sessions.snapshot.visibleRows) { row in
                        Button { SessionLink.open(row.openSessionId) } label: {
                            HStack(alignment: .top, spacing: 8) {
                                if let drone = row.droneCategory { DroneFace(category: drone, size: 26) }
                                else { Text(Self.titleEmoji(row.title)).frame(width: 26, height: 26) }
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(row.title).font(.caption.bold()).lineLimit(1)
                                        Spacer(minLength: 0)
                                        Circle().fill(stateColor(row)).frame(width: 6, height: 6)
                                    }
                                    Text(row.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            .padding(.leading, row.parentId == nil ? 0 : 16)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .help("Open session in Pulsar")
                            .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity),
                                removal: WorkloadPoof.transition(color: droneColor(for: row.droneCategory), reduceMotion: reduceMotion)))
                    }
                    if sessions.snapshot.overflow > 0 { Text("+\(sessions.snapshot.overflow) more").font(.caption).foregroundStyle(.secondary) }
                }
                .animation(WorkloadPoof.animation(reduceMotion: reduceMotion), value: sessions.snapshot.visibleRows)
            }.frame(maxHeight: 300)
        }.padding(12)
    }

    private var rail: some View {
        VStack(spacing: 10) {
            DroneFace(category: category, size: 30)
                .modifier(AgentBarPulse(active: viewModel.playback.isPlaying, reduceMotion: reduceMotion))
            ForEach(sessions.snapshot.rows) { row in
                Circle().fill(row.droneCategory.map { droneColor(for: $0) } ?? stateColor(row))
                    .frame(width: 7, height: 7)
                    .modifier(AgentBarPulse(active: sessions.snapshot.live.contains { $0.state == .waiting_on_user }, reduceMotion: reduceMotion))
                    .help(row.title + ": " + row.status)
                    .onTapGesture { SessionLink.open(row.openSessionId) }
            }
            Spacer()
        }.padding(.top, 8)
    }
    private func stateColor(_ row: LiveSession) -> Color {
        switch row.state {
        case .waiting_on_user: return DesignTokens.warning
        case .thinking, .tool: return DesignTokens.success
        case .idle, .ended: return DesignTokens.textTertiary
        }
    }
    static func titleEmoji(_ title: String) -> String {
        title.first(where: { $0.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127) } }).map(String.init) ?? "●"
    }
}

private struct AgentBarPulse: ViewModifier {
    let active: Bool
    let reduceMotion: Bool
    @State private var pulse = false
    func body(content: Content) -> some View {
        content.opacity(active && pulse ? 0.45 : 1)
            .onChange(of: active, initial: true) { _, on in
                if on && !reduceMotion {
                    withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
                } else {
                    withAnimation(.default) { pulse = false }
                }
            }
    }
}

/// Trackpad and mouse-wheel scrollback stop automatic following until Latest is clicked.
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
