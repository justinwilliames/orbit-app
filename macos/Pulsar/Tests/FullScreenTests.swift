import XCTest
import AppKit
@testable import Pulsar

/// Full screen hides the toolbar so the modules take the screen, the View menu offers
/// Enter Full Screen on Control-Command-F, and the workspace follows the window's size.
@MainActor
final class FullScreenTests: XCTestCase {
    func testFullScreenHidesToolbarUnlessAskedToKeepIt() {
        let hidden = FullScreenChrome.options([.fullScreen, .autoHideMenuBar, .autoHideDock], alwaysShowToolbar: false)
        XCTAssertTrue(hidden.contains(.autoHideToolbar))
        XCTAssertTrue(hidden.contains(.fullScreen))
        XCTAssertTrue(hidden.contains(.autoHideMenuBar), "autoHideToolbar is invalid without autoHideMenuBar")
        XCTAssertTrue(hidden.contains(.autoHideDock))
        let kept = FullScreenChrome.options([.fullScreen, .autoHideMenuBar, .autoHideToolbar], alwaysShowToolbar: true)
        XCTAssertFalse(kept.contains(.autoHideToolbar))
        XCTAssertTrue(kept.contains(.fullScreen))
    }

    func testViewMenuOffersFullScreenOnControlCommandF() {
        _ = NSApplication.shared
        let name = "PulsarTests.fullscreen." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let menu = NSMenu(title: "View")
        ModuleMenu(store: ModuleLayoutStore(defaults: defaults)).populate(menu)
        let toggles = menu.items.filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }
        XCTAssertEqual(toggles.count, 1)
        XCTAssertEqual(toggles.first?.keyEquivalent, "f")
        XCTAssertEqual(toggles.first?.keyEquivalentModifierMask, [.control, .command])
        XCTAssertNil(toggles.first?.target, "goes down the responder chain to the key window")
        XCTAssertFalse(menu.items.contains { $0.title == "Always Show Toolbar in Full Screen" }, "there is no toolbar")
    }

    func testAutomaticFullScreenItemIsNotDuplicated() {
        _ = NSApplication.shared
        let name = "PulsarTests.fullscreen." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let main = NSMenu(title: "Main"), item = NSMenuItem(title: "View", action: nil, keyEquivalent: ""), view = NSMenu(title: "View")
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        item.submenu = view; main.addItem(item)
        let moduleMenu = ModuleMenu(store: ModuleLayoutStore(defaults: defaults))
        moduleMenu.installViewMenu(in: main)
        XCTAssertEqual(view.items.filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }.count, 1)
    }

    /// AppKit inserted its own item after the rebuild on the installed build; one must remain.
    func testViewMenuKeepsOneFullScreenItemWhenAppKitAddsAnother() {
        let menu = NSMenu(title: "View")
        for _ in 0..<2 { menu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f") }
        menu.addItem(withTitle: "Other", action: nil, keyEquivalent: "")
        ModuleMenu.keepOneFullScreenItem(in: menu)
        XCTAssertEqual(menu.items.filter { $0.action == #selector(NSWindow.toggleFullScreen(_:)) }.count, 1)
        XCTAssertEqual(menu.items.count, 2)
        XCTAssertEqual(FullScreenChrome.appKitMenuItemKey, "NSFullScreenMenuItemEverywhere")
    }

    /// The window growing to the screen must grow the workspace with it, and shrink it back.
    func testWorkspaceFollowsWindowToScreenSizeAndBack() {
        _ = NSApplication.shared
        let name = "PulsarTests.fullscreen." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 650),
                                         styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let scroll = ModuleWorkspaceScrollView(workspace: ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) })
        scroll.autoresizingMask = [.width, .height]
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 650))
        scroll.frame = root.bounds; root.addSubview(scroll)
        window.contentView = root
        for size in [CGSize(width: 1512, height: 949), CGSize(width: 1000, height: 650)] {
            window.setContentSize(size)
            root.layoutSubtreeIfNeeded()
            XCTAssertEqual(scroll.frame.size, size)
            XCTAssertEqual(scroll.workspace.frame.width, size.width)
            XCTAssertGreaterThanOrEqual(scroll.workspace.frame.height, size.height)
        }
    }
}
