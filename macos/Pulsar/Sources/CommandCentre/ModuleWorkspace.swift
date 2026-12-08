import AppKit
import Combine
import QuartzCore
import SwiftUI

/// AppKit owns these frames. Asking SwiftUI for min/ideal/max sizes on every child
/// invalidation re-enters the enclosing native workspace's layout and size negotiation.
extension NSHostingView {
    static func frameSized(rootView: Content) -> NSHostingView<Content> {
        let host = FrameSizedHostingView(rootView: rootView)
        host.sizingOptions = []
        return host
    }
}

/// SwiftUI keeps invalidating a hidden NSHostingView even when native drawing is
/// suppressed. Defer its expensive render/layout entry until the owning window can
/// display it. The graph and native children stay retained; the latest model wins.
private final class FrameSizedHostingView<Content: View>: NSHostingView<Content> {
    private var renderedOnce = false
    private var observers: [NSObjectProtocol] = []
    private var canRender: Bool {
        guard let window else { return false }
        return !isHiddenOrHasHiddenAncestor && !NSApp.isHidden && window.isVisible
            && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
    override func layout() {
        // One initial pass preserves ordered-out preload and offscreen sizing.
        guard !renderedOnce || canRender else { return }
        renderedOnce = true
        super.layout()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        guard let window else { return }
        for (name, object) in [(NSWindow.didChangeOcclusionStateNotification, window as AnyObject),
                               (NSWindow.didDeminiaturizeNotification, window as AnyObject),
                               // A full-screen transition resizes the window while it moves Spaces; a pass
                               // skipped mid-transition must run at the final size.
                               (NSWindow.didEnterFullScreenNotification, window as AnyObject),
                               (NSWindow.didExitFullScreenNotification, window as AnyObject),
                               (NSApplication.didUnhideNotification, NSApp as AnyObject)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.canRender else { return }
                    self.needsLayout = true
                }
            })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

@MainActor
final class ModuleVisibility: ObservableObject {
    @Published var visible = true
    private(set) var presentationVisible = true
    let presentationChanged = PassthroughSubject<Bool, Never>()
    func setPresentationVisible(_ value: Bool) {
        guard presentationVisible != value else { return }
        presentationVisible = value; presentationChanged.send(value)
    }
}
private struct ModuleVisibilityKey: EnvironmentKey { static let defaultValue: ModuleVisibility? = nil }
extension EnvironmentValues {
    var moduleVisibility: ModuleVisibility? {
        get { self[ModuleVisibilityKey.self] }
        set { self[ModuleVisibilityKey.self] = newValue }
    }
}

/// Retain the live source and view state while suspending presentation invalidations
/// for an occluded module. Reopening publishes one catch-up update with the latest data.
@MainActor
final class WindowObservation<Source: ObservableObject>: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var source: Source
    private var subscription: AnyCancellable?
    private var active = true
    private var dirty = false
    private weak var visibility: ModuleVisibility?
    private var presentationSubscription: AnyCancellable?
    init(_ source: Source) { self.source = source; subscribe() }
    private func subscribe() {
        subscription = source.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.active { self.objectWillChange.send() }
                else { self.dirty = true }
            }
        }
    }
    func observe(_ source: Source, active: Bool, visibility: ModuleVisibility? = nil) {
        if self.source !== source {
            subscription?.cancel(); self.source = source; subscribe(); dirty = true
        }
        if self.visibility !== visibility {
            presentationSubscription?.cancel(); self.visibility = visibility
            presentationSubscription = visibility?.presentationChanged.sink { [weak self] visible in
                MainActor.assumeIsolated { self?.setActive(visible) }
            }
        }
        setActive(visibility?.presentationVisible ?? active)
    }
    private func setActive(_ active: Bool) {
        self.active = active
        if active && dirty {
            dirty = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.objectWillChange.send()
            }
        }
    }
}

@MainActor
@propertyWrapper
struct WindowObservedObject<Source: ObservableObject>: DynamicProperty {
    private let source: Source
    @Environment(\.webPanelVisible) private var visible
    @Environment(\.moduleVisibility) private var visibility
    @StateObject private var observation: WindowObservation<Source>
    init(wrappedValue source: Source) {
        self.source = source
        _observation = StateObject(wrappedValue: WindowObservation(source))
    }
    var wrappedValue: Source { source }
    mutating func update() { observation.observe(source, active: visible, visibility: visibility) }
}

struct ModuleHostedContent<Content: View>: View {
    @ObservedObject var visibility: ModuleVisibility
    let content: Content
    @State private var windowVisible = false
    var body: some View {
        content.foregroundStyle(DesignTokens.text).tint(DesignTokens.accentText).background(DesignTokens.surface).buttonStyle(SecondaryButtonStyle()).environment(\.webPanelVisible, visibility.visible && windowVisible)
            .environment(\.moduleVisibility, visibility)
            .allowsHitTesting(visibility.visible).accessibilityHidden(!visibility.visible)
            .background(FlowWindowVisibility { windowVisible = $0 })
            .transaction { if !windowVisible || !visibility.visible { $0.animation = nil; $0.disablesAnimations = true } }
    }
}

struct ModuleWorkspace: NSViewRepresentable {
    let store: ModuleLayoutStore
    var nav: ((NavRailPlacement) -> NSView)? = nil
    let content: (ModuleID, ModuleVisibility) -> NSView
    func makeNSView(context: Context) -> ModuleWorkspaceScrollView {
        ModuleWorkspaceScrollView(workspace: ModuleWorkspaceView(store: store, nav: nav, content: content))
    }
    func updateNSView(_ view: ModuleWorkspaceScrollView, context: Context) {
        _ = ThemeStore.shared.selected
        view.workspace.refreshColours()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ModuleWorkspaceScrollView, context: Context) -> CGSize? {
        // The native layout fills its proposal. Measuring the fitted sizes of its
        // independently hosted children feeds content changes back into window sizing.
        proposal.replacingUnspecifiedDimensions()
    }
}

/// Own the viewport independently from the document, keeping action areas usable on narrow windows.
@MainActor
final class ModuleWorkspaceScrollView: NSScrollView {
    let workspace: ModuleWorkspaceView
    init(workspace: ModuleWorkspaceView) {
        self.workspace = workspace
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        autohidesScrollers = true
        documentView = workspace
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        updateNarrowChrome()
        super.layout()
        updateDocumentSize()
    }
    /// In a narrow window the modules stack and scroll; the nav stays above them as a strip,
    /// clear of the window buttons. On the grid the workspace places it.
    func updateNarrowChrome() {
        let narrow = workspace.isNarrow(width: bounds.width)
        automaticallyAdjustsContentInsets = false
        let strip = workspace.narrowStripHeight
        let top: CGFloat = narrow ? (workspace.store.navShown ? strip : ModuleGridGeometry.windowButtons.height) : 0
        if contentInsets.top != top { contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0) }
        guard let nav = workspace.navHost else { return }
        if narrow {
            if nav.superview !== self { addSubview(nav) }
            nav.isHidden = !workspace.store.navShown
            workspace.navPlacement.strip = true
            workspace.navPlacement.leadingClearance = ModuleGridGeometry.windowButtons.width + 4
            workspace.navPlacement.topClearance = 0
            let frame = CGRect(x: 0, y: bounds.height - strip, width: bounds.width, height: strip)
            if nav.frame != frame { nav.frame = frame }
            workspace.placeNarrowWindowDrag(in: self, stripHeight: top)
        } else if nav.superview !== workspace {
            workspace.addSubview(nav, positioned: .below, relativeTo: nil)
        }
    }
    func updateDocumentSize() {
        let viewport = contentView.bounds.size
        let height = workspace.store.expanded == nil
            ? ModuleGeometry.contentHeight(layout: workspace.store.layout, width: viewport.width, viewportHeight: viewport.height)
            : viewport.height
        if workspace.isNarrow(width: viewport.width) != workspace.isNarrow { workspace.needsLayout = true }
        hasVerticalScroller = height > viewport.height
        let size = CGSize(width: viewport.width, height: height)
        if workspace.frame.size != size { workspace.setFrameSize(size) }
    }
}

/// The same native hosts remain mounted for the window lifetime. Moving a module changes
/// its frame only; neither NSHostingView nor WKWebView is rebuilt by the layout engine.
@MainActor
final class ModuleWorkspaceView: NSView {
    static let headerHeight: CGFloat = 32
    static let gutter: CGFloat = 8
    let store: ModuleLayoutStore
    private(set) var modules: [ModuleID: ModuleFrameView] = [:]
    private(set) var columnFrames: [CGRect] = []
    private var dividers: [ModuleDividerView] = []
    let emptyState: ModuleEmptyStateView
    private var dragColumns: [CGRect]?
    private var dragStrips = Set<Int>()
    /// A strip under the pointer at pickup stays inert until the pointer has left it.
    private var inertStrips = Set<Int>()
    /// Likewise the gap a header was picked up beside.
    private var inertGaps = Set<Int>()
    private static let gapReach: CGFloat = 14
    private let preview = ModuleDropPreview()
    private var lastExpanded: ModuleID?
    private var keyMonitor: Any?
    private var closeObserver: NSObjectProtocol?
    private var dragLink: CADisplayLink?
    var trackingDisplayRefresh: Bool { dragLink != nil }
    /// True while a header or grip is being dragged on the grid.
    var gridMoving: Bool { gridMove != nil }
    private var pendingPoint: CGPoint?
    private var pendingResize: (() -> Void)?
    private var pointerOffset = CGPoint.zero
    private var liftSize = CGSize.zero
    private let lift = ModuleLiftView()
    private(set) var keyboardMoving = false
    private var settling = false
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private(set) var previewTarget: ModuleSlot?
    private var lastArrangement: ModuleLayout?
    private var cursorLifted = false
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: Grid state
    /// The nav bar, hosted once for the window's lifetime like every module.
    let navHost: NSView?
    let navPlacement = NavRailPlacement()
    let navGrip: ModuleGripView
    private var resizeHandles: [ModuleResizeHandleView] = []
    private let topDrag = WindowDragView(), navDrag = WindowDragView(), narrowDrag = WindowDragView()
    /// The interface size; tests set it directly.
    var scale: Double = InterfaceScaleStore.shared.scale { didSet { if oldValue != scale { needsLayout = true; arrange(animated: false) } } }
    private var scaleWatch: AnyCancellable?
    private(set) var gridFrames: ModuleGridGeometry.Frames?
    /// A pointer move on the grid: nothing changes until the drop.
    private(set) var gridMove: (key: GridKey, origin: ModuleGrid, grab: (column: Int, row: Int), candidate: ModuleGrid?)?
    /// A keyboard move on the grid, from the arrangement at pickup.
    private(set) var gridKeyMove: (key: GridKey, origin: ModuleGrid)?
    private var gridResize: (key: GridKey, edges: ModuleGrid.Edges, origin: ModuleGrid, frames: ModuleGridGeometry.Frames)?
    var usesGrid: Bool { !isNarrow && store.layout.grid != nil }
    var narrowStripHeight: CGFloat { InterfaceScale.scaled(ModuleGridGeometry.stripHeight, by: scale) }

    init(store: ModuleLayoutStore, nav: ((NavRailPlacement) -> NSView)? = nil, content: (ModuleID, ModuleVisibility) -> NSView) {
        self.store = store
        emptyState = ModuleEmptyStateView(store: store)
        navGrip = ModuleGripView(key: .nav)
        navHost = nav?(navPlacement)
        super.init(frame: .zero)
        if let navHost { addSubview(navHost) }
        navGrip.toolTip = "Drag to move the navigation bar"
        addSubview(navGrip)
        for drag in [topDrag, navDrag] { drag.isHidden = true; addSubview(drag) }
        scaleWatch = InterfaceScaleStore.shared.$scale.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] value in
            MainActor.assumeIsolated { self?.scale = value }
        }
        wantsLayer = true
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("Module workspace")
        for id in ModuleID.allCases {
            let visibility = ModuleVisibility()
            let module = ModuleFrameView(id: id, visibility: visibility, content: content(id, visibility), store: store)
            modules[id] = module; addSubview(module)
        }
        emptyState.isHidden = true; addSubview(emptyState)
        preview.isHidden = true; addSubview(preview)
        lift.isHidden = true; addSubview(lift)
        store.moveRequested = { [weak self] id in self?.beginKeyboardMove(id) }
        store.changed = { [weak self] in self?.refresh() }
        store.undoManager = { [weak self] in self?.window?.undoManager }
        store.revealPresentation = { [weak self] id in
            guard let self, let window = self.window, window.isVisible, !window.isMiniaturized,
                  let module = self.modules[id] else { return false }
            self.layoutSubtreeIfNeeded()
            guard !module.isHidden, module.frame.width >= 120, module.frame.height >= 90 else { return false }
            self.scrollToVisible(module.frame)
            return true
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            if event.type == .keyDown, self.store.moving != nil || self.gridKeyMove != nil {
                return self.handleMoveKey(event) ? nil : event
            }
            if event.type == .keyDown, event.keyCode == 53, window.firstResponder is LiveMapInput.InputView { return event }
            if event.type == .keyDown, event.keyCode == 53, self.store.expanded != nil {
                self.store.expand(nil); return nil
            }
            if event.type == .leftMouseDown {
                let point = self.convert(event.locationInWindow, from: nil)
                if let id = self.modules.first(where: { !$0.value.isHidden && $0.value.frame.contains(point) })?.key { self.store.focused = id }
            }
            return event
        }
    }
    required init?(coder: NSCoder) { nil }
    deinit {
        dragLink?.invalidate()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }
    override func layout() { super.layout(); arrange(animated: false) }
    var isNarrow: Bool { isNarrow(width: bounds.width) }
    func isNarrow(width: CGFloat) -> Bool { ModuleGeometry.isNarrow(layout: store.layout, width: width) }
    func refresh() {
        (enclosingScrollView as? ModuleWorkspaceScrollView)?.updateDocumentSize()
        if store.moving == nil && gridMove == nil && gridKeyMove == nil && (!lift.isHidden || keyboardMoving) { resetMovePresentation() }
        let animate = (store.moving != nil || settling || store.switching || lastExpanded != store.expanded || (lastArrangement.map { $0.columns != store.layout.columns || $0.hidden != store.layout.hidden || $0.collapsed != store.layout.collapsed || $0.grid != store.layout.grid } ?? false)) && gridResize == nil && window?.isVisible == true && window?.occlusionState.contains(.visible) == true
        lastExpanded = store.expanded; lastArrangement = store.layout
        arrange(animated: animate)
    }
    private var renderedTheme: ColourTheme?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endMove(commit: false); resetMovePresentation() }
        window?.backgroundColor = DesignTokens.nativeColour(.surface)
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        if let window {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.endMove(commit: false); self?.resetMovePresentation() }
            }
        }
    }
    func refreshColours() {
        guard renderedTheme != ThemeStore.shared.selected else { return }
        renderedTheme = ThemeStore.shared.selected
        for module in modules.values {
            module.needsDisplay = true
            module.header.refreshColours()
        }
        dividers.forEach { $0.needsDisplay = true }
        preview.needsDisplay = true
        for label in emptyState.subviews.compactMap({ $0 as? NSTextField }) {
            label.textColor = DesignTokens.nativeColour(.textSecondary)
        }
        window?.backgroundColor = DesignTokens.nativeColour(.surface)
    }
    /// Pure geometry is shared by rendering, hit testing and regression tests.
    static func frames(layout: ModuleLayout, size: CGSize) -> (columns: [CGRect], modules: [ModuleID: CGRect]) {
        ModuleGeometry.frames(layout: layout, size: size)
    }

    private func arrange(animated: Bool) {
        let header = InterfaceScale.scaled(ModuleWorkspaceView.headerHeight, by: scale)
        for module in modules.values { module.headerHeight = header; module.header.scale = scale; module.header.showsCollapse = !usesGrid }
        if usesGrid { arrangeGrid(animated: animated); return }
        gridFrames = nil
        navGrip.isHidden = true; topDrag.isHidden = true; navDrag.isHidden = true
        resizeHandles.forEach { $0.isHidden = true }
        let geometry = ModuleGeometry.frames(layout: store.layout, size: bounds.size, columns: dragColumns)
        let presentation = ModuleGeometry.presentation(layout: store.layout, width: bounds.width)
        columnFrames = geometry.columns
        let full = bounds.insetBy(dx: 8, dy: 8)
        for (id, module) in modules {
            let shown = !store.layout.hidden.contains(id) && (store.expanded == nil || store.expanded == id)
            let appearing = module.isHidden && shown
            if module.isHidden == shown { module.isHidden = !shown }
            let collapsed = store.expanded == nil && presentation.collapsed.contains(id)
            module.setContentVisible(shown && !collapsed)
            module.header.update(collapsed: collapsed, expanded: store.expanded == id)
            // Whole pixels: a module on a fraction of one is resampled, and its text goes soft on 1x displays.
            if let exact = store.expanded == id ? full : geometry.modules[id] {
                place(module, at: onPixels(exact), animated: animated && shown && !(store.moving == id && !keyboardMoving), appearing: appearing)
            }
        }
        // Only when nothing is open is there space left to explain.
        emptyState.isHidden = store.expanded != nil || store.moving != nil || presentation.hasOpenModule
        if !emptyState.isHidden {
            let shown = ModuleID.allCases.filter { !presentation.hidden.contains($0) }
            let top = shown.compactMap { geometry.modules[$0]?.maxY }.max().map { $0 + Self.gutter } ?? full.minY
            let frame = CGRect(x: full.minX, y: top, width: full.width, height: max(0, full.maxY - top))
            if emptyState.frame != frame { emptyState.frame = frame }
            emptyState.update(presentation.columns.flatMap { $0 }, collapsed: !shown.isEmpty)
        }
        rebuildDividers(geometry.modules)
        if !lift.isHidden { addSubview(lift, positioned: .above, relativeTo: nil) }
    }
    private func place(_ module: NSView, at destination: CGRect, animated: Bool, appearing: Bool) {
        guard module.frame != destination else { return }
        let oldPosition = module.layer?.presentation()?.position ?? module.layer?.position
        let oldBounds = module.layer?.presentation()?.bounds ?? module.layer?.bounds
        module.frame = destination
        guard animated, let layer = module.layer else { return }
        if reduceMotion && appearing {
            // Reduce Motion: it is simply there.
        } else if reduceMotion || appearing {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = appearing ? 0 : 0.65; fade.toValue = 1; fade.duration = 0.12
            layer.add(fade, forKey: "reflowFade")
        } else {
            for (key, from, to) in [("position", oldPosition.map { NSValue(point: $0) }, NSValue(point: layer.position)),
                                     ("bounds", oldBounds.map { NSValue(rect: $0) }, NSValue(rect: layer.bounds))] {
                let spring = CASpringAnimation(keyPath: key)
                spring.mass = 1; spring.stiffness = 300; spring.damping = 32
                spring.fromValue = from; spring.toValue = to; spring.duration = spring.settlingDuration
                layer.add(spring, forKey: "reflow." + key)
            }
        }
    }

    // MARK: Grid

    /// The space modules share when one is expanded: the window less the nav and its gutter.
    private func contentArea(_ frames: ModuleGridGeometry.Frames, grid: ModuleGrid) -> CGRect {
        let gutter = InterfaceScale.scaled(ModuleGridGeometry.gutter, by: scale)
        var area = CGRect(x: gutter, y: frames.topInset, width: bounds.width - gutter * 2, height: bounds.height - frames.topInset - gutter)
        guard !grid.navHidden, let nav = frames.items[.nav], let rect = grid[.nav] else { return area }
        if grid.navIsStrip {
            if rect.row == 0 { area.origin.y = nav.maxY + gutter; area.size.height = bounds.height - area.minY - gutter }
            else if rect.maxRow == GridRect.size { area.size.height = nav.minY - gutter - area.minY }
        } else if rect.column == 0 {
            area.origin.x = nav.maxX + gutter; area.size.width = bounds.width - area.minX - gutter
        } else if rect.maxColumn == GridRect.size {
            area.size.width = nav.minX - gutter - area.minX
        }
        return area
    }
    private func arrangeGrid(animated: Bool) {
        guard let grid = store.layout.grid else { return }
        let hidden = store.layout.hidden
        let frames = ModuleGridGeometry.frames(grid: grid, hidden: hidden, size: bounds.size, scale: scale)
        gridFrames = frames
        dividers.forEach { $0.isHidden = true }
        let area = contentArea(frames, grid: grid)
        // The nav: a dark rail or strip meeting the window edges, clear of the window buttons.
        let nav = onPixels(frames.items[.nav] ?? .zero)
        let navShown = !grid.navHidden
        let buttons = ModuleGridGeometry.windowButtons
        if let navHost {
            if navHost.superview !== self { addSubview(navHost, positioned: .below, relativeTo: nil) }
            navHost.isHidden = !navShown
            if navHost.frame != nav { navHost.frame = nav }
        }
        let strip = grid.navIsStrip
        let underButtons = nav.minX < buttons.width && nav.minY < buttons.height
        if navPlacement.strip != strip { navPlacement.strip = strip }
        let topClearance: CGFloat = strip ? 0 : (nav.minY < 1 ? (underButtons ? buttons.height + 8 : 12) : 0)
        let leadingClearance: CGFloat = strip && underButtons ? buttons.width + 4 : 0
        if navPlacement.topClearance != topClearance { navPlacement.topClearance = topClearance }
        if navPlacement.leadingClearance != leadingClearance { navPlacement.leadingClearance = leadingClearance }
        let grip = NavRailPlacement.gripLength
        navGrip.isHidden = !navShown || store.expanded != nil
        navGrip.frame = strip ? CGRect(x: nav.maxX - grip, y: nav.minY, width: grip, height: nav.height)
                              : CGRect(x: nav.minX, y: nav.maxY - grip, width: nav.width, height: grip)
        navGrip.vertical = !strip
        // Empty space above the grid, and the rail's top band, move the window.
        if frames.topInset >= buttons.height - 1 {
            topDrag.isHidden = false
            topDrag.frame = CGRect(x: 0, y: 0, width: bounds.width, height: frames.topInset)
        } else { topDrag.isHidden = true }
        if navShown, !strip, topClearance > 0 {
            navDrag.isHidden = false
            navDrag.frame = CGRect(x: nav.minX, y: 0, width: nav.width, height: topClearance)
        } else if navShown, strip, leadingClearance > 0 {
            navDrag.isHidden = false
            navDrag.frame = CGRect(x: nav.minX, y: nav.minY, width: leadingClearance, height: nav.height)
        } else { navDrag.isHidden = true }
        for (id, module) in modules {
            let shown = !hidden.contains(id) && (store.expanded == nil || store.expanded == id)
            let appearing = module.isHidden && shown
            if module.isHidden == shown { module.isHidden = !shown }
            module.setContentVisible(shown)
            module.header.update(collapsed: false, expanded: store.expanded == id)
            let exact = store.expanded == id ? area : frames.items[.module(id)] ?? .zero
            place(module, at: onPixels(exact), animated: animated && shown && gridMove?.key != .module(id), appearing: appearing)
        }
        let anyShown = ModuleID.allCases.contains { !hidden.contains($0) }
        emptyState.isHidden = store.expanded != nil || gridMove != nil || anyShown
        if !emptyState.isHidden {
            if emptyState.frame != area { emptyState.frame = area }
            emptyState.update(ModuleID.allCases, collapsed: false)
        }
        rebuildResizeHandles(frames, grid: grid)
        for view in [topDrag, navDrag] { addSubview(view, positioned: .above, relativeTo: nil) }
        addSubview(navGrip, positioned: .above, relativeTo: nil)
        if !preview.isHidden { addSubview(preview, positioned: .above, relativeTo: nil) }
        if !lift.isHidden { addSubview(lift, positioned: .above, relativeTo: nil) }
    }
    /// Edges and corners of every shown item. The nav only resizes along its length.
    private func rebuildResizeHandles(_ frames: ModuleGridGeometry.Frames, grid: ModuleGrid) {
        var specs: [(GridKey, ModuleGrid.Edges, CGRect)] = []
        if store.expanded == nil && gridMove == nil && gridKeyMove == nil {
            let t: CGFloat = max(6, InterfaceScale.scaled(ModuleGridGeometry.gutter, by: scale)), c: CGFloat = 14
            for key in grid.shownKeys(hidden: store.layout.hidden) {
                guard let f = frames.items[key] else { continue }
                var edges: [(ModuleGrid.Edges, CGRect)] = []
                let vertical = key != .nav || !grid.navIsStrip, horizontal = key != .nav || grid.navIsStrip
                if horizontal {
                    edges.append((.left, CGRect(x: f.minX - t / 2, y: f.minY + c, width: t, height: max(0, f.height - c * 2))))
                    edges.append((.right, CGRect(x: f.maxX - t / 2, y: f.minY + c, width: t, height: max(0, f.height - c * 2))))
                }
                if vertical {
                    edges.append((.top, CGRect(x: f.minX + c, y: f.minY - t / 2, width: max(0, f.width - c * 2), height: t)))
                    edges.append((.bottom, CGRect(x: f.minX + c, y: f.maxY - t / 2, width: max(0, f.width - c * 2), height: t)))
                }
                if key != .nav {
                    let corners: [(ModuleGrid.Edges, CGFloat, CGFloat)] = [([.top, .left], f.minX, f.minY), ([.top, .right], f.maxX, f.minY),
                                                                           ([.bottom, .left], f.minX, f.maxY), ([.bottom, .right], f.maxX, f.maxY)]
                    for (corner, x, y) in corners {
                        edges.append((corner, CGRect(x: x - c / 2, y: y - c / 2, width: c, height: c)))
                    }
                }
                // Edges on the window's own border only shrink inward; keep them inside the view.
                specs += edges.map { (key, $0.0, $0.1.intersection(bounds)) }.filter { !$0.2.isEmpty }
            }
        }
        while resizeHandles.count < specs.count {
            let handle = ModuleResizeHandleView(workspace: self); resizeHandles.append(handle); addSubview(handle)
        }
        for (index, handle) in resizeHandles.enumerated() {
            handle.isHidden = index >= specs.count
            guard index < specs.count else { continue }
            handle.key = specs[index].0; handle.edges = specs[index].1
            if handle.frame != specs[index].2 { handle.frame = specs[index].2; window?.invalidateCursorRects(for: handle) }
            addSubview(handle, positioned: .above, relativeTo: nil)
        }
    }
    func beginGridResize(_ key: GridKey, edges: ModuleGrid.Edges) {
        guard let grid = store.layout.grid, let frames = gridFrames else { return }
        endMove(commit: false)
        gridResize = (key, edges, grid, frames)
    }
    func dragGridResize(to point: CGPoint) {
        guard let resize = gridResize else { return }
        let gutter = InterfaceScale.scaled(ModuleGridGeometry.gutter, by: scale)
        let column = ModuleGridGeometry.line(near: point.x, lines: resize.frames.columnLines, gutter: gutter)
        let row = ModuleGridGeometry.line(near: point.y, lines: resize.frames.rowLines, gutter: gutter)
        let next = resize.origin.resizing(resize.key, edges: resize.edges, toColumnLine: column, rowLine: row, hidden: store.layout.hidden)
        queueResize { [weak self] in self?.store.setGrid(next, persist: false) }
    }
    func endGridResize() {
        guard let resize = gridResize else { return }
        let update = pendingResize; pendingResize = nil; update?()
        stopTracking()
        gridResize = nil
        store.commitGrid(from: resize.origin, undoManager: window?.undoManager, name: "Resize module")
        arrange(animated: false)
    }
    /// Pointer move on the grid. Over free cells the item moves there; over another item the
    /// two swap; anywhere else the drop is refused and the item stays.
    private func beginGridMove(_ key: GridKey, at point: CGPoint) {
        guard let grid = store.layout.grid, let frames = gridFrames, let rect = grid[key], store.expanded == nil else { return }
        let view: NSView? = key == .nav ? navHost : key.module.flatMap { modules[$0] }
        guard let view else { return }
        if let id = key.module { store.focused = id }
        let cell = ModuleGridGeometry.cell(at: point, frames: frames)
        gridMove = (key, grid, (cell.column - rect.column, cell.row - rect.row), nil)
        keyboardMoving = false
        if window?.isVisible == true, (window?.alphaValue ?? 0) > 0 { NSCursor.closedHand.push(); cursorLifted = true }
        view.layoutSubtreeIfNeeded()
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = NSImage(size: view.bounds.size); image.addRepresentation(bitmap)
            lift.image = image
        }
        liftSize = view.frame.size
        pointerOffset = CGPoint(x: point.x - view.frame.minX, y: point.y - view.frame.minY)
        lift.frame = view.frame.insetBy(dx: -ModuleLiftView.padding, dy: -ModuleLiftView.padding)
        lift.isHidden = false; view.alphaValue = 0.25
        rebuildResizeHandles(frames, grid: grid)
        addSubview(lift, positioned: .above, relativeTo: nil)
        window?.makeFirstResponder(self)
        let link = displayLink(target: self, selector: #selector(dragFrame(_:)))
        link.add(to: .main, forMode: .common); dragLink = link
    }
    private func flushGridMove(_ point: CGPoint) {
        guard var move = gridMove, let frames = gridFrames else { return }
        lift.frame.origin = CGPoint(x: point.x - pointerOffset.x - ModuleLiftView.padding, y: point.y - pointerOffset.y - ModuleLiftView.padding)
        let hidden = store.layout.hidden
        let over = move.origin.shownKeys(hidden: hidden).first { $0 != move.key && frames.items[$0]?.contains(point) == true }
        if let over {
            move.candidate = move.origin.swapping(move.key, with: over, hidden: hidden)
        } else {
            let cell = ModuleGridGeometry.cell(at: point, frames: frames)
            move.candidate = move.origin.moving(move.key, toColumn: cell.column - move.grab.column, row: cell.row - move.grab.row, hidden: hidden)
        }
        gridMove = move
        let target = (move.candidate ?? move.origin)[move.key]!
        let shown = ModuleGridGeometry.frames(grid: move.candidate ?? move.origin, hidden: hidden, size: bounds.size, scale: scale)
        preview.blocked = move.candidate == nil
        preview.marksGap = false; preview.fillsSlot = true
        preview.frame = onPixels(shown.items[move.key] ?? frames.items[move.key] ?? .zero)
        preview.isHidden = false
        previewTarget = ModuleSlot(column: target.column, index: target.row)
        addSubview(preview, positioned: .above, relativeTo: nil)
        addSubview(lift, positioned: .above, relativeTo: nil)
    }
    private func endGridMove(commit: Bool) {
        guard let move = gridMove else { return }
        stopTracking()
        if cursorLifted { NSCursor.pop(); cursorLifted = false }
        lift.isHidden = true; lift.image = nil
        navHost?.alphaValue = 1; modules.values.forEach { $0.alphaValue = 1; $0.header.cancelTracking() }
        navGrip.cancelTracking()
        preview.isHidden = true; preview.blocked = false; previewTarget = nil
        gridMove = nil
        if commit, let candidate = move.candidate, candidate != move.origin {
            store.setGrid(candidate, persist: false)
            store.commitGrid(from: move.origin, undoManager: window?.undoManager, name: "Move module")
        }
        arrange(animated: true)
        let element: Any = move.key.module.flatMap { modules[$0]?.header } ?? self
        NSAccessibility.post(element: element, notification: .layoutChanged)
    }
    /// Arrow keys move one cell, or swap with the item in the way. Return drops, Escape cancels.
    private func handleGridMoveKey(_ event: NSEvent) -> Bool {
        guard let move = gridKeyMove else { return false }
        switch event.keyCode {
        case 53:
            store.restoreGrid(move.origin); gridKeyMove = nil; preview.isHidden = true; arrange(animated: true)
        case 36, 76:
            gridKeyMove = nil; preview.isHidden = true
            store.commitGrid(from: move.origin, undoManager: window?.undoManager, name: "Move module")
            arrange(animated: true)
        case 123, 124, 125, 126:
            guard let grid = store.layout.grid, let rect = grid[move.key] else { return true }
            let delta: (Int, Int) = [123: (-1, 0), 124: (1, 0), 125: (0, 1), 126: (0, -1)][event.keyCode]!
            let hidden = store.layout.hidden
            var next = grid.moving(move.key, toColumn: rect.column + delta.0, row: rect.row + delta.1, hidden: hidden)
            if next == nil || next == grid {
                // The cell beyond this item's edge in that direction.
                let column = delta.0 < 0 ? rect.column - 1 : delta.0 > 0 ? rect.maxColumn : rect.column
                let row = delta.1 < 0 ? rect.row - 1 : delta.1 > 0 ? rect.maxRow : rect.row
                if let other = grid.occupant(column: column, row: row, hidden: hidden, except: move.key) {
                    next = grid.swapping(move.key, with: other, hidden: hidden)
                }
            }
            if let next { store.setGrid(next, persist: false) }
            updateGridKeyPreview()
            if let rect = store.layout.grid?[move.key] {
                announce("\(move.key.title), column \(rect.column + 1), row \(rect.row + 1), \(rect.columnSpan) by \(rect.rowSpan)")
            }
        default: return false
        }
        return true
    }
    private func updateGridKeyPreview() {
        guard let move = gridKeyMove, let frames = gridFrames, let frame = frames.items[move.key] else { preview.isHidden = true; return }
        preview.blocked = false; preview.marksGap = false; preview.fillsSlot = false
        preview.frame = onPixels(frame); preview.isHidden = false
        addSubview(preview, positioned: .above, relativeTo: nil)
    }
    /// A narrow window's nav strip moves the window from the space before its first item.
    func placeNarrowWindowDrag(in scrollView: NSScrollView, stripHeight: CGFloat) {
        if narrowDrag.superview !== scrollView { scrollView.addSubview(narrowDrag) }
        narrowDrag.frame = CGRect(x: 0, y: scrollView.bounds.height - stripHeight, width: ModuleGridGeometry.windowButtons.width + 4, height: stripHeight)
    }
    private func onPixels(_ rect: CGRect) -> CGRect {
        let scale = window?.backingScaleFactor ?? 1
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        return CGRect(x: snap(rect.minX), y: snap(rect.minY), width: snap(rect.maxX) - snap(rect.minX), height: snap(rect.maxY) - snap(rect.minY))
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        arrange(animated: false)
    }
    private func rebuildDividers(_ frames: [ModuleID: CGRect]) {
        // Reuse tracking views too: replacing a divider while mouseDragged is active
        // would interrupt native tracking and introduce work on every frame.
        var specs: [(CGRect, ModuleDividerView.Kind)] = []
        if store.expanded == nil && !isNarrow {
            for (boundary, column) in store.layout.activeColumns.dropLast().enumerated() where dragColumns == nil {
                let col = columnFrames[column]
                specs.append((CGRect(x: col.maxX, y: 8, width: Self.gutter, height: max(0, bounds.height - 16)), .columns(boundary)))
            }
            for column in store.layout.columns {
                let ids = column.filter { frames[$0] != nil }
                for pair in zip(ids, ids.dropFirst()) {
                    guard !store.layout.collapsed.contains(pair.0), !store.layout.collapsed.contains(pair.1),
                          let a = frames[pair.0], let b = frames[pair.1] else { continue }
                    specs.append((CGRect(x: a.minX, y: a.maxY, width: a.width, height: Self.gutter), .rows(pair.0, pair.1, a.height, b.height)))
                }
            }
        }
        while dividers.count < specs.count {
            let divider = ModuleDividerView(workspace: self); dividers.append(divider); addSubview(divider)
        }
        for (index, divider) in dividers.enumerated() {
            divider.isHidden = index >= specs.count
            if index < specs.count {
                if divider.frame != specs[index].0 { divider.frame = specs[index].0 }
                divider.kind = specs[index].1
            }
        }
    }
    /// Width shared by the open columns, without insets and gutters.
    var columnSpace: CGFloat { max(1, bounds.width - 16 - Self.gutter * CGFloat(max(0, store.layout.activeColumns.count - 1))) }
    func resizeColumns(_ boundary: Int, delta: Double, initial: [Double]) {
        if store.layout.activeColumns.count == store.layout.columns.count {
            store.resizeColumns(boundary, delta: delta, initial: initial, minimumFraction: 180 / columnSpace)
        } else {
            store.resizeFilled(boundary, delta: delta, initial: initial, minimumFraction: 180 / columnSpace)
        }
    }
    /// The only pointer hit test: pure model geometry, independent of presentation layers.
    func dropTarget(at point: CGPoint) -> ModuleSlot? {
        guard store.expanded == nil else { return nil }
        let drag = ModuleGeometry.dragColumns(layout: store.layout, size: bounds.size)
        return store.layout.slot(for: store.moving ?? store.focused, at: point, size: bounds.size,
                                 columns: dragColumns ?? drag.columns,
                                 strips: dragColumns == nil ? drag.strips : dragStrips.subtracting(inertStrips))
    }
    var previewFrame: CGRect? { preview.isHidden ? nil : preview.frame }

    func beginPointerMove(_ id: ModuleID, at point: CGPoint) {
        if usesGrid { beginGridMove(.module(id), at: point); return }
        guard let module = modules[id], store.beginMove(id) else { return }
        keyboardMoving = false
        if !isNarrow {
            let drag = ModuleGeometry.dragColumns(layout: store.layout, size: bounds.size)
            dragColumns = drag.columns; dragStrips = drag.strips
            inertStrips = drag.strips.filter { drag.columns[$0].contains(point) }
            inertGaps = Set(gaps.filter { $0.zone.contains(point) }.map(\.boundary))
            arrange(animated: false)
        }
        if window?.isVisible == true, (window?.alphaValue ?? 0) > 0 { NSCursor.closedHand.push(); cursorLifted = true }
        module.layoutSubtreeIfNeeded()
        if let bitmap = module.bitmapImageRepForCachingDisplay(in: module.bounds) {
            module.cacheDisplay(in: module.bounds, to: bitmap)
            let image = NSImage(size: module.bounds.size); image.addRepresentation(bitmap)
            lift.image = image
        }
        liftSize = module.frame.size
        pointerOffset = CGPoint(x: point.x - module.frame.minX, y: point.y - module.frame.minY)
        lift.frame = module.frame.insetBy(dx: -module.frame.width * 0.015, dy: -module.frame.height * 0.015).insetBy(dx: -ModuleLiftView.padding, dy: -ModuleLiftView.padding)
        lift.isHidden = false; module.alphaValue = 0
        addSubview(lift, positioned: .above, relativeTo: nil)
        updateLandingPreview()
        window?.makeFirstResponder(self)
        let link = displayLink(target: self, selector: #selector(dragFrame(_:)))
        link.add(to: .main, forMode: .common); dragLink = link
    }
    func queuePointerMove(to point: CGPoint) { guard store.moving != nil || gridMove != nil else { return }; pendingPoint = point }
    /// The nav's grip starts a move like a module header does.
    func beginNavMove(at point: CGPoint) { if usesGrid { beginGridMove(.nav, at: point) } }
    @objc private func dragFrame(_ link: CADisplayLink) {
        flushPointerMove()
        let resize = pendingResize; pendingResize = nil; resize?()
    }
    func queueResize(_ update: @escaping () -> Void) {
        pendingResize = update
        if dragLink == nil {
            let link = displayLink(target: self, selector: #selector(dragFrame(_:)))
            link.add(to: .main, forMode: .common); dragLink = link
        }
    }
    func finishResize() {
        let update = pendingResize; pendingResize = nil; update?()
        stopTracking(); store.persist()
    }
    private func stopTracking() {
        dragLink?.invalidate(); dragLink = nil; pendingPoint = nil; pendingResize = nil
    }
    private func resetMovePresentation() {
        stopTracking()
        if cursorLifted { NSCursor.pop(); cursorLifted = false }
        lift.isHidden = true; lift.image = nil
        modules.values.forEach { $0.alphaValue = 1; $0.header.cancelTracking() }
        navHost?.alphaValue = 1; navGrip.cancelTracking()
        preview.isHidden = true; preview.blocked = false; previewTarget = nil; keyboardMoving = false
        gridMove = nil
        endDragColumns()
    }
    private func endDragColumns() { dragColumns = nil; dragStrips = []; inertStrips = []; inertGaps = [] }
    /// Gaps of the arrangement at pickup: its columns don't move while dragging.
    private var gaps: [ModuleLayout.Gap] {
        guard let dragColumns, let origin = store.moveOrigin else { return [] }
        return origin.newColumnGaps(size: bounds.size, columns: dragColumns, reach: Self.gapReach)
    }
    /// Coalesce high-rate mouse events to one geometry update per display refresh.
    func flushPointerMove() {
        if gridMove != nil, let point = pendingPoint { pendingPoint = nil; flushGridMove(point); return }
        guard let point = pendingPoint, let id = store.moving else { return }
        pendingPoint = nil
        lift.frame.origin = CGPoint(x: point.x - pointerOffset.x - liftSize.width * 0.015 - ModuleLiftView.padding,
                                    y: point.y - pointerOffset.y - liftSize.height * 0.015 - ModuleLiftView.padding)
        inertStrips = inertStrips.filter { dragColumns?[$0].contains(point) == true }
        let gaps = gaps
        inertGaps = inertGaps.filter { boundary in gaps.contains { $0.boundary == boundary && $0.zone.contains(point) } }
        let overStrip = dragStrips.contains { dragColumns?[$0].contains(point) == true }
        if !overStrip, bounds.contains(point), let gap = gaps.first(where: { $0.zone.contains(point) && !inertGaps.contains($0.boundary) }) {
            store.previewNewColumn(gap.boundary)
            updateLandingPreview()
            return
        }
        // An inert strip must not catch the pointer through its column rectangle either.
        let columns = dragColumns.map { all in all.indices.map { inertStrips.contains($0) ? CGRect.null : all[$0] } }
        if let slot = store.layout.slot(for: id, at: point, size: bounds.size, columns: columns,
                                        strips: dragStrips.subtracting(inertStrips)) { store.previewMove(to: slot) }
        updateLandingPreview()
    }
    private func updateLandingPreview() {
        if let boundary = store.newColumn, let origin = store.moveOrigin,
           let gap = origin.newColumnGaps(size: bounds.size, columns: dragColumns ?? columnFrames, reach: 0).first(where: { $0.boundary == boundary }) {
            preview.marksGap = true
            preview.frame = onPixels(gap.marker); preview.isHidden = false; previewTarget = nil
            addSubview(preview, positioned: .above, relativeTo: nil)
            if !lift.isHidden { addSubview(lift, positioned: .above, relativeTo: nil) }
            return
        }
        preview.marksGap = false
        guard let id = store.moving,
              let frame = ModuleGeometry.frames(layout: store.layout, size: bounds.size, columns: dragColumns).modules[id] else { return }
        preview.fillsSlot = !keyboardMoving
        preview.frame = onPixels(frame); preview.isHidden = false
        if let location = store.layout.location(id) { previewTarget = ModuleSlot(column: location.column, index: location.index) }
    }
    func endPointerMove(at point: CGPoint) {
        queuePointerMove(to: point); flushPointerMove()
        if gridMove != nil { endGridMove(commit: bounds.contains(point)); return }
        endMove(commit: bounds.contains(point))
    }
    func endMove(commit: Bool) {
        if gridMove != nil { endGridMove(commit: commit); return }
        if let move = gridKeyMove {
            gridKeyMove = nil; preview.isHidden = true
            if commit { store.commitGrid(from: move.origin, undoManager: window?.undoManager, name: "Move module") } else { store.restoreGrid(move.origin) }
            return
        }
        guard let id = store.moving else { return }
        stopTracking(); endDragColumns()
        modules[id]?.header.cancelTracking()
        if cursorLifted { NSCursor.pop(); cursorLifted = false }
        settling = true
        // Animate the retained module from the lifted position into the model's slot.
        if !keyboardMoving, let module = modules[id] { module.layer?.removeAllAnimations(); module.frame = lift.frame.insetBy(dx: ModuleLiftView.padding, dy: ModuleLiftView.padding) }
        lift.isHidden = true; lift.image = nil
        modules[id]?.alphaValue = 1
        preview.isHidden = true; previewTarget = nil
        if commit { store.finishMove(undoManager: window?.undoManager) } else { store.cancelMove() }
        arrange(animated: true); settling = false; keyboardMoving = false
        NSAccessibility.post(element: modules[id]?.header ?? self, notification: .layoutChanged)
    }
    func beginKeyboardMove(_ id: ModuleID) {
        if usesGrid {
            guard let grid = store.layout.grid, !store.layout.hidden.contains(id), store.expanded == nil, gridMove == nil else { return }
            store.focused = id
            gridKeyMove = (.module(id), grid); keyboardMoving = true
            arrange(animated: false); updateGridKeyPreview(); window?.makeFirstResponder(self)
            announce("Moving \(id.title). Use arrow keys, Return to drop, Escape to cancel.")
            return
        }
        guard store.beginMove(id) else { return }
        keyboardMoving = true; updateLandingPreview(); window?.makeFirstResponder(self)
        announce("Moving \(id.title). Use arrow keys, Return to drop, Escape to cancel.")
    }
    private func announce(_ message: String) {
        setAccessibilityValue(message)
        NSAccessibility.post(element: NSApp!, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    private func handleMoveKey(_ event: NSEvent) -> Bool {
        if gridKeyMove != nil { return handleGridMoveKey(event) }
        switch event.keyCode {
        case 53: endMove(commit: false)
        case 36, 76: endMove(commit: true)
        case 123, 124, 125, 126:
            guard keyboardMoving else { return true }
            let directions: [UInt16: ModuleMoveDirection] = [123: .left, 124: .right, 125: .down, 126: .up]
            store.moveByKeyboard(directions[event.keyCode]!)
            updateLandingPreview()
            if let id = store.moving, store.newColumn != nil { announce("\(id.title), new column"); return true }
            if let id = store.moving, let location = store.layout.location(id) {
                announce("\(id.title), column \(location.column + 1), row \(location.index + 1)")
            }
        default: return false
        }
        return true
    }
    override func cancelOperation(_ sender: Any?) {
        if store.moving != nil || gridMove != nil || gridKeyMove != nil { endMove(commit: false) } else { store.expand(nil) }
    }
    /// Keep native text editors' undo chains intact. After a module drop the workspace
    /// owns focus, so Command-Z also works in menu-bar-only app configurations.
    private func handleUndoKey(_ event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.contains(.command),
              !event.modifierFlags.contains(.option), !event.modifierFlags.contains(.control),
              event.charactersIgnoringModifiers?.lowercased() == "z", let undo = window?.undoManager else { return false }
        if event.modifierFlags.contains(.shift) {
            guard undo.canRedo else { return false }; undo.redo()
        } else {
            guard undo.canUndo else { return false }; undo.undo()
        }
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleUndoKey(event) || super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if handleUndoKey(event) { return }
        if store.moving != nil || gridKeyMove != nil, handleMoveKey(event) { return }
        if event.keyCode == 53 { store.expand(nil) } else { super.keyDown(with: event) }
    }

}

/// With nothing open, the workspace lists every module to bring back.
@MainActor
final class ModuleEmptyStateView: NSView {
    private let store: ModuleLayoutStore
    private var ids: [ModuleID]?
    private var collapsed = false
    private var rows: [NSView] = []
    override var isFlipped: Bool { true }
    init(store: ModuleLayoutStore) {
        self.store = store
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        let sizes = rows.map { $0.intrinsicContentSize }
        let height = sizes.reduce(0) { $0 + max(22, $1.height) } + CGFloat(max(0, rows.count - 1)) * 12
        var y = max(12, (bounds.height - height) / 2)
        for (row, ideal) in zip(rows, sizes) {
            let width = min(max(0, bounds.width - 24), max(0, ideal.width))
            let frame = CGRect(x: (bounds.width - width) / 2, y: y, width: width, height: max(22, ideal.height))
            if row.frame != frame { row.frame = frame }
            y += frame.height + 12
        }
    }
    private func append(_ row: NSView) { rows.append(row); addSubview(row) }
    func update(_ ids: [ModuleID], collapsed: Bool) {
        guard self.ids != ids || self.collapsed != collapsed else { return }
        self.ids = ids; self.collapsed = collapsed
        needsLayout = true
        rows.forEach { $0.removeFromSuperview() }; rows = []
        let label = NSTextField(labelWithString: collapsed ? "Collapsed or hidden modules" : "All modules are hidden")
        label.alignment = .center; label.textColor = DesignTokens.nativeColour(.textSecondary)
        append(label)
        for id in ids {
            let button = NSButton(title: "Restore " + id.title, target: self, action: #selector(restoreModule(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
            append(button)
        }
        append(NSButton(title: "Restore Default layout", target: self, action: #selector(restoreDefault)))
    }
    @objc private func restoreModule(_ sender: NSButton) {
        if let id = sender.identifier.flatMap({ ModuleID(rawValue: $0.rawValue) }) { store.reveal(id) }
    }
    @objc private func restoreDefault() { store.reset() }
}

/// Draw the shadow inside a padded overlay so offscreen cacheDisplay and the live
/// compositor show the same lift. The captured content never runs a second view graph.
private final class ModuleLiftView: NSView {
    static let padding: CGFloat = 26
    var image: NSImage? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let card = bounds.insetBy(dx: Self.padding, dy: Self.padding)
        let path = NSBezierPath(roundedRect: card, xRadius: 8, yRadius: 8)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = DesignTokens.nativeColour(.shadow).withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 18; shadow.shadowOffset = CGSize(width: 0, height: -6)
        shadow.set(); DesignTokens.nativeColour(.surface).setFill(); path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState(); path.addClip()
        image?.draw(in: card, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class ModuleDropPreview: NSView {
    var fillsSlot = true { didSet { if oldValue != fillsSlot { needsDisplay = true } } }
    /// The drop would overlap: shown in the danger colour and refused on release.
    var blocked = false { didSet { if oldValue != blocked { needsDisplay = true } } }
    /// A solid bar where a new column would open.
    var marksGap = false { didSet { if oldValue != marksGap { needsDisplay = true } } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        if marksGap {
            DesignTokens.nativeColour(.accent).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 2, yRadius: bounds.width / 2).fill()
            return
        }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        if blocked {
            DesignTokens.nativeColour(.danger).setStroke(); path.lineWidth = 2
            path.setLineDash([6, 4], count: 2, phase: 0); path.stroke()
            return
        }
        DesignTokens.nativeColour(.accentTint).setFill()
        if fillsSlot { path.fill() }
        DesignTokens.nativeColour(.accent).setStroke(); path.lineWidth = 2; path.stroke()
    }
}

@MainActor
final class ModuleFrameView: NSView {
    let content: NSView
    let header: ModuleHeaderView
    let visibility: ModuleVisibility
    private let eventID: ModuleID
    private var windowShown = true
    private let windowVisibility = FlowWindowVisibility.Probe(changed: { _ in })
    /// The header's height at the current interface size.
    var headerHeight: CGFloat = ModuleWorkspaceView.headerHeight { didSet { if oldValue != headerHeight { needsLayout = true } } }
    override var isFlipped: Bool { true }
    init(id: ModuleID, visibility: ModuleVisibility, content: NSView, store: ModuleLayoutStore) {
        self.eventID = id
        self.visibility = visibility; self.content = content
        header = ModuleHeaderView(id: id, store: store)
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.cornerCurve = .continuous; layer?.borderWidth = 1; layer?.masksToBounds = true
        addSubview(content); addSubview(header)
        windowVisibility.changed = { [weak self] visible in
            guard let self, self.windowShown != visible else { return }
            self.windowShown = visible
            self.updateContentHidden()
        }
        addSubview(windowVisibility)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) { layer?.borderColor = DesignTokens.nativeColour(.border).cgColor }
    override func layout() {
        super.layout()
        let headerFrame = CGRect(x: 0, y: 0, width: bounds.width, height: headerHeight)
        let contentFrame = CGRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, bounds.height - headerHeight))
        if header.frame != headerFrame { header.frame = headerFrame }
        if content.frame != contentFrame {
            content.frame = contentFrame
            content.needsLayout = true
            content.layoutSubtreeIfNeeded()
            content.needsDisplay = true
        }
    }
    /// Native hiding suspends SwiftUI layout while preserving hosts, drafts, selection
    /// and subscriptions. Incoming models stay current and render when shown again.
    private func updateContentHidden() {
        let hidden = !visibility.visible || !windowShown
        EventPresentation.shared.set(eventID.rawValue, visible: !hidden && window?.isVisible == true)
        visibility.setPresentationVisible(!hidden)
        if content.isHidden != hidden { content.isHidden = hidden }
    }
    func setContentVisible(_ visible: Bool) {
        guard visibility.visible != visible else { updateContentHidden(); return }
        visibility.visible = visible
        updateContentHidden()
        // Propagate immediately so hidden web views cannot keep keyboard focus or evade
        // memory-pressure release while their SwiftUI environment catches up.
        func visit(_ view: NSView) {
            if let panel = view as? PanelWebView { panel.setPanelVisible(visible) }
            view.subviews.forEach(visit)
        }
        visit(content)
        if !visible, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: content) {
            window?.makeFirstResponder(superview)
        }
    }
}

@MainActor
final class ModuleHeaderView: NSView {
    let id: ModuleID
    let store: ModuleLayoutStore
    private let titleLabel: NSTextField
    private let handle = NSTextField(labelWithString: "⠿")
    private var controls: [NSButton] = []
    /// Reload, shown only while this module embeds a web page.
    let reloadButton: NSButton
    private var downPoint: CGPoint?
    private var holdTimer: Timer?
    private var workspace: ModuleWorkspaceView? { superview?.superview as? ModuleWorkspaceView }
    /// The interface size: title, handle and buttons scale with it.
    var scale: Double = 1 { didSet { if oldValue != scale { applyScale(); needsLayout = true } } }
    /// On the grid a module is sized by its cells, so Shrink to header only shows in a narrow window.
    var showsCollapse = true { didSet { if oldValue != showsCollapse { controls[1].isHidden = !showsCollapse; needsLayout = true; window?.invalidateCursorRects(for: self) } } }
    private func applyScale() {
        titleLabel.font = .systemFont(ofSize: InterfaceScale.scaled(12, by: scale), weight: .semibold)
        handle.font = .systemFont(ofSize: InterfaceScale.scaled(13, by: scale))
        let config = NSImage.SymbolConfiguration(pointSize: InterfaceScale.scaled(12, by: scale), weight: .regular)
        (controls + [reloadButton]).forEach { $0.symbolConfiguration = config }
    }
    override var isFlipped: Bool { true }
    init(id: ModuleID, store: ModuleLayoutStore) {
        self.id = id; self.store = store; titleLabel = NSTextField(labelWithString: id.title)
        reloadButton = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload")!,
                                target: nil, action: nil)
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        handle.alignment = .center
        handle.setAccessibilityLabel("Drag \(id.title) to move")
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel(id.title)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Move module", target: self, selector: #selector(moveModule))])
        toolTip = "Drag to move. Or choose Move module and use arrow keys."
        addSubview(handle); addSubview(titleLabel)
        for (symbol, label, action) in [("arrow.up.left.and.arrow.down.right", "Expand", #selector(expand)), ("chevron.down", "Shrink to header", #selector(collapse)), ("xmark", "Hide", #selector(hideModule))] {
            let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
            button.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
            // System hover, press and contrast states; plain symbols until pointed at, and no
            // glass here: this header is part of a content panel.
            button.bezelStyle = .accessoryBarAction; button.showsBorderOnlyWhileMouseInside = true
            button.imagePosition = .imageOnly; button.toolTip = label + " " + id.title
            button.setAccessibilityLabel(label + " " + id.title)
            controls.append(button); addSubview(button)
        }
        reloadButton.target = self; reloadButton.action = #selector(reloadModule)
        reloadButton.identifier = NSUserInterfaceItemIdentifier(id.rawValue + ".reload")
        reloadButton.bezelStyle = .accessoryBarAction; reloadButton.showsBorderOnlyWhileMouseInside = true
        reloadButton.imagePosition = .imageOnly; reloadButton.toolTip = "Reload"
        reloadButton.setAccessibilityLabel("Reload " + id.title)
        addSubview(reloadButton)
        refreshReloadVisibility()
    }
    /// The buttons on the right, left to right: Reload when shown, then the three fixed ones.
    private var shownButtons: [NSButton] { (reloadButton.isHidden ? [] : [reloadButton]) + controls.filter { !$0.isHidden } }
    func refreshReloadVisibility() {
        let hidden = !WebModuleReload.isWebModule(id)
        if reloadButton.isHidden != hidden { reloadButton.isHidden = hidden; needsLayout = true; window?.invalidateCursorRects(for: self) }
    }
    required init?(coder: NSCoder) { nil }
    private var renderedTheme: ColourTheme?
    func refreshColours() {
        guard renderedTheme != ThemeStore.shared.selected else { return }
        renderedTheme = ThemeStore.shared.selected
        titleLabel.textColor = DesignTokens.nativeColour(.text)
        handle.textColor = DesignTokens.nativeColour(.textSecondary)
        (controls + [reloadButton]).forEach { $0.contentTintColor = DesignTokens.nativeColour(.textSecondary); $0.needsDisplay = true }
        needsDisplay = true
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        controls.forEach { $0.needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) { DesignTokens.nativeColour(.surfaceAlt).setFill(); bounds.fill() }
    override func layout() {
        super.layout()
        refreshColours()
        refreshReloadVisibility()
        let buttons = shownButtons
        let s = CGFloat(InterfaceScale.clamp(scale)), side = (28 * s).rounded(), line = (18 * s).rounded()
        let y = ((bounds.height - line) / 2).rounded()
        handle.frame = CGRect(x: 0, y: y, width: side, height: line)
        titleLabel.frame = CGRect(x: side, y: y, width: max(0, bounds.width - side - 4 - CGFloat(buttons.count) * side), height: line)
        let top = ((bounds.height - side) / 2).rounded()
        for (index, button) in buttons.enumerated() { button.frame = CGRect(x: bounds.width - CGFloat(buttons.count - index) * side - 2, y: top, width: side, height: side) }
    }
    private var lastState: (collapsed: Bool, expanded: Bool)?
    func update(collapsed: Bool, expanded: Bool) {
        guard lastState?.collapsed != collapsed || lastState?.expanded != expanded else { return }
        lastState = (collapsed, expanded)
        controls[0].image = NSImage(systemSymbolName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", accessibilityDescription: expanded ? "Return to columns" : "Expand")
        controls[0].setAccessibilityLabel(expanded ? "Return \(id.title) to columns" : "Expand \(id.title)")
        controls[1].image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: collapsed ? "Unshrink" : "Shrink to header")
        controls[1].setAccessibilityLabel((collapsed ? "Unshrink " : "Shrink ") + id.title)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        return target is NSButton ? target : self
    }
    @objc private func expand() { store.expand(id) }
    @objc private func collapse() { store.toggleCollapse(id, narrow: workspace?.isNarrow == true) }
    @objc private func hideModule() { store.hide(id) }
    @objc func reloadModule() { store.focused = id; WebModuleReload.reload(id) }
    @objc @discardableResult func moveModule() -> Bool {
        workspace?.beginKeyboardMove(id); return store.moving == id
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Move module", action: #selector(moveModule), keyEquivalent: "")
        item.target = self; return menu
    }
    override func resetCursorRects() {
        addCursorRect(CGRect(x: 0, y: 0, width: max(0, bounds.width - 4 - CGFloat(shownButtons.count) * (28 * CGFloat(scale)).rounded()), height: bounds.height), cursor: .openHand)
    }
    func cancelTracking() { holdTimer?.invalidate(); holdTimer = nil; downPoint = nil }
    override func mouseDown(with event: NSEvent) {
        workspace?.endMove(commit: false)
        store.focused = id
        guard let workspace else { return }
        let point = workspace.convert(event.locationInWindow, from: nil)
        downPoint = point
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.downPoint != nil else { return }
                self.workspace?.beginPointerMove(self.id, at: point)
            }
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let workspace, let downPoint else { return }
        let point = workspace.convert(event.locationInWindow, from: nil)
        if store.moving == nil, !workspace.gridMoving, hypot(point.x - downPoint.x, point.y - downPoint.y) >= 3 {
            holdTimer?.invalidate(); holdTimer = nil
            workspace.beginPointerMove(id, at: downPoint)
        }
        workspace.queuePointerMove(to: point)
    }
    override func mouseUp(with event: NSEvent) {
        holdTimer?.invalidate(); holdTimer = nil; downPoint = nil
        guard let workspace, store.moving == id || workspace.gridMoving else { return }
        workspace.endPointerMove(at: workspace.convert(event.locationInWindow, from: nil))
    }

}

@MainActor
final class ModuleDividerView: NSView {
    enum Kind { case columns(Int), rows(ModuleID, ModuleID, CGFloat, CGFloat) }
    weak var workspace: ModuleWorkspaceView?
    var kind: Kind = .columns(0)
    private var start: CGPoint?
    private var initialWidths: [Double] = []
    private var initialKind: Kind?
    override var isFlipped: Bool { true }
    init(workspace: ModuleWorkspaceView) {
        self.workspace = workspace; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.splitter); setAccessibilityLabel("Resize modules")
    }
    required init?(coder: NSCoder) { nil }
    override func resetCursorRects() {
        switch kind {
        case .columns: addCursorRect(bounds, cursor: .resizeLeftRight)
        case .rows: addCursorRect(bounds, cursor: .resizeUpDown)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        DesignTokens.nativeColour(.border).setFill()
        switch kind {
        case .columns: CGRect(x: bounds.midX, y: 0, width: 1, height: bounds.height).fill()
        case .rows: CGRect(x: 0, y: bounds.midY, width: bounds.width, height: 1).fill()
        }
    }
    override func mouseDown(with event: NSEvent) {
        workspace?.endMove(commit: false)
        start = event.locationInWindow; initialWidths = workspace?.store.layout.activeWidths ?? []; initialKind = kind
    }
    override func mouseDragged(with event: NSEvent) {
        guard let workspace, let start, let initialKind else { return }
        let point = event.locationInWindow, widths = initialWidths
        workspace.queueResize { [weak workspace] in
            guard let workspace else { return }
            switch initialKind {
            case .columns(let boundary):
                workspace.resizeColumns(boundary, delta: (point.x - start.x) / workspace.columnSpace, initial: widths)
            case .rows(let first, let second, let a, let b):
                let delta = start.y - point.y
                let minimum = min(64, (a + b) / 2)
                let next = min(a + b - minimum, max(minimum, a + delta))
                workspace.store.resizeRows(first, second, firstHeight: next, secondHeight: a + b - next)
            }
        }
    }
    override func mouseUp(with event: NSEvent) { start = nil; initialKind = nil; workspace?.finishResize() }
}

/// The grip at the end of the nav: drag it to move the nav to another edge or place.
@MainActor
final class ModuleGripView: NSView {
    let key: GridKey
    var vertical = true { didSet { if oldValue != vertical { needsDisplay = true } } }
    private var downPoint: CGPoint?
    private var workspace: ModuleWorkspaceView? { superview as? ModuleWorkspaceView }
    override var isFlipped: Bool { true }
    init(key: GridKey) {
        self.key = key
        super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.handle); setAccessibilityLabel("Move \(key.title)")
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.45).setFill()
        let dots = 3, size: CGFloat = 3, gap: CGFloat = 3
        let total = CGFloat(dots) * size + CGFloat(dots - 1) * gap
        for index in 0..<dots {
            let offset = CGFloat(index) * (size + gap)
            let rect = vertical
                ? CGRect(x: bounds.midX - total / 2 + offset, y: bounds.midY - size / 2, width: size, height: size)
                : CGRect(x: bounds.midX - size / 2, y: bounds.midY - total / 2 + offset, width: size, height: size)
            NSBezierPath(ovalIn: rect).fill()
        }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    func cancelTracking() { downPoint = nil }
    override func mouseDown(with event: NSEvent) {
        guard let workspace else { return }
        workspace.endMove(commit: false)
        downPoint = workspace.convert(event.locationInWindow, from: nil)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let workspace, let downPoint else { return }
        let point = workspace.convert(event.locationInWindow, from: nil)
        if !workspace.gridMoving, hypot(point.x - downPoint.x, point.y - downPoint.y) >= 3 { workspace.beginNavMove(at: downPoint) }
        workspace.queuePointerMove(to: point)
    }
    override func mouseUp(with event: NSEvent) {
        downPoint = nil
        guard let workspace, workspace.gridMoving else { return }
        workspace.endPointerMove(at: workspace.convert(event.locationInWindow, from: nil))
    }
}

/// An edge or corner of a module on the grid. Dragging snaps to grid lines.
@MainActor
final class ModuleResizeHandleView: NSView {
    weak var workspace: ModuleWorkspaceView?
    var key: GridKey = .nav
    var edges: ModuleGrid.Edges = .right { didSet { if oldValue != edges { setAccessibilityLabel(label) } } }
    override var isFlipped: Bool { true }
    init(workspace: ModuleWorkspaceView) {
        self.workspace = workspace; super.init(frame: .zero)
        setAccessibilityElement(true); setAccessibilityRole(.splitter); setAccessibilityLabel(label)
    }
    required init?(coder: NSCoder) { nil }
    private var label: String { "Resize \(key.title)" }
    override func resetCursorRects() {
        let cursor: NSCursor
        if edges == .left || edges == .right { cursor = .resizeLeftRight }
        else if edges == .top || edges == .bottom { cursor = .resizeUpDown }
        else { cursor = .crosshair }
        addCursorRect(bounds, cursor: cursor)
    }
    override func mouseDown(with event: NSEvent) { workspace?.beginGridResize(key, edges: edges) }
    override func mouseDragged(with event: NSEvent) {
        guard let workspace else { return }
        workspace.dragGridResize(to: workspace.convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) { workspace?.endGridResize() }
}
