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
    private let stopSpeech: @MainActor () -> Void
    private(set) var window: NSWindow?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var started = false
    private var generation = 0
    /// What the panel was last sized for. A queued-lines note or session name appearing mid-line
    /// makes the card taller, so a change re-measures instead of clipping the last line.
    private var measuredKey: String?

    static func liveConditions() -> SpeakingCardModel.Conditions {
        SpeakingCardModel.Conditions(
            enabled: UserDefaults.standard.object(forKey: SpeakingCardModel.enabledKey) as? Bool ?? true,
            appFrontmost: SpeakingCardModel.orbitShowsLine(appActive: NSApp.isActive,
                mainWindowOnScreen: AppDelegate.shared?.commandCentreOnScreen ?? false,
                popoverOpen: popoverOpen()),
            muted: PulsarConfig.shared.isMuted)
    }

    /// The menu-bar window is open. It shows the playing line itself.
    private static func popoverOpen() -> Bool {
        NSApp.windows.contains { window in
            let kind = String(describing: type(of: window))
            return window.isVisible && (kind.contains("Popover") || kind.contains("MenuBarExtra"))
        }
    }

    init(playback: PlaybackState, lipSync: LipSyncEngine, portraitManager: PortraitManager,
         makeWindow: (@MainActor () -> NSWindow)? = nil,
         conditions: (@MainActor () -> SpeakingCardModel.Conditions)? = nil,
         now: (@MainActor () -> Date)? = nil,
         reduceMotion: (@MainActor () -> Bool)? = nil,
         open: (@MainActor () -> Void)? = nil,
         stopSpeech: (@MainActor () -> Void)? = nil) {
        self.stopSpeech = stopSpeech ?? {}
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
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     UserDefaults.didChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        // Minimising, closing or covering Orbit's window leaves Orbit the active app, so
        // the active-app notifications alone never bring the card back.
        for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.willCloseNotification, NSWindow.didChangeOcclusionStateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    // The card's own window changing must not feed back into a refresh.
                    guard let self, (note.object as? NSWindow) !== self.window else { return }
                    // willClose fires before the window is gone; read it once it is.
                    DispatchQueue.main.async { [weak self] in self?.refresh() }
                }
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
        let playing = currentLine(), conditions = conditions(), now = now()
        // A short line can start and finish before this refresh runs. Show it for its linger
        // rather than skipping it.
        if playing == nil, let finished = finishedLine(now: now), finished.id != model.line?.id {
            model.update(playing: finished, conditions: conditions, now: now)
        }
        model.update(playing: playing, conditions: conditions, now: now)
        if model.isVisible {
            show(resize: !wasVisible || previousID != model.line?.id)
            if timer == nil { startTimer() }
        } else {
            stopTimer()
            if wasVisible { hide() }
        }
    }

    /// The x: stop the line that is speaking and close the card. The next line shows again.
    func dismiss() {
        let speaking = playback.isPlaying && playback.currentId != nil && playback.currentId == model.line?.id
        let wasShown = model.isVisible
        model.dismiss()
        refresh()
        // refresh() hides the panel only on a visible-to-hidden change of the model, and
        // dismiss() already made that change, so the panel stayed on screen (8 Dec 2026).
        if wasShown { hide() }
        if speaking { stopSpeech() }
    }

    private func currentLine() -> SpeakingCardModel.Line? {
        guard playback.isPlaying, let id = playback.currentId,
              let text = playback.currentText, !text.isEmpty else { return nil }
        return SpeakingCardModel.Line(id: id, category: PlaybackState.resolvedCategory(playback.currentAgentCategory),
            text: text, sessionName: playback.sessionName, queued: playback.queuedCount)
    }

    /// The line that started most recently, when it has already finished within the linger.
    private func finishedLine(now: Date) -> SpeakingCardModel.Line? {
        guard let last = playback.recentLines.first, last.status != "muted (meeting)", !last.text.isEmpty,
              now.timeIntervalSince(last.timestamp) < SpeakingCardModel.lingerSeconds else { return nil }
        return SpeakingCardModel.Line(id: last.id, category: last.category, text: last.text, sessionName: last.sessionTitle)
    }

    /// Observation fires once per registration, so each change re-registers.
    private func observePlayback() {
        guard started else { return }
        withObservationTracking {
            _ = (playback.isPlaying, playback.currentId, playback.currentText,
                 playback.currentAgentCategory, playback.queuedCount, playback.recentLines.first?.id)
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
            let host = NSHostingView(rootView: cardView())
            // The controller sizes the panel. Left on, the host's own size constraints shrink a
            // new panel to nothing before SwiftUI has laid the card out.
            host.sizingOptions = []
            panel.contentView = host
            panel.setAccessibilityLabel("Speaking now")
        }
        let current = panel.frame.size
        let layoutKey = model.line.map { "\($0.id)|\($0.queued > 0)|\($0.sessionName ?? "")" }
        if resize || !panel.isVisible || layoutKey != measuredKey || current.width < 1 || current.height < Self.minimumHeight {
            // Measure in a detached host. A host that is already the content view of a panel
            // that has never been on screen reports a fitting size of zero, which put the
            // first card after every launch on screen at 0 by 0 points.
            let size = Self.measure(cardView())
            guard size.width >= 1, size.height >= Self.minimumHeight else { return }
            measuredKey = layoutKey
            let screen = NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let margin = DesignTokens.Space.lg
            panel.setFrame(CGRect(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin,
                                  width: size.width, height: size.height), display: true)
        }
        guard !panel.isVisible || panel.alphaValue < 1 else { return }
        if reduceMotion() {
            panel.alphaValue = 1
            UserWindowPresentation.show(panel, activate: false)
        } else {
            if !panel.isVisible { panel.alphaValue = 0 }
            UserWindowPresentation.show(panel, activate: false)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 1
            }
        }
    }

    /// A card with a face, a name and one line of text is never shorter than this.
    static let minimumHeight: CGFloat = 40

    static func measure(_ view: SpeakingCardView) -> CGSize {
        let probe = NSHostingView(rootView: view)
        probe.layoutSubtreeIfNeeded()
        return probe.fittingSize
    }

    private func cardView() -> SpeakingCardView {
        SpeakingCardView(model: model, playback: playback, lipSync: lipSync, portraitManager: portraitManager,
            open: { [weak self] in self?.openOrbit() },
            // Next turn of the run loop: the card's view is torn down by the hide, and the
            // button whose action is running lives in it.
            dismiss: { [weak self] in DispatchQueue.main.async { self?.dismiss() } })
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
        let wasShown = model.isVisible
        model.dismiss()
        refresh()
        if wasShown { hide() }
        open()
    }
}

/// The card: the speaker's face, name and role, a speaking indicator and the line,
/// revealed word by word while it plays.
struct SpeakingCardView: View {
    static let width: CGFloat = 360
    /// The face fills the card's height; the keyline matches the live map's.
    static let faceSize: CGFloat = 112
    static let ringWidth: CGFloat = DesignTokens.portraitRing

    let model: SpeakingCardModel
    let playback: PlaybackState
    let lipSync: LipSyncEngine
    let portraitManager: PortraitManager
    let open: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let line = model.line {
            EventButton(id: "SpeakingCard.open", surface: "speaking-card", action: open) { card(line) }
                .buttonStyle(SpeakingCardButtonStyle())
                .help("Open Orbit")
                .overlay(alignment: .topTrailing) {
                    EventButton(id: "SpeakingCard.dismiss", surface: "speaking-card", action: dismiss) {
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                            .foregroundStyle(DesignTokens.textSecondary)
                    }
                    .buttonStyle(IconButtonStyle())
                    .help("Stop and dismiss")
                    .accessibilityLabel("Stop and dismiss")
                    .padding(.top, DesignTokens.Space.md - 2)
                    .padding(.trailing, DesignTokens.Space.md - 2)
                }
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
            FaceView(category: line.category, size: Self.faceSize, amplitude: speaking ? lipSync.amplitude : 0,
                     portraitManager: portraitManager, animated: speaking && !reduceMotion, ringWidth: Self.ringWidth)
            VStack(alignment: .leading, spacing: DesignTokens.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).font(.headline).foregroundStyle(droneColor(for: line.category))
                    Text(role).font(.caption).foregroundStyle(DesignTokens.textSecondary).lineLimit(1)
                    Spacer(minLength: 4)
                    SpeakingIndicator(active: speaking, colour: droneColor(for: line.category))
                    // Room for the dismiss button, which sits over the card rather than inside its button.
                    Color.clear.frame(width: 20, height: 20)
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
        .padding(DesignTokens.Space.md)
        .frame(width: Self.width, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
        // One element for VoiceOver. The line is already audible, so nothing is announced.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name), \(role)\(speaking ? ", speaking" : ""): \(line.text)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Stop and dismiss", dismiss)
    }
}

/// The whole card opens Orbit: the card surface, with the shared hover and pressed feedback.
private struct SpeakingCardButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        return configuration.label
            .background(DesignTokens.cardSurface, in: shape)
            .overlay(shape.fill(DesignTokens.text.opacity(configuration.isPressed ? 0.08 : hovered ? 0.04 : 0)))
            .overlay(shape.strokeBorder(DesignTokens.border, lineWidth: 1))
            .onHover { hovered = $0 }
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
