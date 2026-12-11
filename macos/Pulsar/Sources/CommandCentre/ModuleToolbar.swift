import AppKit
import Combine
import SwiftUI

// SettingsSection and SettingsWindowAction live in Views/Popover/SettingsNavigation.swift.

struct SettingsActionBridge: View {
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { SettingsWindowAction.shared.handler = { openSettings() } }
    }
}

@MainActor
final class ModuleMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
    let store: ModuleLayoutStore
    var settings: (() -> Void)?
    var toggleVoice: (() -> Void)?
    private var inheritedViewItems: [NSMenuItem] = []
    static let saveRequested = Notification.Name("Pulsar.saveModulePreset")
    init(store: ModuleLayoutStore) { self.store = store }
    /// The current view's name, with a quiet mark once the layout differs from it.
    static func viewTitle(_ store: ModuleLayoutStore) -> String { store.currentViewName + (store.isEdited ? " · edited" : "") }
    func installViewMenu(in mainMenu: NSMenu) {
        let item = mainMenu.item(withTitle: "View") ?? NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let submenu = item.submenu ?? NSMenu(title: "View")
        guard submenu.delegate !== self else { return }
        // Full screen gets its own items below; AppKit's automatic one would duplicate them.
        inheritedViewItems = submenu.items.filter { $0.action != #selector(NSWindow.toggleFullScreen(_:)) }
        populate(submenu); submenu.delegate = self; item.submenu = submenu
        if item.menu == nil { mainMenu.addItem(item) }
    }
    func menuNeedsUpdate(_ menu: NSMenu) { populate(menu) }
    /// Backstop: whatever AppKit inserted after the rebuild, the View menu keeps one full-screen item.
    func menuWillOpen(_ menu: NSMenu) { Self.keepOneFullScreenItem(in: menu) }
    static func keepOneFullScreenItem(in menu: NSMenu) {
        let toggles = menu.items.filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }
        for item in toggles.dropFirst() { menu.removeItem(item) }
    }
    func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu.title == "Modules popup" { addToggles(to: menu); return }
        if menu.title == "Layout popup" { menu.addItem(withTitle: Self.viewTitle(store), action: nil, keyEquivalent: "") }
        // Routes carry the stored key, so a renamed built-in view keeps its history.
        for (index, key) in store.viewNames.enumerated() {
            let item = add(store.viewTitle(key), key: index < 9 ? "\(index + 1)" : "", route: "view:" + key, to: menu)
            item.state = store.currentViewKey == key ? .on : .off
        }
        menu.addItem(.separator())
        add("Save view…", route: "save", to: menu)
        add("Update current view", route: "update", to: menu)
        add("Rename current view…", route: "rename", to: menu)
        add("Delete current view", route: "delete", to: menu)
        if let deleted = store.deletedView { add("Undo delete of “\(deleted.view.name)”", route: "undelete", to: menu) }
        add("Reset to default", route: "reset", to: menu)
        if menu.title == "Layout popup" || menu.title == "Layout overflow" { return }
        menu.addItem(.separator())
        addToggles(to: menu)
        menu.addItem(.separator())
        let move = add("Move module", key: "m", route: "move", to: menu)
        move.keyEquivalentModifierMask = [.command, .shift]
        let expand = add("Expand focused module", key: "e", route: "expand", to: menu)
        expand.keyEquivalentModifierMask = [.command, .shift]
        let restore = add("Return to columns", key: "\u{1b}", route: "return", to: menu)
        restore.keyEquivalentModifierMask = []; restore.isEnabled = store.expanded != nil
        add("Settings…", key: ",", route: "settings", to: menu)
        add("Reload focused panel", key: "r", route: "reload", to: menu)
        if menu.title == "View" { addFullScreenItems(to: menu) }
        if menu.title == "View", !inheritedViewItems.isEmpty {
            menu.addItem(.separator())
            for item in inheritedViewItems { menu.addItem(item) }
        }
        if menu.title == "View" { Self.keepOneFullScreenItem(in: menu) }
    }
    /// What the toolbar's own overflow menu shows when the window is too narrow.
    func overflowItem(_ title: String, route: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(select(_:)), keyEquivalent: "")
        item.target = self; item.representedObject = route
        return item
    }
    func overflowMenu(_ label: String, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: label, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
        populate(menu); menu.delegate = self; item.submenu = menu
        return item
    }
    /// Enter Full Screen (Control-Command-F) goes down the responder chain to the key window,
    /// which retitles it Exit Full Screen while full screen is on.
    private func addFullScreenItems(to menu: NSMenu) {
        menu.addItem(.separator())
        let inFullScreen = NSApp.keyWindow.map(FullScreenChrome.isFullScreen) ?? false
        let toggle = NSMenuItem(title: inFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                                action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        toggle.keyEquivalentModifierMask = [.control, .command]
        menu.addItem(toggle)
        let toolbar = add("Always Show Toolbar in Full Screen", route: "fullScreenToolbar", to: menu)
        toolbar.keyEquivalentModifierMask = []
        toolbar.state = FullScreenChrome.alwaysShowToolbar ? .on : .off
    }
    private func addToggles(to menu: NSMenu) {
        for (index, id) in ModuleID.toggleOrder.enumerated() {
            let item = add("Show " + id.title, key: "\(index + 1)", route: "toggle:" + id.rawValue, to: menu)
            item.keyEquivalentModifierMask = [.command, .option]
            item.state = store.layout.hidden.contains(id) ? .off : .on
        }
    }
    @discardableResult private func add(_ title: String, key: String = "", route: String, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(select(_:)), keyEquivalent: key)
        item.target = self; item.representedObject = route; item.keyEquivalentModifierMask = .command
        menu.addItem(item); return item
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.representedObject as? String {
        case "return": return store.expanded != nil
        case "update": return store.selectedView != nil && store.isEdited
        case "rename", "delete": return store.selectedView != nil
        case "move": return store.expanded == nil && store.moving == nil && !store.layout.hidden.contains(store.focused)
        default: return true
        }
    }
    @objc func select(_ sender: NSMenuItem) {
        guard let route = sender.representedObject as? String else { return }
        perform(route, cause: Self.cause(for: sender))
    }
    /// How a view was picked: a key equivalent, the toolbar's views menu, or the main menu.
    static func cause(for item: NSMenuItem) -> String {
        if NSApp.currentEvent?.type == .keyDown, !item.keyEquivalent.isEmpty { return "shortcut" }
        switch item.menu?.title {
        case "Layout popup", "Layout overflow": return "toolbar"
        default: return "menu"
        }
    }
    func perform(_ route: String, cause: String = "menu") {
        if route.hasPrefix("preset:"), let preset = ModulePreset(rawValue: String(route.dropFirst(7))) { store.apply(preset, cause: cause) }
        else if route.hasPrefix("view:") { store.applyView(String(route.dropFirst(5)), cause: cause) }
        else if route.hasPrefix("toggle:"), let id = ModuleID(rawValue: String(route.dropFirst(7))) { store.toggle(id) }
        else if route.hasPrefix("show:"), let id = ModuleID(rawValue: String(route.dropFirst(5))) { store.reveal(id) }
        else {
            switch route {
            case "save": NotificationCenter.default.post(name: Self.saveRequested, object: nil)
            case "update": store.updateCurrentView()
            case "rename": NotificationCenter.default.post(name: Self.saveRequested, object: store.selectedView)
            case "delete": if let name = store.selectedView { store.deleteView(name) }
            case "undelete": store.restoreDeletedView()
            case "voice": toggleVoice?()
            case "reset": store.reset(cause: cause)
            case "fullScreenToolbar": FullScreenChrome.alwaysShowToolbar.toggle()
            case "move": store.moveRequested?(store.focused)
            case "expand": store.expand(store.focused)
            case "return": store.expand(nil)
            case "settings":
                if let settings { settings() }
                else { NotificationCenter.default.post(name: CommandCentreView.navigate, object: "Settings") }
            case "reload": NotificationCenter.default.post(name: CommandCentreView.navigate, object: "Reload")
            default: break
            }
        }
    }
    @objc func openSettings() { perform("settings") }
    @objc func saveView() { perform("save") }
}

struct ModuleToolbar: NSViewRepresentable {
    let store: ModuleLayoutStore
    let openSettings: () -> Void
    let viewModel: DashboardViewModel
    @ObservedObject var meeting = MeetingAutoMute.shared
    /// Setup has the window to itself: only the app's name stays in the toolbar.
    var inSetup = false
    func makeCoordinator() -> Coordinator { Coordinator(store: store, viewModel: viewModel, meeting: meeting) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let theme = ThemeStore.shared.selected
        context.coordinator.actions.settings = openSettings
        DispatchQueue.main.async { [weak view, coordinator = context.coordinator] in
            if let window = view?.window { coordinator.install(on: window); coordinator.refreshColours(theme: theme); coordinator.show(setup: inSetup) }
        }
    }
    @MainActor final class Coordinator: NSObject, NSToolbarDelegate {
        let actions: ModuleMenu
        var voice: LiveVoiceToolbarView
        private var toolbar: NSToolbar?
        private let identifiers = ["Pulsar.voice", "Pulsar.saveView", "Pulsar.layout", "Pulsar.settings"].map { NSToolbarItem.Identifier($0) }
        let toggles: ModuleToggleBar
        private var viewTitle: AnyCancellable?
        init(store: ModuleLayoutStore, viewModel: DashboardViewModel, meeting: MeetingAutoMute = .shared) {
            actions = ModuleMenu(store: store)
            toggles = ModuleToggleBar(store: store)
            voice = LiveVoiceToolbarView(viewModel: viewModel, meeting: meeting)
        }
        func install(on window: NSWindow) {
            guard toolbar == nil else { return }
            let bar = NSToolbar(identifier: "Pulsar.modules")
            toggles.updateLabels(windowWidth: window.frame.width)
            bar.centeredItemIdentifiers = [.init("Pulsar.modules")]
            bar.delegate = self; bar.displayMode = .iconOnly; bar.allowsUserCustomization = false
            toolbar = bar; window.toolbar = bar; window.toolbarStyle = .unified
            window.title = AppName.name; window.titleVisibility = .hidden
            appearanceWatch = window.observe(\.effectiveAppearance) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.applyColours() }
            }
            applyColours()
        }
        private(set) var showingSetup = false
        func show(setup: Bool) {
            guard showingSetup != setup, let toolbar else { return }
            showingSetup = setup
            let wanted = setup ? [NSToolbarItem.Identifier("Pulsar.mark")] : toolbarDefaultItemIdentifiers(toolbar)
            while !toolbar.items.isEmpty { toolbar.removeItem(at: toolbar.items.count - 1) }
            for (index, identifier) in wanted.enumerated() { toolbar.insertItem(withItemIdentifier: identifier, at: index) }
            toolbar.centeredItemIdentifiers = setup ? [] : [.init("Pulsar.modules")]
        }
        private var renderedTheme: ColourTheme?
        private var appearanceWatch: NSKeyValueObservation?
        /// Recolour every control in the bar from the selected theme's accent. The colour is
        /// adaptive, so light and dark resolve at draw time; this runs again on a theme change,
        /// on an appearance change, and whenever the bar's items are rebuilt.
        func refreshColours(theme: ColourTheme) {
            let changed = renderedTheme != theme
            renderedTheme = theme
            applyColours()
            if changed { for item in toolbar?.items ?? [] { item.view?.needsDisplay = true } }
        }
        func applyColours() {
            let accent = DesignTokens.nativeColour(.accent)
            toggles.selectedSegmentBezelColor = accent
            toggles.needsDisplay = true
            for item in toolbar?.items ?? [] {
                if let popup = item.view as? NSPopUpButton { popup.bezelColor = accent; popup.contentTintColor = accent }
                if item.itemIdentifier.rawValue == "Pulsar.saveView" || item.itemIdentifier.rawValue == "Pulsar.settings" {
                    if #available(macOS 26, *) { item.backgroundTintColor = accent }
                }
            }
        }
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("Pulsar.mark"), .flexibleSpace, .init("Pulsar.modules"), .flexibleSpace] + identifiers }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            if identifier.rawValue == "Pulsar.mark" {
                let item = NSToolbarItem(itemIdentifier: identifier)
                item.label = AppName.name
                let host = NSHostingView(rootView: PulsarToolbarTitle(windowWidth: toggles.windowWidth))
                host.frame.size = host.fittingSize
                item.view = host; item.isBordered = false; item.visibilityPriority = .high
                return item
            }
            if identifier.rawValue == "Pulsar.modules" {
                let item = NSToolbarItem(itemIdentifier: identifier)
                item.label = "Modules"; item.paletteLabel = "Modules"
                item.view = toggles; item.visibilityPriority = .user
                item.menuFormRepresentation = actions.overflowMenu("Modules", title: "Modules popup")
                return item
            }
            guard let index = identifiers.firstIndex(of: identifier) else { return nil }
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = ["Voice", "Save view", "Layout", "Settings"][index]
            item.paletteLabel = item.label; item.toolTip = item.label
            if index == 1 {
                item.title = "Save view"; item.isBordered = true
                item.toolTip = "Save this arrangement as a view"
                item.target = actions; item.action = #selector(ModuleMenu.saveView)
            } else if index == 2 {
                let popup = NSPopUpButton(frame: .zero, pullsDown: true)
                popup.bezelStyle = .toolbar
                popup.addItem(withTitle: ModuleMenu.viewTitle(actions.store))
                let menu = popup.menu!
                menu.title = "Layout popup"
                actions.populate(menu)
                menu.delegate = actions
                popup.setAccessibilityLabel("Views")
                item.toolTip = "Views"
                popup.sizeToFit()
                popup.widthAnchor.constraint(lessThanOrEqualToConstant: 190).isActive = true
                viewTitle = actions.store.objectWillChange.receive(on: DispatchQueue.main).sink { [weak popup, weak store = actions.store] in
                    MainActor.assumeIsolated {
                        guard let popup, let store, let first = popup.item(at: 0) else { return }
                        let title = ModuleMenu.viewTitle(store)
                        guard first.title != title else { return }
                        first.title = title; popup.synchronizeTitleAndSelectedItem(); popup.sizeToFit()
                        popup.setAccessibilityValueDescription(title)
                    }
                }
                item.view = popup
                item.menuFormRepresentation = actions.overflowMenu("Views", title: "Layout overflow")
            } else if index == 0 {
                var liveVoice = voice
                liveVoice.statusChanged = { [weak item] status in item?.toolTip = status }
                let control = NSHostingView(rootView: liveVoice)
                control.frame.size = CGSize(width: max(ToolbarCapsuleButtonStyle.minWidth, control.fittingSize.width), height: ToolbarCapsuleButtonStyle.height)
                // The control draws its own capsule; a bordered item would wrap it in a second,
                // larger system pill and leave the hover fill floating inside it.
                item.view = control; item.isBordered = false
                actions.toggleVoice = { liveVoice.control.toggle() }
                item.menuFormRepresentation = actions.overflowItem("Agents speak", route: "voice")
            } else {
                item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: item.label)
                item.isBordered = true
                item.target = actions; item.action = #selector(ModuleMenu.openSettings)
            }
            let accent = DesignTokens.nativeColour(.accent)
            if index == 1 || index == 3, #available(macOS 26, *) { item.backgroundTintColor = accent }
            if let popup = item.view as? NSPopUpButton { popup.bezelColor = accent; popup.contentTintColor = accent }
            return item
        }
    }
}

/// One native segmented control, so the system supplies glass, selection shape, focus ring,
/// contrast and transparency settings. A segment is selected while its module is shown.
@MainActor
final class ModuleToggleBar: NSSegmentedControl {
    /// Below this window width only symbols fit beside the other toolbar items. It equals the
    /// default window width, so a new window names its modules. Measured on 11 Dec 2026: at
    /// 1280 the labelled control leaves 31 pt before Voice with Default picked and 12 pt with
    /// Map focus (the longest built-in view name); at 1260 that falls to 8 pt.
    static let labelWidth: CGFloat = 1280
    let store: ModuleLayoutStore
    private var layoutChange: AnyCancellable?
    private var showsLabels: Bool?
    private(set) var windowWidth: CGFloat = 0
    var widthChanged: ((CGFloat) -> Void)?
    init(store: ModuleLayoutStore) {
        self.store = store
        super.init(frame: .zero)
        segmentCount = ModuleID.toggleOrder.count
        trackingMode = .selectAny
        segmentStyle = .automatic
        controlSize = .large
        target = self; action = #selector(changed)
        setAccessibilityLabel("Modules")
        updateLabels(windowWidth: 0)
        layoutChange = store.$layout.sink { [weak self] layout in
            MainActor.assumeIsolated { self?.render(layout) }
        }
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(windowResized), name: NSWindow.didResizeNotification, object: window)
        updateLabels(windowWidth: window.frame.width)
    }
    @objc private func windowResized(_ note: Notification) {
        if let window { updateLabels(windowWidth: window.frame.width) }
    }
    func updateLabels(windowWidth: CGFloat) {
        self.windowWidth = windowWidth; widthChanged?(windowWidth)
        let labels = windowWidth >= Self.labelWidth
        guard showsLabels != labels else { return }
        showsLabels = labels
        for (segment, id) in ModuleID.toggleOrder.enumerated() {
            setLabel(labels ? id.title : "", forSegment: segment)
            setWidth(labels ? 0 : 40, forSegment: segment)
        }
        invalidateIntrinsicContentSize(); sizeToFit()
    }
    private func render(_ layout: ModuleLayout) {
        for (segment, id) in ModuleID.toggleOrder.enumerated() {
            let shown = !layout.hidden.contains(id)
            setSelected(shown, forSegment: segment)
            setImage(NSImage(systemSymbolName: id.symbol(shown: shown), accessibilityDescription: id.title), forSegment: segment)
            setToolTip((shown ? "Hide " : "Show ") + id.title + " (⌥⌘\(segment + 1))", forSegment: segment)
        }
    }
    @objc private func changed() {
        for (segment, id) in ModuleID.toggleOrder.enumerated()
        where isSelected(forSegment: segment) == store.layout.hidden.contains(id) { store.toggle(id); break }
        // A refused change must never leave the control out of step with the window.
        render(store.layout)
    }
}

/// Reuse the original transparent Orbit mark, aligned with the title's cap height.
struct PulsarToolbarTitle: View {
    static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    // The original 1024px canvas contains 667 × 423px of visible ink.
    // Account for that padding without cropping or replacing the asset.
    static let markCanvasSize = font.capHeight * 1024 / 423
    static let markWidth = font.capHeight * 667 / 423
    var windowWidth: CGFloat = 0
    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            BrandMark(size: Self.markCanvasSize)
                .frame(width: Self.markWidth, height: Self.font.capHeight)
            Text(AppName.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).fixedSize()
        }
        .foregroundStyle(DesignTokens.textPrimary)
        .frame(height: 28)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(AppName.name)
    }
}
