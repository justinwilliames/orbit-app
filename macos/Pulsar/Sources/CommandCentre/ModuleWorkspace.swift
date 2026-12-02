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
    let content: (ModuleID, ModuleVisibility) -> NSView
    func makeNSView(context: Context) -> ModuleWorkspaceView { ModuleWorkspaceView(store: store, content: content) }
    func updateNSView(_ view: ModuleWorkspaceView, context: Context) {
        _ = ThemeStore.shared.selected
        view.refreshColours()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ModuleWorkspaceView, context: Context) -> CGSize? {
        // The native layout fills its proposal. Measuring the fitted sizes of its
        // independently hosted children feeds content changes back into window sizing.
        proposal.replacingUnspecifiedDimensions()
    }
}

/// The same native hosts remain mounted for the window lifetime. Moving a module changes
/// its frame only; neither NSHostingView nor WKWebView is rebuilt by the layout engine.
@MainActor
final class ModuleWorkspaceView: NSView {
    static let headerHeight: CGFloat = 32
    static let gutter: CGFloat = 8
    static let dragType = NSPasteboard.PasteboardType("team.yourorbit.pulsar.module.v1")
    let store: ModuleLayoutStore
    private(set) var modules: [ModuleID: ModuleFrameView] = [:]
    private(set) var columnFrames: [CGRect] = []
    private var dividers: [ModuleDividerView] = []
    private(set) var emptyColumns: [ModuleEmptyColumnView] = []
    private let preview = ModuleDropPreview()
    private var lastExpanded: ModuleID?
    private var keyMonitor: Any?
    private(set) var previewTarget: ModuleDrop?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(store: ModuleLayoutStore, content: (ModuleID, ModuleVisibility) -> NSView) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        for id in ModuleID.allCases {
            let visibility = ModuleVisibility()
            let module = ModuleFrameView(id: id, visibility: visibility, content: content(id, visibility), store: store)
            modules[id] = module; addSubview(module)
        }
        for _ in 0..<3 {
            let placeholder = ModuleEmptyColumnView(store: store)
            placeholder.isHidden = true
            emptyColumns.append(placeholder); addSubview(placeholder)
        }
        preview.isHidden = true; addSubview(preview)
        registerForDraggedTypes([Self.dragType])
        store.changed = { [weak self] in self?.refresh() }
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
    deinit { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }
    override func layout() { super.layout(); arrange(animated: false) }
    func refresh() {
        let animate = lastExpanded != store.expanded && window?.isVisible == true && window?.occlusionState.contains(.visible) == true && (window?.alphaValue ?? 0) > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastExpanded = store.expanded
        arrange(animated: animate)
    }
    private var renderedTheme: ColourTheme?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.backgroundColor = DesignTokens.nativeColour(.surface)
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
        for column in emptyColumns {
            for label in column.subviews.compactMap({ $0 as? NSTextField }) {
                label.textColor = DesignTokens.nativeColour(.textSecondary)
            }
        }
        window?.backgroundColor = DesignTokens.nativeColour(.surface)
    }
    /// Pure geometry is shared by rendering, hit testing and regression tests.
    static func frames(layout: ModuleLayout, size: CGSize) -> (columns: [CGRect], modules: [ModuleID: CGRect]) {
        let inset: CGFloat = 8
        let available = max(0, size.width - inset * 2 - gutter * 2)
        let height = max(0, size.height - inset * 2)
        var x = inset
        var columns: [CGRect] = []
        var frames: [ModuleID: CGRect] = [:]
        for column in 0..<3 {
            let rect = CGRect(x: x, y: inset, width: available * layout.widths[column], height: height)
            columns.append(rect); x = rect.maxX + gutter
            let ids = layout.columns[column].filter { !layout.hidden.contains($0) }
            let open = ids.filter { !layout.collapsed.contains($0) }
            let fixed = CGFloat(ids.count - open.count) * headerHeight + CGFloat(max(0, ids.count - 1)) * gutter
            let budget = max(0, height - fixed)
            let weight = open.reduce(0.0) { $0 + (layout.weights[$1] ?? 1) }
            var y = inset
            for id in ids {
                let h = layout.collapsed.contains(id) ? headerHeight : budget * (layout.weights[id] ?? 1) / max(Double.leastNonzeroMagnitude, weight)
                frames[id] = CGRect(x: rect.minX, y: y, width: rect.width, height: h)
                y += h + gutter
            }
        }
        return (columns, frames)
    }
    private func arrange(animated: Bool) {
        let geometry = Self.frames(layout: store.layout, size: bounds.size)
        columnFrames = geometry.columns
        let full = bounds.insetBy(dx: 8, dy: 8)
        for (id, module) in modules {
            let shown = !store.layout.hidden.contains(id) && (store.expanded == nil || store.expanded == id)
            if module.isHidden == shown { module.isHidden = !shown }
            let collapsed = store.expanded == nil && store.layout.collapsed.contains(id)
            module.setContentVisible(shown && !collapsed)
            module.header.update(collapsed: collapsed, expanded: store.expanded == id)
            if let destination = store.expanded == id ? full : geometry.modules[id] {
                if animated && shown {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.22
                        context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        module.animator().frame = destination
                    }
                } else if module.frame != destination { module.frame = destination }
            }
        }
        for (index, placeholder) in emptyColumns.enumerated() {
            let ids = store.layout.columns[index]
            let visible = ids.filter { !store.layout.hidden.contains($0) }
            let noOpenContent = visible.allSatisfy { store.layout.collapsed.contains($0) }
            placeholder.isHidden = store.expanded != nil || !noOpenContent
            if !placeholder.isHidden {
                let column = geometry.columns[index]
                let top = visible.compactMap { geometry.modules[$0]?.maxY }.max().map { $0 + Self.gutter } ?? column.minY
                let frame = CGRect(x: column.minX, y: top, width: column.width, height: max(0, column.maxY - top))
                if placeholder.frame != frame { placeholder.frame = frame }
                placeholder.update(ids, collapsed: !visible.isEmpty)
            }
        }
        rebuildDividers(geometry.modules)
    }
    private func rebuildDividers(_ frames: [ModuleID: CGRect]) {
        // Reuse tracking views too: replacing a divider while mouseDragged is active
        // would interrupt native tracking and introduce work on every frame.
        var specs: [(CGRect, ModuleDividerView.Kind)] = []
        if store.expanded == nil {
            for boundary in 0..<2 {
                let col = columnFrames[boundary]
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
    func resizeColumns(_ boundary: Int, delta: Double, initial: [Double]) {
        let available = max(1, bounds.width - 32)
        store.resizeColumns(boundary, delta: delta, initial: initial, minimumFraction: 180 / available)
    }
    func dropTarget(at point: CGPoint) -> (ModuleDrop, CGRect)? {
        guard store.expanded == nil, let column = columnFrames.firstIndex(where: { $0.insetBy(dx: -4, dy: 0).contains(point) }) else { return nil }
        let ids = store.layout.columns[column].filter { !store.layout.hidden.contains($0) }
        for (index, id) in ids.enumerated() {
            guard let rect = modules[id]?.frame, rect.insetBy(dx: 0, dy: -4).contains(point) else { continue }
            if point.y < rect.minY + min(40, rect.height * 0.25) {
                return (.insert(column: column, before: id), CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 8))
            }
            if point.y > rect.maxY - min(40, rect.height * 0.25) {
                return (.insert(column: column, before: ids.dropFirst(index + 1).first), CGRect(x: rect.minX, y: rect.maxY - 8, width: rect.width, height: 8))
            }
            // Side previews mean moving into this existing column, never free docking.
            if point.x < rect.minX + 32 || point.x > rect.maxX - 32 {
                return (.insert(column: column, before: id), columnFrames[column])
            }
            return (.swap(id), rect)
        }
        return (.insert(column: column, before: nil), columnFrames[column])
    }
    var previewFrame: CGRect? { preview.isHidden ? nil : preview.frame }
    @discardableResult func updatePreview(source: ModuleID?, at point: CGPoint) -> NSDragOperation {
        guard source != nil, let (target, frame) = dropTarget(at: point) else { clearPreview(); return [] }
        previewTarget = target; preview.frame = frame; preview.isHidden = false
        addSubview(preview, positioned: .above, relativeTo: nil)
        return .move
    }
    @discardableResult func performDrop(source: ModuleID?, at point: CGPoint) -> Bool {
        defer { clearPreview() }
        guard let source, let (target, _) = dropTarget(at: point) else { return false }
        store.drop(source, at: target); return true
    }
    private func updateDrag(_ sender: NSDraggingInfo) -> NSDragOperation {
        let source = sender.draggingPasteboard.string(forType: Self.dragType).flatMap(ModuleID.init(rawValue:))
        return updatePreview(source: source, at: convert(sender.draggingLocation, from: nil))
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrag(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateDrag(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { clearPreview() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { previewTarget != nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let source = sender.draggingPasteboard.string(forType: Self.dragType).flatMap(ModuleID.init(rawValue:))
        return performDrop(source: source, at: convert(sender.draggingLocation, from: nil))
    }
    private func clearPreview() { preview.isHidden = true; previewTarget = nil }
    override func cancelOperation(_ sender: Any?) { store.expand(nil) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { store.expand(nil) } else { super.keyDown(with: event) }
    }
}

/// A deliberately hidden or vacated column always explains how to fill it again.
@MainActor
final class ModuleEmptyColumnView: NSView {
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
        let label = NSTextField(labelWithString: ids.isEmpty ? "No modules in this column" : collapsed ? "Collapsed or hidden modules" : "Hidden modules")
        label.alignment = .center; label.textColor = DesignTokens.nativeColour(.textSecondary)
        append(label)
        if ids.isEmpty {
            append(NSButton(title: "Restore Default layout", target: self, action: #selector(restoreDefault)))
        } else {
            for id in ids {
                let button = NSButton(title: "Restore " + id.title, target: self, action: #selector(restoreModule(_:)))
                button.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
                append(button)
            }
        }
    }
    @objc private func restoreModule(_ sender: NSButton) {
        if let id = sender.identifier.flatMap({ ModuleID(rawValue: $0.rawValue) }) { store.reveal(id) }
    }
    @objc private func restoreDefault() { store.reset() }
}

final class ModuleDropPreview: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        DesignTokens.nativeColour(.accentTint).setFill()
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        path.fill(); DesignTokens.nativeColour(.accent).setStroke(); path.lineWidth = 2; path.stroke()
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
    override var isFlipped: Bool { true }
    init(id: ModuleID, visibility: ModuleVisibility, content: NSView, store: ModuleLayoutStore) {
        self.eventID = id
        self.visibility = visibility; self.content = content
        header = ModuleHeaderView(id: id, store: store)
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.borderWidth = 1; layer?.masksToBounds = true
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
        let headerFrame = CGRect(x: 0, y: 0, width: bounds.width, height: ModuleWorkspaceView.headerHeight)
        let contentFrame = CGRect(x: 0, y: ModuleWorkspaceView.headerHeight, width: bounds.width, height: max(0, bounds.height - ModuleWorkspaceView.headerHeight))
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
final class ModuleHeaderView: NSView, NSDraggingSource {
    let id: ModuleID
    let store: ModuleLayoutStore
    private let titleLabel: NSTextField
    private let handle = NSTextField(labelWithString: "⠿")
    private var controls: [NSButton] = []
    override var isFlipped: Bool { true }
    init(id: ModuleID, store: ModuleLayoutStore) {
        self.id = id; self.store = store; titleLabel = NSTextField(labelWithString: id.title)
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        handle.alignment = .center
        handle.setAccessibilityLabel("Drag \(id.title) to move or swap")
        addSubview(handle); addSubview(titleLabel)
        for (symbol, label, action) in [("arrow.up.left.and.arrow.down.right", "Expand", #selector(expand)), ("chevron.down", "Shrink to header", #selector(collapse)), ("xmark", "Hide", #selector(hideModule))] {
            let button = ModuleIconButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
            button.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
            button.isBordered = false; button.toolTip = label + " " + id.title
            button.setAccessibilityLabel(label + " " + id.title)
            controls.append(button); addSubview(button)
        }
    }
    required init?(coder: NSCoder) { nil }
    private var renderedTheme: ColourTheme?
    func refreshColours() {
        guard renderedTheme != ThemeStore.shared.selected else { return }
        renderedTheme = ThemeStore.shared.selected
        titleLabel.textColor = DesignTokens.nativeColour(.text)
        handle.textColor = DesignTokens.nativeColour(.textSecondary)
        controls.forEach { $0.contentTintColor = DesignTokens.nativeColour(.textSecondary); $0.needsDisplay = true }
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
        handle.frame = CGRect(x: 0, y: 2, width: 28, height: 28)
        titleLabel.frame = CGRect(x: 28, y: 8, width: max(0, bounds.width - 116), height: 18)
        for (index, button) in controls.enumerated() { button.frame = CGRect(x: bounds.width - CGFloat(3 - index) * 28 - 2, y: 2, width: 28, height: 28) }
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
    @objc private func collapse() { store.toggleCollapse(id) }
    @objc private func hideModule() { store.hide(id) }
    override func mouseDown(with event: NSEvent) { store.focused = id }
    override func mouseDragged(with event: NSEvent) {
        guard store.expanded == nil else { return }
        let item = NSPasteboardItem(); item.setString(id.rawValue, forType: ModuleWorkspaceView.dragType)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size)
        image.lockFocus(); DesignTokens.nativeColour(.surface).setFill(); bounds.fill();
        (id.title as NSString).draw(at: CGPoint(x: 28, y: 8), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: DesignTokens.nativeColour(.text)])
        image.unlockFocus()
        dragging.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .move }
}

/// Native symbol buttons share the same continuous rounded hover used by the SwiftUI kit.
final class ModuleIconButton: NSButton {
    private var hovered = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            DesignTokens.nativeColour(isHighlighted ? .accentTint : .fill).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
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
        start = event.locationInWindow; initialWidths = workspace?.store.layout.widths ?? []; initialKind = kind
    }
    override func mouseDragged(with event: NSEvent) {
        guard let workspace, let start, let initialKind else { return }
        switch initialKind {
        case .columns(let boundary):
            workspace.resizeColumns(boundary, delta: (event.locationInWindow.x - start.x) / max(1, workspace.bounds.width - 32), initial: initialWidths)
        case .rows(let first, let second, let a, let b):
            let delta = start.y - event.locationInWindow.y
            let next = min(a + b - 64, max(64, a + delta))
            workspace.store.resizeRows(first, second, firstHeight: next, secondHeight: a + b - next)
        }
    }
    override func mouseUp(with event: NSEvent) { start = nil; initialKind = nil; workspace?.store.persist() }
}
