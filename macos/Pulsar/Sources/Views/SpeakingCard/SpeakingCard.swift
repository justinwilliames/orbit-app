import AppKit
import Observation
import SwiftUI

/// A panel that never takes keyboard focus or activates Orbit when it appears.
final class SpeakingCardPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    static func make() -> NSWindow {
        let panel = SpeakingCardPanel(contentRect: CGRect(x: 0, y: 0, width: SpeakingCardView.width, height: 96),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        return panel
    }
}

/// Shows the speaking card while a line plays and Orbit is in the background.
/// The rules live in `SpeakingCardModel`; this class only owns the window.
@MainActor
final class SpeakingCardController {
    let model = SpeakingCardModel()
    private let playback: PlaybackState
    private let lipSync: LipSyncEngine
    private let portraitManager: PortraitManager
    private let makeWindow: @MainActor () -> NSWindow
    private let conditions: @MainActor () -> SpeakingCardModel.Conditions
    private let now: @MainActor () -> Date
    private let reduceMotion: @MainActor () -> Bool
    private let open: @MainActor () -> Void
    private(set) var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var started = false
    private var generation = 0

    static func liveConditions() -> SpeakingCardModel.Conditions {
        SpeakingCardModel.Conditions(
            enabled: UserDefaults.standard.object(forKey: SpeakingCardModel.enabledKey) as? Bool ?? true,
            appFrontmost: NSApp.isActive,
            muted: PulsarConfig.shared.isMuted)
    }

    init(playback: PlaybackState, lipSync: LipSyncEngine, portraitManager: PortraitManager,
         makeWindow: (@MainActor () -> NSWindow)? = nil,
         conditions: (@MainActor () -> SpeakingCardModel.Conditions)? = nil,
         now: (@MainActor () -> Date)? = nil,
         reduceMotion: (@MainActor () -> Bool)? = nil,
         open: (@MainActor () -> Void)? = nil) {
        self.playback = playback; self.lipSync = lipSync; self.portraitManager = portraitManager
        self.makeWindow = makeWindow ?? { SpeakingCardPanel.make() }
        self.conditions = conditions ?? { SpeakingCardController.liveConditions() }
        self.now = now ?? { Date() }
        self.reduceMotion = reduceMotion ?? { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        self.open = open ?? {
            // Bring Orbit forward on the Agents panel, where this line sits in the transcript.
            ModuleLayoutStore.shared.reveal(.cast)
            AppDelegate.shared?.openCommandCentre()
        }
    }

    func start() {
        guard !started, !UISnapshotMode.enabled else { return }
        started = true
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     UserDefaults.didChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        observePlayback()
        refresh()
    }

    func stop() {
        started = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        stopTimer()
        window?.orderOut(nil); window?.contentView = nil; window = nil
    }

    /// Re-read playback and conditions and show, update or hide the card.
    func refresh() {
        let wasVisible = model.isVisible
        let previousID = model.line?.id
        model.update(playing: currentLine(), conditions: conditions(), now: now())
        if model.isVisible {
            show(resize: !wasVisible || previousID != model.line?.id)
            if timer == nil { startTimer() }
        } else {
            stopTimer()
            if wasVisible { hide() }
        }
    }

    func dismiss() {
        model.dismiss()
        refresh()
    }

    private func currentLine() -> SpeakingCardModel.Line? {
        guard playback.isPlaying, let id = playback.currentId,
              let text = playback.currentText, !text.isEmpty else { return nil }
        return SpeakingCardModel.Line(id: id, category: PlaybackState.resolvedCategory(playback.currentAgentCategory),
            text: text, sessionName: playback.sessionName, queued: playback.queuedCount)
    }

    /// Observation fires once per registration, so each change re-registers.
    private func observePlayback() {
        guard started else { return }
        withObservationTracking {
            _ = (playback.isPlaying, playback.currentId, playback.currentText,
                 playback.currentAgentCategory, playback.queuedCount)
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.refresh()
                self.observePlayback()
            }
        }
    }

    /// While visible, a slow tick ends the linger and catches a meeting or mute starting.
    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }

    private func show(resize: Bool) {
        generation += 1
        let panel: NSWindow
        if let window { panel = window } else { panel = makeWindow(); window = panel }
        if panel.contentView == nil {
            let host = NSHostingView(rootView: SpeakingCardView(model: model, playback: playback, lipSync: lipSync,
                portraitManager: portraitManager, open: { [weak self] in self?.openOrbit() },
                dismiss: { [weak self] in self?.dismiss() }))
            panel.contentView = host
            panel.setAccessibilityLabel("Speaking now")
        }
        if resize || !panel.isVisible, let host = panel.contentView {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            let screen = NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let margin = DesignTokens.Space.lg
            panel.setFrame(CGRect(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin,
                                  width: size.width, height: size.height), display: true)
        }
        guard !panel.isVisible || panel.alphaValue < 1 else { return }
        if reduceMotion() {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else {
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        }
    }

    private func hide() {
        guard let panel = window else { return }
        generation += 1
        let current = generation
        let finish = { [weak self, weak panel] in
            guard let self, self.generation == current, let panel else { return }
            panel.orderOut(nil)
            // Drop the view so nothing renders while the card is away.
            panel.contentView = nil
        }
        if reduceMotion() || !panel.isVisible {
            finish()
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                panel.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { finish() } })
        }
    }

    private func openOrbit() {
        model.dismiss()
        refresh()
        open()
    }
}

/// The card: the speaker's face, name and role, a speaking indicator and the line,
/// revealed word by word while it plays.
struct SpeakingCardView: View {
    static let width: CGFloat = 360

    let model: SpeakingCardModel
    let playback: PlaybackState
    let lipSync: LipSyncEngine
    let portraitManager: PortraitManager
    let open: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let line = model.line {
            card(line)
        } else {
            Color.clear.frame(width: Self.width, height: 1)
        }
    }

    private func card(_ line: SpeakingCardModel.Line) -> some View {
        let speaking = playback.isPlaying && playback.currentId == line.id
        let name = DroneRegistry.speaker(for: line.category).name
        let role = droneRole(for: line.category)
        let revealed = speaking && !playback.globalPaused ? playback.revealedText : line.text
        return HStack(alignment: .top, spacing: DesignTokens.Space.md) {
            FaceView(category: line.category, size: 48, amplitude: speaking ? lipSync.amplitude : 0,
                     portraitManager: portraitManager, animated: speaking && !reduceMotion)
            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).font(.headline).foregroundStyle(droneColor(for: line.category))
                    Text(role).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                    Spacer(minLength: 4)
                    SpeakingIndicator(active: speaking, colour: droneColor(for: line.category))
                    EventButton(id: "SpeakingCard.dismiss", surface: "speaking-card", action: dismiss) {
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                            .foregroundStyle(DesignTokens.textSecondary)
                            .frame(width: 20, height: 20).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
                }
                if let session = line.sessionName, !session.isEmpty {
                    Text(session).font(.caption2).foregroundStyle(DesignTokens.textTertiary).lineLimit(1)
                }
                // The full line reserves the height so the card does not grow word by word.
                ZStack(alignment: .topLeading) {
                    Text(line.text).hidden()
                    Text(revealed)
                }
                .font(.system(size: 13))
                .foregroundStyle(DesignTokens.text)
                .fixedSize(horizontal: false, vertical: true)
                if line.queued > 0 {
                    Text(line.queued == 1 ? "1 more line queued" : "\(line.queued) more lines queued")
                        .font(.caption2).foregroundStyle(DesignTokens.textSecondary)
                }
            }
        }
        .padding(DesignTokens.Space.md + 2)
        .frame(width: Self.width, alignment: .leading)
        .background(DesignTokens.cardSurface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
            .strokeBorder(DesignTokens.border, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
        .onTapGesture(perform: open)
        .help("Open Orbit")
        // One element for VoiceOver. The line is already audible, so nothing is announced.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(role)\(speaking ? ", speaking" : ""): \(line.text)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityAction(named: "Dismiss", dismiss)
    }
}

/// Three bars that move with the voice while it plays and rest when it stops.
private struct SpeakingIndicator: View {
    let active: Bool
    let colour: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 15.0, paused: !active || reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule()
                        .fill(active ? colour : DesignTokens.textTertiary)
                        .frame(width: 3, height: height(index: index, t: t))
                }
            }
            .frame(width: 13, height: 14)
        }
        .accessibilityHidden(true)
    }

    private func height(index: Int, t: TimeInterval) -> CGFloat {
        guard active else { return 4 }
        guard !reduceMotion else { return 10 }
        return 5 + 9 * CGFloat(abs(sin(t * 6 + Double(index) * 1.1)))
    }
}
