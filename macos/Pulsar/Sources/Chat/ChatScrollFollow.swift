import AppKit
import SwiftUI

/// Follow-the-stream scrolling. The transcript tracks new text only while the reader sits at
/// the bottom. Once they scroll up it stops, counts the messages that arrive, and the shell
/// offers a "Jump to latest" pill.
struct ChatScrollFollow: Equatable {
    /// Points from the bottom that still count as "at the bottom".
    static let threshold: CGFloat = 48
    private(set) var isFollowing = true
    /// Messages that arrived while the reader was scrolled up.
    private(set) var unseen = 0

    /// The transcript moved; `distance` is points below the viewport. Reaching the bottom
    /// always resumes following. Leaving it stops following only when the reader did it
    /// (a scroll gesture or the scroller), never because a programmatic jump fell short.
    mutating func scrolled(distanceFromBottom distance: CGFloat, byReader: Bool) {
        if distance <= Self.threshold { isFollowing = true; unseen = 0 } else if byReader { isFollowing = false }
    }

    /// The reader asked for the top (⌘↑): stop following until they come back down.
    mutating func stopFollowing() { isFollowing = false }

    /// New rows landed. Returns true when the view should scroll to the bottom.
    /// A message the reader sends always brings them back down, as in other chat apps.
    mutating func entriesAdded(_ kinds: [ChatEntry.Kind]) -> Bool {
        if kinds.contains(.user) { jumpToLatest(); return true }
        if isFollowing { return true }
        unseen += kinds.filter(Self.counts).count
        return false
    }

    /// Text grew inside an existing row (a streaming reply). Follows only at the bottom.
    var followsGrowth: Bool { isFollowing }

    mutating func jumpToLatest() { isFollowing = true; unseen = 0 }

    /// The rows the pill counts as messages; tool rows and cards ride along with their reply.
    static func counts(_ kind: ChatEntry.Kind) -> Bool { kind == .assistant || kind == .notice || kind == .mission }

    /// The pill's words, for the screen and for VoiceOver.
    var pillTitle: String { unseen == 0 ? "Jump to latest" : "Jump to latest · \(unseen) new" }
    var pillAccessibilityLabel: String {
        switch unseen {
        case 0: return "Jump to latest message"
        case 1: return "Jump to latest message, 1 new message"
        default: return "Jump to latest message, \(unseen) new messages"
        }
    }
}

/// Reports how far the enclosing scroll view sits from the bottom of its content, each time
/// its visible area moves (the reader scrolls, or the shell jumps). Content growth alone does
/// not report, so a streaming reply never reads as "the reader scrolled away".
struct ChatScrollObserver: NSViewRepresentable {
    var onScroll: (_ distanceFromBottom: CGFloat, _ byReader: Bool) -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView(); view.setAccessibilityElement(false)
        view.coordinator = context.coordinator
        context.coordinator.onScroll = onScroll
        return view
    }
    func updateNSView(_ view: ObserverView, context: Context) { context.coordinator.onScroll = onScroll }

    @MainActor final class Coordinator: NSObject {
        var onScroll: (CGFloat, Bool) -> Void = { _, _ in }
        weak var scroll: NSScrollView?
        func attach(_ scroll: NSScrollView) {
            guard self.scroll !== scroll else { return }
            NotificationCenter.default.removeObserver(self)
            self.scroll = scroll
            // Named here, on the AppKit scroll view. A SwiftUI label on the ScrollView, with the
            // Jump to latest pill overlaid on it, sent the accessibility walk into endless recursion.
            scroll.setAccessibilityLabel("Conversation")
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            // Live scroll is a gesture, the scroll wheel or the scroller: the reader moving.
            NotificationCenter.default.addObserver(self, selector: #selector(readerScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
            NotificationCenter.default.addObserver(self, selector: #selector(readerScrolled), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        }
        // Bounds change during SwiftUI's own layout pass; report on the next turn of the run
        // loop so the shell never changes state in the middle of a view update.
        @objc func boundsChanged() { report(byReader: false) }
        @objc func readerScrolled() { report(byReader: true) }
        private func report(byReader: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let scroll = self.scroll else { return }
                self.onScroll(Self.distanceFromBottom(scroll), byReader)
            }
        }
        static func distanceFromBottom(_ scroll: NSScrollView) -> CGFloat {
            guard let document = scroll.documentView else { return 0 }
            let visible = scroll.contentView.bounds
            let height = document.bounds.height
            return document.isFlipped ? max(0, height - visible.maxY) : max(0, visible.minY)
        }
    }

    final class ObserverView: NSView {
        weak var coordinator: Coordinator?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var parent = superview
            while let current = parent {
                if let scroll = current as? NSScrollView { coordinator?.attach(scroll); return }
                parent = current.superview
            }
        }
    }
}

/// The floating pill that returns a scrolled-up reader to the newest message.
struct ChatJumpToLatestPill: View {
    let follow: ChatScrollFollow
    let jump: () -> Void
    var body: some View {
        EventButton(id: "NativeChatView.jump_to_latest", surface: "chat", action: jump) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                Text(follow.pillTitle).font(.system(size: 12, weight: .medium)).monospacedDigit()
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .foregroundStyle(DesignTokens.text)
            .background(DesignTokens.raised, in: Capsule())
            .overlay(Capsule().strokeBorder(DesignTokens.borderStrong))
            .shadow(color: DesignTokens.shadow.opacity(0.18), radius: 6, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(ChatQuietButtonStyle())
        .help("Jump to latest (⌘↓)")
        .accessibilityLabel(follow.pillAccessibilityLabel)
        .accessibilityHint("Scrolls to the newest message and follows new replies again")
    }
}
