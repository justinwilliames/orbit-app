import Foundation
import Observation

/// The rules for the speaking card: a floating card that shows who is speaking and what
/// they are saying while Orbit is not the frontmost app. Pure state, no AppKit, so the
/// show and hide rules are testable without a window.
@Observable
@MainActor
final class SpeakingCardModel {
    static let enabledKey = "voice.speakingCard"
    /// How long the card stays after a line finishes before it hides itself.
    static let lingerSeconds: TimeInterval = 4

    struct Line: Equatable {
        let id: String
        let category: String
        let text: String
        var sessionName: String? = nil
        var queued: Int = 0
    }

    /// What the card cannot know from playback alone.
    struct Conditions: Equatable {
        /// The user's setting. On by default.
        var enabled = true
        /// Orbit's own window shows the line: see `orbitShowsLine`.
        var appFrontmost = false
        /// Voice muted, set to Mute, or muted for a meeting.
        var muted = false
    }

    /// Orbit itself shows the playing line: its main window is on screen while Orbit is
    /// the active app, or the menu-bar window is open. Orbit stays the active app when its
    /// window is minimised or closed, so being active alone is not enough (8 Dec 2026).
    static func orbitShowsLine(appActive: Bool, mainWindowOnScreen: Bool, popoverOpen: Bool) -> Bool {
        popoverOpen || (appActive && mainWindowOnScreen)
    }

    /// A window counts as on screen only when it is shown, not in the Dock, and not covered.
    static func windowOnScreen(isVisible: Bool, isMiniaturized: Bool, occlusionVisible: Bool, appHidden: Bool) -> Bool {
        isVisible && !isMiniaturized && occlusionVisible && !appHidden
    }

    enum Phase: Equatable { case hidden, speaking, lingering }

    private(set) var phase: Phase = .hidden
    private(set) var line: Line?
    private(set) var lingerDeadline: Date?
    /// A dismissed line stays dismissed until a different line starts.
    private(set) var dismissedID: String?

    var isVisible: Bool { phase != .hidden }

    /// Apply the current playback and conditions. `playing` is nil when nothing is speaking.
    @discardableResult
    func update(playing: Line?, conditions: Conditions, now: Date) -> Phase {
        guard conditions.enabled, !conditions.appFrontmost, !conditions.muted else {
            hide()
            // Keep the playing line so it can return if Orbit goes to the background mid-line.
            if let playing { line = playing }
            return phase
        }
        if let playing {
            if playing.id == dismissedID { hide(); line = playing; return phase }
            // Back-to-back lines replace the card's content rather than stacking cards.
            line = playing
            phase = .speaking
            lingerDeadline = nil
            return phase
        }
        switch phase {
        case .speaking:
            phase = .lingering
            lingerDeadline = now.addingTimeInterval(Self.lingerSeconds)
        case .lingering:
            if let deadline = lingerDeadline, now >= deadline { hide() }
        case .hidden:
            break
        }
        return phase
    }

    /// The user closed the card. The current line stays hidden; the next one shows.
    func dismiss() {
        dismissedID = line?.id
        hide()
    }

    private func hide() {
        phase = .hidden
        lingerDeadline = nil
    }
}
