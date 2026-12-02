import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class ModuleSystemTests: XCTestCase {
    private func isolatedStore() -> (ModuleLayoutStore, UserDefaults, String) {
        let name = "PulsarTests.modules." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (ModuleLayoutStore(defaults: defaults), defaults, name)
    }
    private func workspace(_ store: ModuleLayoutStore) -> (OffscreenTestWindow, ModuleWorkspaceView) {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        let workspace = ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) }
        window.contentView = workspace
        workspace.frame.size = CGSize(width: 1280, height: 800)
        workspace.layoutSubtreeIfNeeded(); workspace.refresh()
        return (window, workspace)
    }
    func testOwnerDefaultHasAgentsAboveMissionsAndHealthVisible() {
        let value = ModuleLayout.preset(.default)
        XCTAssertEqual(value.columns, [[.cast, .missions], [.chat], [.map, .systemHealth, .slack]])
        XCTAssertEqual(value.hidden, [.slack])
        XCTAssertTrue(value.collapsed.isEmpty)
        XCTAssertTrue(value.isValid)
        let frames = ModuleWorkspaceView.frames(layout: value, size: CGSize(width: 1280, height: 800))
        XCTAssertGreaterThan(frames.modules[.cast]!.height, 32)
        XCTAssertLessThan(frames.modules[.cast]!.minY, frames.modules[.missions]!.minY)
        XCTAssertLessThan(frames.modules[.missions]!.minX, frames.modules[.chat]!.minX)
        XCTAssertLessThan(frames.modules[.chat]!.minX, frames.modules[.map]!.minX)
    }
    func testPresetsApplyAndViewMenuUsesCommandOneThroughThree() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let main = NSMenu()
        let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "View")
        menu.addItem(withTitle: "Toggle toolbar", action: nil, keyEquivalent: "")
        viewItem.submenu = menu; main.addItem(viewItem)
        let actions = ModuleMenu(store: store); actions.installViewMenu(in: main)
        XCTAssertEqual(main.items.count, 1)
        XCTAssertEqual(menu.items.last?.title, "Toggle toolbar")
        actions.installViewMenu(in: main)
        XCTAssertEqual(main.items.count, 1)
        let restore = menu.items.first { $0.representedObject as? String == "return" }!
        XCTAssertFalse(actions.validateMenuItem(restore))
        store.expand(.map); XCTAssertTrue(actions.validateMenuItem(restore)); store.expand(nil)
        for (index, preset) in ModulePreset.allCases.enumerated() {
            let item = menu.items[index]
            XCTAssertEqual(item.title, preset.rawValue)
            XCTAssertEqual(item.keyEquivalent, String(index + 1))
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            store.hide(.chat); store.expand(.map)
            actions.select(item)
            XCTAssertEqual(store.layout, .preset(preset))
            XCTAssertNil(store.expanded)
        }
    }
    func testLayoutAndNamedPresetsPersistAcrossStoreLaunches() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.drop(.chat, at: .swap(.missions)); store.hide(.slack); store.toggleCollapse(.map)
        store.resizeColumns(0, delta: 0.07, initial: store.layout.widths)
        store.resizeRows(.missions, .cast, firstHeight: 240, secondHeight: 120)
        store.persist(); store.savePreset("Review")
        let restored = ModuleLayoutStore(defaults: UserDefaults(suiteName: name)!)
        XCTAssertEqual(restored.layout, store.layout)
        XCTAssertEqual(restored.savedPresets["Review"], store.layout)
        restored.apply(.mapFocus); restored.applySaved("Review")
        XCTAssertEqual(restored.layout, store.layout)
        restored.reset()
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
    }
    func testInvalidPersistenceFallsBackToDefault() throws {
        let (_, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        var invalid = ModuleLayout.preset(.default)
        invalid.columns = [[.chat], [.chat], []]
        defaults.set(try JSONEncoder().encode(invalid), forKey: ModuleLayoutStore.storageKey)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
        invalid = .preset(.default); invalid.widths = [-1, 1, 1]
        XCTAssertFalse(invalid.isValid)
        defaults.set(Data("unknown schema".utf8), forKey: ModuleLayoutStore.storageKey)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
    }
    func testSwapMoveAndStackKeepEveryModuleExactlyOnce() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.drop(.chat, at: .swap(.missions))
        XCTAssertEqual(store.layout.columns[0][ModuleLayout.preset(.default).location(.missions)!.index], .chat)
        XCTAssertEqual(store.layout.columns[1], [.missions])
        store.drop(.chat, at: .insert(column: 2, before: .slack))
        var right = ModuleLayout.preset(.default).columns[2]
        right.insert(.chat, at: right.firstIndex(of: .slack)!)
        XCTAssertEqual(store.layout.columns[2], right)
        store.drop(.map, at: .insert(column: 1, before: nil))
        XCTAssertEqual(store.layout.columns[1], [.missions, .map])
        let previous = store.layout
        store.drop(.chat, at: .insert(column: 9, before: nil))
        store.drop(.chat, at: .swap(.chat))
        XCTAssertEqual(store.layout, previous)
        XCTAssertTrue(store.layout.isValid)
    }
    final class NavigationSpy: NSObject, WKNavigationDelegate {
        var navigations = 0
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { navigations += 1 }
    }
    final class CountedWebView: WKWebView {
        var loads = 0
        override func load(_ request: URLRequest) -> WKNavigation? { loads += 1; return nil }
        override func reload() -> WKNavigation? { loads += 1; return nil }
    }
    func testSixtySwapsHideAndExpandKeepSameWindowAttachedWKWebViewsWithoutNavigation() {
        _ = NSApplication.shared
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let spy = NavigationSpy()
        var webViews: [ModuleID: CountedWebView] = [:]
        var creations = 0
        let workspace = ModuleWorkspaceView(store: store) { id, _ in
            guard id == .chat || id == .slack else { return NSTextField(labelWithString: id.title) }
            let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent()
            let web = CountedWebView(frame: .zero, configuration: config)
            web.navigationDelegate = spy
            webViews[id] = web; creations += 1
            return web
        }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = workspace; workspace.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil); window.contentView = nil }
        let chat = webViews[.chat]!, slack = webViews[.slack]!
        let original = Set([ObjectIdentifier(chat), ObjectIdentifier(slack)])
        let hosts = workspace.modules.mapValues(ObjectIdentifier.init)
        for index in 0..<60 {
            store.drop(.chat, at: .swap(.slack))
            store.hide(index.isMultiple(of: 2) ? .chat : .slack)
            store.restore(.chat); store.restore(.slack)
            store.toggleCollapse(.chat); store.toggleCollapse(.chat)
            store.expand(.chat); store.expand(nil)
            workspace.layoutSubtreeIfNeeded()
            XCTAssertTrue(chat.window === window); XCTAssertTrue(slack.window === window)
        }
        XCTAssertEqual(creations, 2)
        XCTAssertEqual(Set(webViews.values.map(ObjectIdentifier.init)), original)
        XCTAssertEqual(workspace.modules.mapValues(ObjectIdentifier.init), hosts)
        XCTAssertEqual(spy.navigations, 0); XCTAssertEqual(chat.loads + slack.loads, 0)
        XCTAssertFalse(window.isVisible); XCTAssertFalse(window.isOnAnyScreen)
    }
    func testDragTargetsPreviewSwapStackSidesAndEmptyColumn() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let chat = try XCTUnwrap(workspace.modules[.chat]?.frame)
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY))?.0, .swap(.chat))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.minY + 5))?.0, .insert(column: 1, before: .chat))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.maxY - 5))?.0, .insert(column: 1, before: nil))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.minX + 5, y: chat.midY))?.0, .insert(column: 1, before: .chat))
        XCTAssertNil(workspace.dropTarget(at: CGPoint(x: -20, y: -20)))
        store.hide(.chat)
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY))?.0, .insert(column: 1, before: nil))
        store.expand(.map)
        XCTAssertNil(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY)))
    }
    func testExpandReturnRestoresExactGeometryAndCollapseKeepsOtherColumnsStill() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let original = workspace.modules.mapValues(\.frame)
        let layout = store.layout
        store.expand(.map); workspace.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.modules[.map]?.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
        store.expand(nil); workspace.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.modules.mapValues(\.frame), original)
        XCTAssertEqual(store.layout, layout, "Expansion is transient, never a layout rewrite")
        store.toggleCollapse(.missions); workspace.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.modules[.missions]?.frame.height, 32)
        XCTAssertEqual(workspace.modules[.chat]?.frame, original[.chat])
        XCTAssertEqual(workspace.modules[.map]?.frame, original[.map])
        store.toggleCollapse(.missions); workspace.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.modules.mapValues(\.frame), original)
    }
    func testContentUpdatesDoNotRearrangeLayoutAndHiddenPanesStayMounted() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let original = store.layout
        let chat = workspace.modules[.chat]!
        store.hide(.chat)
        XCTAssertTrue(chat.isHidden); XCTAssertTrue(chat.content.window === window)
        XCTAssertFalse(chat.visibility.visible)
        store.restore(.chat)
        XCTAssertTrue(chat.visibility.visible); XCTAssertEqual(store.layout, original)
        let frames = workspace.modules.mapValues(\.frame)
        for _ in 0..<20 { workspace.refresh() }
        XCTAssertEqual(store.layout, original); XCTAssertEqual(workspace.modules.mapValues(\.frame), frames)
    }
    func testEveryEmptyColumnExplainsHiddenModulesAndRestoresRetainedChat() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let chat = try XCTUnwrap(workspace.modules[.chat])
        store.hide(.chat); store.toggleCollapse(.cast)
        let placeholder = workspace.emptyColumns[1]
        XCTAssertFalse(placeholder.isHidden)
        XCTAssertEqual(placeholder.frame, workspace.columnFrames[1])
        let restore = try XCTUnwrap(placeholder.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(restore.title, "Restore Orchestrator")
        restore.performClick(nil)
        XCTAssertTrue(placeholder.isHidden)
        XCTAssertFalse(chat.isHidden)
        XCTAssertTrue(workspace.modules[.chat] === chat)
        store.toggleCollapse(.chat)
        XCTAssertFalse(placeholder.isHidden, "A column with only a collapsed header must explain the remaining space")
        XCTAssertGreaterThanOrEqual(placeholder.frame.minY, chat.frame.maxY)
        try XCTUnwrap(placeholder.subviews.compactMap { $0 as? NSButton }.first).performClick(nil)
        XCTAssertTrue(placeholder.isHidden)
        store.drop(.chat, at: .insert(column: 0, before: nil))
        XCTAssertFalse(placeholder.isHidden)
        XCTAssertTrue(placeholder.subviews.compactMap { $0 as? NSButton }.contains { $0.title == "Restore Default layout" })
        store.expand(.map)
        XCTAssertTrue(workspace.emptyColumns.allSatisfy(\.isHidden))
        store.expand(nil)
        for id in ModuleID.allCases { store.hide(id) }
        XCTAssertTrue(workspace.emptyColumns.allSatisfy { !$0.isHidden })
    }

    func testRowResizePreservesThirdRowShareAndWidthsClamp() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.drop(.chat, at: .insert(column: 2, before: .slack))
        store.resizeRows(.map, .chat, firstHeight: 200, secondHeight: 100)
        XCTAssertEqual(store.layout.weights[.map]!, 4.0 / 3, accuracy: 0.001)
        XCTAssertEqual(store.layout.weights[.chat]!, 2.0 / 3, accuracy: 0.001)
        store.resizeColumns(0, delta: 100, initial: store.layout.widths)
        XCTAssertEqual(store.layout.widths[1], 0.1, accuracy: 0.001)
        XCTAssertEqual(store.layout.widths.reduce(0, +), 1, accuracy: 0.001)
        XCTAssertTrue(store.layout.isValid)
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        workspace.frame.size = CGSize(width: 900, height: 700)
        store.apply(.default)
        workspace.resizeColumns(0, delta: 10, initial: store.layout.widths)
        XCTAssertGreaterThanOrEqual(workspace.modules[.chat]!.frame.width, 180 - 0.001)
    }
    func testToolbarHasNativePresetPopupBesideSettingsAndNoTabs() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        let coordinator = ModuleToolbar.Coordinator(store: store, viewModel: DashboardViewModel())
        coordinator.install(on: window)
        let bar = try XCTUnwrap(window.toolbar)
        let items = bar.items
        XCTAssertEqual(items.suffix(2).map(\.label), ["Layout", "Settings"])
        XCTAssertTrue(items.first(where: { $0.label == "Layout" })?.view is NSPopUpButton)
        let menu = try XCTUnwrap((items.first(where: { $0.label == "Layout" })?.view as? NSPopUpButton)?.menu)
        (menu.delegate as? ModuleMenu)?.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.prefix(4).map(\.title), ["Layout"] + ModulePreset.allCases.map(\.rawValue))
        XCTAssertFalse(window.isVisible)
    }
    func testFrameControlsUseMinimumTargetsAndFiveFaceSizes() {
        XCTAssertEqual(DesignTokens.FaceSize.all, [16, 24, 32, 56, 120])
        let roles = [AnyView(Button("Action") {}.buttonStyle(PrimaryButtonStyle())),
                     AnyView(Button("Action") {}.buttonStyle(SecondaryButtonStyle())),
                     AnyView(Button {} label: { Image(systemName: "plus") }.buttonStyle(IconButtonStyle()))]
        for role in roles {
            let size = NSHostingView(rootView: role).fittingSize
            XCTAssertGreaterThanOrEqual(size.width, 28); XCTAssertGreaterThanOrEqual(size.height, 28)
        }
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        workspace.layoutSubtreeIfNeeded()
        for module in workspace.modules.values {
            module.layoutSubtreeIfNeeded()
            let buttons = module.header.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, 3)
            for button in buttons { XCTAssertGreaterThanOrEqual(button.frame.width, 28); XCTAssertGreaterThanOrEqual(button.frame.height, 28) }
        }
    }
    func testPreviewMatchesCommittedDropAndClearsAfterInvalidPayload() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.restore(.slack)
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let rect = try XCTUnwrap(workspace.modules[.slack]?.frame)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        XCTAssertEqual(workspace.updatePreview(source: .chat, at: point), .move)
        XCTAssertEqual(workspace.previewTarget, .swap(.slack))
        XCTAssertEqual(workspace.previewFrame, rect)
        XCTAssertTrue(workspace.performDrop(source: .chat, at: point))
        XCTAssertEqual(store.layout.location(.chat)?.column, 2)
        XCTAssertEqual(store.layout.location(.slack)?.column, 1)
        XCTAssertNil(workspace.previewFrame); XCTAssertNil(workspace.previewTarget)
        XCTAssertEqual(workspace.updatePreview(source: nil, at: point), [])
        XCTAssertFalse(workspace.performDrop(source: nil, at: point))
        XCTAssertNil(workspace.previewFrame)
    }
    func testNativeDividerTrackingFitsSixtyFPSLayoutBudgetWithoutSavingEveryFrame() {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.persist()
        let saved = defaults.data(forKey: ModuleLayoutStore.storageKey)
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let initial = store.layout.widths
        var timings: [TimeInterval] = []
        for frame in 0..<120 {
            let started = ProcessInfo.processInfo.systemUptime
            workspace.resizeColumns(0, delta: sin(Double(frame) / 10) * 0.05, initial: initial)
            workspace.layoutSubtreeIfNeeded()
            timings.append(ProcessInfo.processInfo.systemUptime - started)
        }
        let p95 = timings.sorted()[114]
        print("MODULE DIVIDER: layout p95=\(p95 * 1000) ms, 120 native tracking frames")
        XCTAssertLessThan(p95, 1.0 / 60)
        XCTAssertEqual(defaults.data(forKey: ModuleLayoutStore.storageKey), saved)
        store.persist()
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout)
    }
    func testSettingsRouteAndContentSettingShareOneScene() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let menu = ModuleMenu(store: store)
        var opens = 0; menu.settings = { opens += 1 }
        menu.perform("settings"); menu.openSettings()
        XCTAssertEqual(opens, 2)
        let bridge = SettingsWindowAction()
        XCTAssertFalse(bridge.open())
        bridge.handler = { opens += 1 }
        XCTAssertTrue(bridge.open()); XCTAssertEqual(opens, 3)
        XCTAssertTrue(bridge.open(section: .voice))
        XCTAssertEqual(bridge.section, .voice)
        XCTAssertTrue(bridge.open())
        XCTAssertEqual(bridge.section, .voice, "Reopening Settings preserves the requested Voice destination")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        XCTAssertTrue(NativeChatSettings.enabled(in: defaults))
        defaults.set(true, forKey: NativeChatSettings.fallbackKey)
        XCTAssertFalse(NativeChatSettings.enabled(in: defaults))
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let app = try String(contentsOf: source.appendingPathComponent("App/PulsarApp.swift"), encoding: .utf8)
        XCTAssertEqual(app.components(separatedBy: "Settings {").count - 1, 1)
        let popover = try String(contentsOf: source.appendingPathComponent("Views/Popover/PopoverRootView.swift"), encoding: .utf8)
        XCTAssertFalse(popover.contains("SettingsView("))
        XCTAssertFalse(popover.contains("RosterView("))
        let shell = try String(contentsOf: source.appendingPathComponent("CommandCentre/CommandCentreView.swift"), encoding: .utf8)
        let liveShell = String(shell.prefix(upTo: shell.range(of: "struct CastTranscriptModule")!.lowerBound))
        XCTAssertFalse(liveShell.contains("RetainedTabStack("))
        XCTAssertFalse(liveShell.contains("SegmentedNav("))
        XCTAssertTrue(liveShell.contains("OrchestratorChatSlot()"))
    }
    func testOffscreenNativeFrameSnapshotsAtApprovedWidths() throws {
        guard let directory = ProcessInfo.processInfo.environment["PULSAR_MODULE_SNAPSHOTS"] else {
            throw XCTSkip("Set PULSAR_MODULE_SNAPSHOTS to export isolated native frame previews")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        for width in [1280, 1440] {
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.setContentSize(CGSize(width: width, height: 820))
                for preset in ModulePreset.allCases {
                    store.apply(preset); workspace.layoutSubtreeIfNeeded()
                    let bitmap = try XCTUnwrap(workspace.bitmapImageRepForCachingDisplay(in: workspace.bounds))
                    workspace.cacheDisplay(in: workspace.bounds, to: bitmap)
                    let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: output.appendingPathComponent("\(preset.rawValue)-\(width)-\(dark ? "dark" : "light").png"))
                }
                XCTAssertFalse(window.isVisible); XCTAssertFalse(window.isOnAnyScreen)
            }
        }
    }

}
