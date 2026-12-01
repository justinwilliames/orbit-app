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
    let initialAskID: String?
    let previewInitiallyExpanded: Bool

    @ObservedObject private var daemonHealth = DaemonHealth.shared
    // Every glance starts with work that needs an answer and current running work.
    // (The snapshot harness passes another tab explicitly.)
    @State private var selectedTab: DashboardTab

    init(viewModel: DashboardViewModel, updater: SPUUpdater, initialTab: DashboardTab = .inbox, initialAskID: String? = nil, previewInitiallyExpanded: Bool = false) {
        self.initialAskID = initialAskID; self.previewInitiallyExpanded = previewInitiallyExpanded
        self.viewModel = viewModel; self.updater = updater
        _selectedTab = State(initialValue: initialTab)
    }
    @State private var navigatingForward = true
    @State private var voiceSettings = false

    var body: some View {
        VStack(spacing: 0) {
            header
            DaemonRecoveryBanner()
            commandCentreButton
            tabPicker
            tabContent
            orbitFooter
        }
        .frame(width: 360, height: 600)

        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                // Small Orbit-indigo squircle hosting the white waveform.path glyph —
                // mirrors how Comet renders CometMark, gives the popover a clear
                // brand anchor before the title.
                PulsarMark(size: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Pulsar")
                        .font(.title3.weight(.semibold))
                    Text("Your AI tells you when it's done — stop watching the screen.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                muteToggle
                quitButton
            }
            HStack {
                ConnectionStatusView(status: viewModel.connectionStatus)
                Spacer()
                if KokoroModelManager.shared.phase != .installed || !VoiceEngine.isReady {
                    Text(voiceCause + " · open Settings to repair").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .task {
            // Refresh settings every time the popover opens so the mute state —
            // and the toggle bound to it — always reflects the daemon's truth,
            // never a value that drifted while the popover was closed. Loading
            // unconditionally is what lets a stale toggle self-correct.
            await viewModel.loadSettings()
        }
    }

    // "by Orbit AI · yourorbit.team" — the Orbit company mark + link, marking
    // Pulsar as an Orbit product. Mirrors Comet's orbitFooter placement.
    private var orbitFooter: some View {
        HStack(spacing: 5) {
            BrandMark(size: 12)
            .frame(width: 12, height: 12)
            .foregroundStyle(.secondary)
            Text("by Orbit AI")
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.tertiary)
            Link("yourorbit.team", destination: URL(string: "https://yourorbit.team")!)
            Spacer()
            Button("About") {
                openAbout()
            }
            .buttonStyle(.plain)
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .font(.caption2)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private var commandCentreButton: some View {
        Button {
            AppDelegate.shared?.openCommandCentre(waiting: true)
        } label: {
            Label("Open Command Centre", systemImage: "rectangle.split.2x1.fill")
                .font(.callout.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(InkButtonStyle())
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .help("Your sessions, Slack and the Claude app, side by side.")
    }

    /// Black button with white text in light mode, inverted in dark.
    private struct InkButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(Color.paper)
                .padding(.vertical, 7)
                .background(Color.ink.opacity(configuration.isPressed ? 0.75 : 1),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func openAbout() {
        guard let appDelegate = NSApp.delegate as? AppDelegate else {
            logger.error("openAbout: could not cast NSApp.delegate to AppDelegate")
            return
        }
        appDelegate.showAbout()
    }

    private var voiceCause: String {
        switch KokoroModelManager.shared.phase {
        case .notInstalled: return "Voice model not installed"
        case .downloading: return "Voice model is downloading"
        case .failed: return "Voice model download failed"
        case .installed: return "Voice engine is not ready"
        }
    }

    private var muteToggle: some View {
        let muted = viewModel.isMuted
        let modelReady = KokoroModelManager.shared.phase == .installed && VoiceEngine.isReady
        let label = VoiceReadiness.label(muted: muted, modelReady: modelReady,
            connected: viewModel.connectionStatus == .connected && daemonHealth.failure == nil)
        return Button {
            if !modelReady || daemonHealth.failure != nil || viewModel.connectionStatus != .connected { voiceSettings = true; selectedTab = .settings }
            else { Task { await viewModel.toggleMute() } }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: label == "Live" ? "speaker.wave.2.fill" : "exclamationmark.circle")
                    .font(.caption.weight(.semibold))
                Text(label)
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(label == "Live" ? Color.green.opacity(0.18) : Color.orange.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(label == "Live" ? Color.green.opacity(0.4) : Color.orange.opacity(0.4), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help(label == "Live" ? "Click to mute Pulsar." : label + " — click to recover.")
        .accessibilityLabel("Voice: " + label)
    }

    private var quitButton: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            Image(systemName: "power")
                .font(.caption.weight(.semibold))
                .frame(width: 18, height: 18)
                .background(Color.secondary.opacity(0.12), in: Circle())
                .overlay(Circle().strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help("Quit Pulsar")
    }

    private var tabPicker: some View {
        HStack(spacing: 4) {
            ForEach(DashboardTab.allCases, id: \.self) { tab in
                let isSelected = selectedTab == tab
                Button {
                    guard tab != selectedTab else { return }
                    navigatingForward = tab.index > selectedTab.index
                    withAnimation(.spring(duration: 0.5, bounce: 0.18)) {
                        selectedTab = tab
                    }
                } label: {
                    Label(tab.rawValue, systemImage: tab.icon)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                        .symbolEffect(.bounce, value: isSelected)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .background(isSelected ? Color.orbit.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .help(tab.rawValue)
            }
        }
        .padding(3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var tabContent: some View {
        ZStack {
            tabView(for: selectedTab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(selectedTab)
                .transition(CarouselTransition(forward: navigatingForward))
        }
        .clipped()
        .animation(.spring(duration: 0.55, bounce: 0.15), value: selectedTab)
    }

    @ViewBuilder
    private func tabView(for tab: DashboardTab) -> some View {
        switch tab {
        case .inbox:
            AnswerInboxView(compact: true, initialAskID: initialAskID, previewInitiallyExpanded: previewInitiallyExpanded)
        case .roster:
            RosterView()
        case .settings:
            SettingsView(viewModel: viewModel, updater: updater, startAtVoice: voiceSettings)
        }
    }
}
