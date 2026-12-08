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
        if menu.title == "Layout popup" { return }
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
    /// Enter Full Screen (Control-Command-F) goes down the responder chain to the key window,
    /// which retitles it Exit Full Screen while full screen is on.
    private func addFullScreenItems(to menu: NSMenu) {
        menu.addItem(.separator())
        let inFullScreen = NSApp.keyWindow.map(FullScreenChrome.isFullScreen) ?? false
        let toggle = NSMenuItem(title: inFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                                action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        toggle.keyEquivalentModifierMask = [.control, .command]
        menu.addItem(toggle)
    }
    private func addToggles(to menu: NSMenu) {
        for (index, id) in ModuleID.toggleOrder.enumerated() {
            let item = add("Show " + id.title, key: "\(index + 1)", route: "toggle:" + id.rawValue, to: menu)
            item.keyEquivalentModifierMask = [.command, .option]
            item.state = store.layout.hidden.contains(id) ? .off : .on
        }
        let nav = add("Show Navigation", route: "nav", to: menu)
        nav.keyEquivalentModifierMask = []
        nav.state = store.navShown ? .on : .off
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
        case "Layout popup": return "nav"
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
            case "nav": store.toggleNav()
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
