import AppKit
import os
import Sparkle
import SwiftUI

private let logger = Logger(subsystem: "team.yourorbit.Pulsar", category: "PopoverRootView")

enum DashboardTab: String, CaseIterable {
    case inbox = "Needs you"
    case roster = "Team"
    case settings = "Settings"

    var icon: String {
        switch self {
        case .inbox: "tray"
        case .roster: "person.3"
        case .settings: "gear"
        }
    }

    var index: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }
}

// MARK: - Carousel Transition

struct CarouselTransition: Transition {
    let forward: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let sign: CGFloat = switch phase {
        case .willAppear: forward ? 1 : -1
        case .didDisappear: forward ? -1 : 1
        case .identity: 0
        }
        let progress: CGFloat = phase == .identity ? 0 : 1

        content
            .offset(x: progress * sign * 360)
            .scaleEffect(1 - progress * 0.18)
            .rotation3DEffect(
                .degrees(Double(-sign * 18) * progress),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.4
            )
            .opacity(1 - progress)
    }
}

// MARK: - Root View

/// What Missions lists under Needs you, in the popover. Answerable requests follow it.
struct NeedsYouSummary: View {
    @ObservedObject var sessions = LiveSessionStore.shared
    @ObservedObject var workLog = WorkLogStore.shared
    var body: some View {
        let waits = UserWaits(log: workLog.log, sessions: sessions.snapshot.sessions)
        if workLog.problem != nil && waits.count == 0 { Label("Needs you · Unavailable", systemImage: "exclamationmark.circle") }
        else {
            Label("Needs you · \(waits.count)", systemImage: "hand.raised.fill")
                .font(.headline).foregroundStyle(DesignTokens.warning)
        }
        if waits.count > 0 {
            // The same rows Missions lists, so the number is never without its reasons.
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(waits.rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.title).lineLimit(1)
                            if let needs = row.needs { Text(needs).font(.caption).foregroundStyle(DesignTokens.textSecondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
                    }
                }
            }.frame(maxHeight: 96).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A labelled glance; configuration always opens the single macOS Settings window.
struct PopoverRootView: View {
    let viewModel: DashboardViewModel
    let updater: SPUUpdater
    let initialAskID: String?
    let previewInitiallyExpanded: Bool
    @Environment(\.openSettings) private var openSettings
    @ObservedObject private var sessions = LiveSessionStore.shared
    @ObservedObject private var health = DaemonHealth.shared
    @State private var selectedTab: DashboardTab

    init(viewModel: DashboardViewModel, updater: SPUUpdater, initialTab: DashboardTab = .inbox,
         initialAskID: String? = nil, previewInitiallyExpanded: Bool = false) {
        self.viewModel = viewModel; self.updater = updater
        self.initialAskID = initialAskID; self.previewInitiallyExpanded = previewInitiallyExpanded
        _selectedTab = State(initialValue: initialTab)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(AppName.full).font(.headline).lineLimit(1)
                Spacer()
                ConnectionStatusView(status: viewModel.connectionStatus)
                EventButton(id: "PopoverRootView.nsapp_terminate", surface: "PopoverRootView") { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .buttonStyle(GhostButtonStyle()).help("Quit \(AppName.short)")
            }
            HStack(spacing: 4) {
                ForEach(DashboardTab.allCases, id: \.self) { tab in
                    EventButton(id: "PopoverRootView.selectedtab", surface: "PopoverRootView") { selectedTab = tab } label: {
                        Label(tab.rawValue, systemImage: tab.icon)
                            .font(.system(size: 11, weight: selectedTab == tab ? .semibold : .regular))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(GhostButtonStyle())
                    .background(selectedTab == tab ? DesignTokens.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                }
            }
            DaemonRecoveryBanner()
            switch selectedTab {
            case .inbox:
                NeedsYouSummary()
                AnswerInboxView(compact: true, initialAskID: initialAskID, previewInitiallyExpanded: previewInitiallyExpanded)
            case .roster:
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Meet the team").font(.headline)
                        Text("Invented characters — names, voices and faces given to sub-agents so you can tell the work apart. None is a real person.")
                            .font(.caption).foregroundStyle(DesignTokens.textSecondary)
                        ForEach(DroneRegistry.drones.filter { $0.category != "unknown" }, id: \.category) { drone in
                            HStack {
                                FaceView(category: drone.category, size: 32)
                                VStack(alignment: .leading) {
                                    Text(drone.name)
                                    Text(drone.role).font(.caption).foregroundStyle(DesignTokens.textSecondary)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            case .settings:
                VStack(alignment: .leading, spacing: 10) {
                    Text("Claude Code, voice health, panels and integrations").font(.headline)
                    Text("Configure Orbit in Settings.").foregroundStyle(DesignTokens.textSecondary)
                    EventButton(id: "PopoverRootView.open_settings", surface: "PopoverRootView", "Open Settings", action: showSettings).buttonStyle(PrimaryButtonStyle())
                    Spacer()
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Divider()
            Text("Running sessions").font(.headline)
            ForEach(Array(sessions.snapshot.live.prefix(3))) { session in
                Text(session.displayTitle).lineLimit(1).foregroundStyle(DesignTokens.textSecondary)
            }
            if sessions.snapshot.live.isEmpty { Text("No running sessions").foregroundStyle(DesignTokens.textSecondary) }
            EventButton(id: "PopoverRootView.press", surface: "PopoverRootView") {
                if !modelReady || viewModel.connectionStatus != .connected || health.failure != nil {
                    if !SettingsWindowAction.shared.open(section: .voice) { openSettings() }
                }
                else { Task { await viewModel.toggleMute() } }
            } label: {
                Label("Voice: " + VoiceReadiness.label(muted: viewModel.isMuted, modelReady: modelReady,
                    connected: viewModel.connectionStatus == .connected && health.failure == nil), systemImage: viewModel.isMuted ? "speaker.slash" : "speaker.wave.2")
            }.buttonStyle(SecondaryButtonStyle())
            if !modelReady {
                Text(voiceCause + " · open Settings to repair").font(.caption2).foregroundStyle(DesignTokens.textSecondary)
            }
            EventButton(id: "PopoverRootView.open_workspace", surface: "PopoverRootView", "Open workspace") { AppDelegate.shared?.openCommandCentre(waiting: true) }
                .buttonStyle(PrimaryButtonStyle())
        }
        .buttonStyle(SecondaryButtonStyle())
        .font(.system(size: 13)).padding(16)
        .frame(width: 360, height: 600)
        .background(DesignTokens.surface)
        .task { await viewModel.loadSettings() }
    }
    private var modelReady: Bool { KokoroModelManager.shared.phase == .installed && VoiceEngine.isReady }
    private var voiceCause: String {
        switch KokoroModelManager.shared.phase {
        case .notInstalled: return "Voice model not installed"
        case .downloading: return "Voice model is downloading"
        case .failed: return "Voice model download failed"
        case .installed: return "Voice engine is not ready"
        }
    }
    private func showSettings() {
        if !SettingsWindowAction.shared.open() { openSettings() }
    }
}
