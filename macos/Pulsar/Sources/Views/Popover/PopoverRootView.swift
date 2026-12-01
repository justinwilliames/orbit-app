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

struct PopoverRootView: View {
    let viewModel: DashboardViewModel
    let updater: SPUUpdater
    @Environment(\.openSettings) private var openSettings
    @ObservedObject private var sessions = LiveSessionStore.shared
    @ObservedObject private var inbox = AnswerInbox.shared
    @ObservedObject private var health = DaemonHealth.shared
    init(viewModel: DashboardViewModel, updater: SPUUpdater, initialTab: DashboardTab = .inbox) {
        self.viewModel = viewModel; self.updater = updater
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Pulsar").font(.headline)
                Spacer()
                Button { openSettings() } label: { Label("Settings", systemImage: "gearshape") }
                    .buttonStyle(GhostButtonStyle())
            }
            DaemonRecoveryBanner()
            Label("Needs you · \(inbox.snapshot.needsYou.count)", systemImage: "hand.raised.fill")
                .font(.headline).foregroundStyle(DesignTokens.warning)
            AnswerInboxView(compact: true)
            Divider()
            Text("Running work").font(.headline)
            ForEach(Array(sessions.snapshot.live.prefix(3))) { session in
                Text(session.displayTitle).lineLimit(1).foregroundStyle(DesignTokens.textSecondary)
            }
            if sessions.snapshot.live.isEmpty { Text("No running sessions").foregroundStyle(DesignTokens.textSecondary) }
            HStack {
                Button {
                    if KokoroModelManager.shared.phase != .installed || !VoiceEngine.isReady { openSettings() }
                    else if health.failure != nil { health.recover() }
                    else { Task { await viewModel.toggleMute() } }
                } label: {
                    Label("Voice: " + VoiceReadiness.label(muted: viewModel.isMuted,
                        modelReady: KokoroModelManager.shared.phase == .installed && VoiceEngine.isReady,
                        connected: viewModel.connectionStatus == .connected && health.failure == nil), systemImage: viewModel.isMuted ? "speaker.slash" : "speaker.wave.2")
                }.buttonStyle(SecondaryButtonStyle())
                Spacer()
                Button("Open workspace") { AppDelegate.shared?.openCommandCentre(waiting: true) }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .buttonStyle(SecondaryButtonStyle())
        .font(.system(size: 13)).padding(16)
        .frame(width: 360, height: 540)
        .foregroundStyle(DesignTokens.text)
        .tint(DesignTokens.accentText)
        .background(DesignTokens.surface)
    }
}
