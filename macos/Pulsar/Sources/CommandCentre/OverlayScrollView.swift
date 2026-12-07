import AppKit
import SwiftUI

/// Full-width content with a floating thumb. The overlay never reserves a gutter.
struct OverlayScrollView<Content: View>: View {
    @ViewBuilder var content: () -> Content
    /// Not observed here: publishing a scroll position must not rebuild the content. A lazy
    /// stack re-estimates its height on every rebuild, which moves the scroll frame and loops.
    @State private var scroll = OverlayScrollState()

    var body: some View {
        ScrollView {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(OverlayScrollProbe(state: scroll))
        }
        // Not .hidden: with a mouse that still shows bars, and SwiftUI then reserves width for one
        // this view removes, back and forth, when the content nearly fits.
        .scrollIndicators(.never)
        .onHover { scroll.hovering = $0 }
        .overlay(alignment: .topTrailing) { OverlayScrollThumb(scroll: scroll) }
    }
}

private struct OverlayScrollThumb: View {
    @ObservedObject var scroll: OverlayScrollState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var windowVisible = false

    var body: some View {
        GeometryReader { geometry in
            let thumb = scroll.thumb(in: geometry.size.height)
            if thumb.height > 0 {
                Capsule()
                    .fill(contrast == .increased ? DesignTokens.textPrimary : DesignTokens.textTertiary.opacity(0.55))
                    .frame(width: scroll.hovering ? 6 : 4, height: thumb.height)
                    .contentShape(Rectangle())
                    .offset(x: geometry.size.width - thumb.width - 2, y: thumb.minY)
                    .opacity(scroll.visible ? 1 : 0)
                    .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: DesignTokens.Motion.fast), value: scroll.visible)
                    .animation(reduceMotion || !windowVisible ? nil : .easeOut(duration: DesignTokens.Motion.fast), value: scroll.hovering)
                    .allowsHitTesting(scroll.visible)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { scroll.drag(translation: $0.translation.height, height: geometry.size.height) }
                        .onEnded { _ in scroll.endDrag() })
                    .accessibilityLabel("Scroll")
                    .accessibilityValue("\(Int(scroll.fraction * 100)) percent")
                    .accessibilityAdjustableAction { scroll.scroll(to: scroll.fraction + ($0 == .increment ? 0.1 : -0.1)) }
            }
        }
        .background(FlowWindowVisibility { windowVisible = $0 })
    }
}

@MainActor
final class OverlayScrollState: ObservableObject {
    @Published var hovering = false
    @Published private(set) var active = false
    @Published private(set) var dragging = false
    @Published private(set) var viewport: CGFloat = 0
    @Published private(set) var extent: CGFloat = 0
    @Published private(set) var offset: CGFloat = 0
    private(set) weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var hideTimer: Timer?
    private var dragStart: CGFloat?
    private var refreshQueued = false
    var visible: Bool { hovering || active || dragging }
    var fraction: CGFloat { extent > viewport ? min(1, max(0, offset / (extent - viewport))) : 0 }

    func thumb(in height: CGFloat) -> CGRect {
        guard extent > viewport, viewport > 0, height > 4 else { return .zero }
        let track = height - 4
        let length = min(track, max(24, track * viewport / extent))
        return CGRect(x: 0, y: 2 + fraction * (track - length), width: hovering ? 6 : 4, height: length)
    }

    func attach(_ view: NSScrollView) {
        guard scrollView !== view else { refresh(); return }
        stop()
        scrollView = view
        // Also enforce overlay style when the user's system preference is “Always”.
        view.scrollerStyle = .overlay
        view.hasVerticalScroller = false
        view.hasHorizontalScroller = false
        let clip = view.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        view.documentView?.postsFrameChangedNotifications = true
        for (name, object) in [(NSView.boundsDidChangeNotification, clip),
                               (NSView.frameDidChangeNotification, clip),
                               (NSView.frameDidChangeNotification, view.documentView)] {
            guard let object else { continue }
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            })
        }
        refresh()
    }

    private func scheduleRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self, weak view = scrollView] in
            guard let self else { return }
            self.refreshQueued = false
            guard let view, self.scrollView === view else { return }
            self.refresh()
        }
    }

    func refresh() {
        guard let view = scrollView, let document = view.documentView else { return }
        let clip = view.contentView.bounds
        let newOffset = document.isFlipped ? clip.minY : max(0, document.bounds.height - clip.maxY)
        if abs(newOffset - offset) > 0.1 { reveal() }
        if viewport != clip.height { viewport = clip.height }
        if extent != document.bounds.height { extent = document.bounds.height }
        if offset != newOffset { offset = newOffset }
    }

    private func reveal() {
        if !active { active = true }
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.active = false }
        }
    }

    func scroll(to fraction: CGFloat) {
        guard let view = scrollView, let document = view.documentView else { return }
        let distance = max(0, extent - viewport)
        let top = min(1, max(0, fraction)) * distance
        view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: document.isFlipped ? top : distance - top))
        view.reflectScrolledClipView(view.contentView)
        refresh()
    }

    func drag(translation: CGFloat, height: CGFloat) {
        if dragStart == nil { dragStart = fraction }
        if !dragging { dragging = true }
        let travel = height - 4 - thumb(in: height).height
        guard travel > 0 else { return }
        scroll(to: (dragStart ?? fraction) + translation / travel)
    }
    func endDrag() { dragStart = nil; dragging = false; reveal() }
    func stop() {
        hideTimer?.invalidate(); hideTimer = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        scrollView = nil
    }
    deinit {
        hideTimer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
    }
}

struct OverlayScrollProbe: NSViewRepresentable {
    let state: OverlayScrollState
    func makeNSView(context: Context) -> Probe { Probe(state: state) }
    func updateNSView(_ view: Probe, context: Context) { view.connect() }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.state.stop() }

    final class Probe: NSView {
        let state: OverlayScrollState
        init(state: OverlayScrollState) { self.state = state; super.init(frame: .zero) }
        /// Watches only: never takes a click or a scroll from the content it sits on.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); connect() }
        func connect() {
            // SwiftUI installs the representable before its enclosing scroll view.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let scroll = self.enclosingScrollView else { return }
                self.state.attach(scroll)
            }
        }
    }
}
