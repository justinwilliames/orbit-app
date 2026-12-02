import AppKit
import SwiftUI

/// Capture the action in a SwiftUI-managed scene: the main workspace is hosted by
/// AppKit, so its environment alone need not carry the app's Settings coordinator.
enum SettingsSection: Hashable { case general, accounts, voice, providers, panels, setup, advanced }

@MainActor
final class SettingsWindowAction: ObservableObject {
    static let shared = SettingsWindowAction()
    @Published var section: SettingsSection = .general
    var handler: (() -> Void)?
    @discardableResult func open(section: SettingsSection? = nil) -> Bool {
        if let section { self.section = section }
        guard let handler else { return false }
        handler(); return true
    }
}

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
    private var inheritedViewItems: [NSMenuItem] = []
    static let saveRequested = Notification.Name("Pulsar.saveModulePreset")
    init(store: ModuleLayoutStore) { self.store = store }
    func installViewMenu(in mainMenu: NSMenu) {
        let item = mainMenu.item(withTitle: "View") ?? NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let submenu = item.submenu ?? NSMenu(title: "View")
        guard submenu.delegate !== self else { return }
        inheritedViewItems = submenu.items
        populate(submenu); submenu.delegate = self; item.submenu = submenu
        if item.menu == nil { mainMenu.addItem(item) }
    }
    func menuNeedsUpdate(_ menu: NSMenu) { populate(menu) }
    func populate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu.title == "Modules popup" {
            menu.addItem(withTitle: "+ Modules", action: nil, keyEquivalent: "")
            for id in ModuleID.allCases {
                let item = add("Show " + id.title, route: "show:" + id.rawValue, to: menu)
                item.state = store.layout.hidden.contains(id) ? .off : .on
            }
            return
        }
        if menu.title == "Layout popup" { menu.addItem(withTitle: "Layout", action: nil, keyEquivalent: "") }
        for (index, preset) in ModulePreset.allCases.enumerated() {
            let item = add(preset.rawValue, key: "\(index + 1)", route: "preset:" + preset.rawValue, to: menu)
            item.state = store.layout == .preset(preset) ? .on : .off
        }
        for name in store.savedPresets.keys.sorted() { add(name, route: "saved:" + name, to: menu) }
        menu.addItem(.separator())
        add("Save current as preset…", route: "save", to: menu)
        add("Reset layout", route: "reset", to: menu)
        if menu.title == "Layout popup" { return }
        menu.addItem(.separator())
        for id in ModuleID.allCases {
            let item = add("Show " + id.title, route: "show:" + id.rawValue, to: menu)
            item.state = store.layout.hidden.contains(id) ? .off : .on
        }
        menu.addItem(.separator())
        let move = add("Move module", key: "m", route: "move", to: menu)
        move.keyEquivalentModifierMask = [.command, .shift]
        let expand = add("Expand focused module", key: "e", route: "expand", to: menu)
        expand.keyEquivalentModifierMask = [.command, .shift]
        let restore = add("Return to columns", key: "\u{1b}", route: "return", to: menu)
        restore.keyEquivalentModifierMask = []; restore.isEnabled = store.expanded != nil
        add("Settings…", key: ",", route: "settings", to: menu)
        add("Reload focused panel", key: "r", route: "reload", to: menu)
        if menu.title == "View", !inheritedViewItems.isEmpty {
            menu.addItem(.separator())
            for item in inheritedViewItems { menu.addItem(item) }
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
        case "move": return store.expanded == nil && store.moving == nil && !store.layout.hidden.contains(store.focused)
        default: return true
        }
    }
    @objc func select(_ sender: NSMenuItem) {
        guard let route = sender.representedObject as? String else { return }
        perform(route)
    }
    func perform(_ route: String) {
        if route.hasPrefix("preset:"), let preset = ModulePreset(rawValue: String(route.dropFirst(7))) { store.apply(preset) }
        else if route.hasPrefix("saved:") { store.applySaved(String(route.dropFirst(6))) }
        else if route.hasPrefix("show:"), let id = ModuleID(rawValue: String(route.dropFirst(5))) { store.reveal(id) }
        else {
            switch route {
            case "save": NotificationCenter.default.post(name: Self.saveRequested, object: nil)
            case "reset": store.apply(.default)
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
}

struct ModuleToolbar: NSViewRepresentable {
    let store: ModuleLayoutStore
    let openSettings: () -> Void
    let viewModel: DashboardViewModel
    @ObservedObject var meeting = MeetingAutoMute.shared
    func makeCoordinator() -> Coordinator { Coordinator(store: store, viewModel: viewModel, meeting: meeting) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let theme = ThemeStore.shared.selected
        context.coordinator.actions.settings = openSettings
        DispatchQueue.main.async { [weak view, coordinator = context.coordinator] in
            if let window = view?.window { coordinator.install(on: window); coordinator.refreshColours(theme: theme) }
        }
    }
    @MainActor final class Coordinator: NSObject, NSToolbarDelegate {
        let actions: ModuleMenu
        var voice: LiveVoiceToolbarView
        private var toolbar: NSToolbar?
        private let identifiers = ["Pulsar.voice", "Pulsar.addModule", "Pulsar.layout", "Pulsar.settings"].map { NSToolbarItem.Identifier($0) }
        init(store: ModuleLayoutStore, viewModel: DashboardViewModel, meeting: MeetingAutoMute = .shared) {
            actions = ModuleMenu(store: store)
            voice = LiveVoiceToolbarView(viewModel: viewModel, meeting: meeting)
        }
        func install(on window: NSWindow) {
            guard toolbar == nil else { return }
            let bar = NSToolbar(identifier: "Pulsar.modules")
            bar.delegate = self; bar.displayMode = .iconOnly; bar.allowsUserCustomization = false
            toolbar = bar; window.toolbar = bar; window.toolbarStyle = .unified
            window.title = "Pulsar"; window.titleVisibility = .hidden
        }
        private var renderedTheme: ColourTheme?
        func refreshColours(theme: ColourTheme) {
            guard renderedTheme != theme else { return }
            renderedTheme = theme
            for item in toolbar?.items ?? [] {
                (item.view as? NSButton)?.contentTintColor = DesignTokens.nativeColour(.text)
                item.view?.needsDisplay = true
            }
        }
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [.init("Pulsar.mark"), .flexibleSpace] + identifiers }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            if identifier.rawValue == "Pulsar.mark" {
                let item = NSToolbarItem(itemIdentifier: identifier)
                item.label = "Pulsar"
                let host = NSHostingView(rootView: PulsarToolbarTitle())
                host.frame.size = host.fittingSize
                item.view = host; item.isBordered = false; item.visibilityPriority = .high
                return item
            }
            guard let index = identifiers.firstIndex(of: identifier) else { return nil }
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = ["Voice", "Modules", "Layout", "Settings"][index]
            item.paletteLabel = item.label; item.toolTip = item.label
            if index == 1 || index == 2 {
                let popup = ModuleToolbarPopup(frame: CGRect(x: 0, y: 0, width: index == 2 ? 154 : 100, height: 28), pullsDown: true)
                popup.controlTitle = index == 2 ? "Layout" : "+ Modules"
                popup.contentTintColor = DesignTokens.nativeColour(.text)
                popup.addItem(withTitle: index == 2 ? "Layout" : "+ Modules")
                let menu = popup.menu!
                menu.title = index == 2 ? "Layout popup" : "Modules popup"
                actions.populate(menu)
                menu.delegate = actions
                popup.setAccessibilityLabel(index == 2 ? "Layout presets" : "Restore modules")
                for menuItem in popup.itemArray {
                    menuItem.attributedTitle = NSAttributedString(string: menuItem.title, attributes: [.foregroundColor: DesignTokens.nativeColour(.text)])
                }
                item.view = popup
            } else if index == 0 {
                var liveVoice = voice
                liveVoice.statusChanged = { [weak item] status in item?.toolTip = status }
                let control = NSHostingView(rootView: liveVoice)
                control.frame.size = CGSize(width: 88, height: 32)
                item.view = control
            } else {
                let button = ModuleToolbarButton(title: item.label, image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: item.label)!, target: actions, action: #selector(ModuleMenu.openSettings))
                button.contentTintColor = DesignTokens.nativeColour(.text)
                button.attributedTitle = NSAttributedString(string: item.label, attributes: [.foregroundColor: DesignTokens.nativeColour(.text), .font: NSFont.systemFont(ofSize: 13, weight: .medium)])
                button.bezelStyle = NSButton.BezelStyle.texturedRounded; button.frame.size = CGSize(width: 90, height: 28)
                item.view = button
            }
            return item
        }
    }
}

/// Custom toolbar views keep enabled labels legible even when AppKit dims an inactive
/// title bar. Native button/menu tracking, keyboard handling and accessibility remain intact.
private enum ModuleToolbarDrawing {
    static func draw(title: String, symbol: NSImage?, popup: Bool, in bounds: CGRect, enabled: Bool, pressed: Bool) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        (pressed ? DesignTokens.nativeColour(.accentTint) : DesignTokens.nativeColour(.fill)).setFill(); shape.fill()
        DesignTokens.nativeColour(.border).setStroke(); shape.lineWidth = 1; shape.stroke()
        let color = enabled ? DesignTokens.nativeColour(.text) : DesignTokens.nativeColour(.textTertiary)
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let leading: CGFloat = symbol == nil ? 10 : 28
        if let symbol {
            let tinted = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) ?? symbol
            tinted.draw(in: CGRect(x: 9, y: bounds.midY - 7, width: 14, height: 14))
        }
        (title as NSString).draw(at: CGPoint(x: leading, y: bounds.midY - textSize.height / 2), withAttributes: attributes)
        if popup, let chevron = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) {
            chevron.draw(in: CGRect(x: bounds.maxX - 17, y: bounds.midY - 4, width: 9, height: 8))
        }
    }
}
private final class ModuleToolbarButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        ModuleToolbarDrawing.draw(title: title, symbol: image, popup: false, in: bounds, enabled: isEnabled, pressed: isHighlighted)
    }
}
private final class ModuleToolbarPopup: NSPopUpButton {
    var controlTitle = ""
    override func draw(_ dirtyRect: NSRect) {
        ModuleToolbarDrawing.draw(title: controlTitle, symbol: nil, popup: true, in: bounds, enabled: isEnabled, pressed: isHighlighted)
    }
}

/// Reuse the original transparent Orbit mark, aligned with the title's cap height.
struct PulsarToolbarTitle: View {
    static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    // The original 1024px canvas contains 667 × 423px of visible ink.
    // Account for that padding without cropping or replacing the asset.
    static let markCanvasSize = font.capHeight * 1024 / 423
    static let markWidth = font.capHeight * 667 / 423
    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            BrandMark(size: Self.markCanvasSize)
                .frame(width: Self.markWidth, height: Self.font.capHeight)
            Text("Pulsar").font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(DesignTokens.textPrimary)
        .frame(height: 28)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Orbit Pulsar")
    }
}
