import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Pulsar

@MainActor
final class ModuleSystemTests: XCTestCase {
    private func isolatedStore() -> (ModuleLayoutStore, UserDefaults, String) {
        let name = "PulsarTests.modules." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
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
    func testBuiltInPresetColumnsWidthsCollapsedStateAndMonitoringWeights() {
        for preset in ModulePreset.allCases {
            let layout = ModuleLayout.preset(preset)
            XCTAssertTrue(layout.isValid)
            XCTAssertTrue(layout.weights.isEmpty)
            let size = CGSize(width: 1512, height: 900)
            let frames = ModuleGeometry.frames(layout: layout, size: size)
            for column in layout.columns.indices {
                XCTAssertEqual(frames.columns[column].width, (size.width - 32) * layout.widths[column], accuracy: 0.001)
                let visible = layout.columns[column].filter { !layout.hidden.contains($0) }
                let open = visible.filter { !layout.collapsed.contains($0) }
                let budget = size.height - 16 - Double(visible.count - open.count) * ModuleGeometry.headerHeight
                    - Double(max(0, visible.count - 1)) * ModuleGeometry.gutter
                for id in visible {
                    let height = layout.collapsed.contains(id) ? ModuleGeometry.headerHeight : budget / Double(open.count)
                    XCTAssertEqual(frames.modules[id]!.height, height, accuracy: 0.001)
                }
            }
            for id in layout.hidden { XCTAssertNil(frames.modules[id]) }
            if preset == .default {
                XCTAssertLessThan(frames.modules[.cast]!.minY, frames.modules[.missions]!.minY)
                XCTAssertGreaterThan(frames.columns[1].width, frames.columns[0].width)
                XCTAssertGreaterThan(frames.columns[1].width, frames.columns[2].width)
            }
        }
    }
    func testPersistedCustomAndSavedLayoutSurviveChangedBuiltInDefaultsAndResetUsesNewDefault() throws {
        let (_, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        // An arranged schema-v1 layout written before the new definitions (no narrow key).
        let old = ModuleLayout(columns: [[.missions, .cast], [.chat], [.map, .slack, .systemHealth]],
                               widths: [0.23, 0.49, 0.28], weights: [.missions: 3, .cast: 1], collapsed: [.cast], hidden: [.systemHealth])
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("narrow"))
        defaults.set(data, forKey: ModuleLayoutStore.storageKey)
        defaults.set(try JSONEncoder().encode(["My arrangement": old]), forKey: ModuleLayoutStore.storageKey + ".presets")
        let store = ModuleLayoutStore(defaults: defaults)
        XCTAssertNotEqual(old, ModuleLayout.preset(.default))
        // The columns come back as saved; a grid is made from them for this version.
        XCTAssertEqual(store.layout.withoutGrid, old)
        XCTAssertEqual(store.savedPresets["My arrangement"]?.withoutGrid, old)
        XCTAssertTrue(store.layout.grid?.isValid(hidden: old.hidden) == true)
        XCTAssertEqual(store.layout.grid, ModuleGrid.migrating(old))
        XCTAssertEqual(defaults.data(forKey: ModuleLayoutStore.storageKey), data)
        XCTAssertNil(store.layout.narrow)
        ModuleMenu(store: store).perform("reset")
        XCTAssertEqual(store.layout, .preset(.default))
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
        store.applySaved("My arrangement")
        XCTAssertEqual(store.layout, old.resolvingGrid)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedPresets["My arrangement"], old.resolvingGrid)
    }
    func testNarrowOrderMinimumHeightsAndScrollPreserveDesktopAndRetainedHosts() throws {
        _ = NSApplication.shared
        for preset in ModulePreset.allCases {
            let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
            store.apply(preset)
            let desktop = store.layout
            let workspace = ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) }
            let scroll = ModuleWorkspaceScrollView(workspace: workspace)
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = scroll
            defer { window.contentView = nil }
            scroll.frame.size = CGSize(width: 760, height: 600)
            let hosts = workspace.modules.mapValues(ObjectIdentifier.init)
            for height in [520.0, 600, 900, 1200] {
                scroll.frame.size.height = height
                scroll.layoutSubtreeIfNeeded(); scroll.updateDocumentSize(); workspace.refresh(); workspace.layoutSubtreeIfNeeded()
                XCTAssertTrue(workspace.isNarrow)
                let narrow = try XCTUnwrap(desktop.narrow)
                let ordered = narrow.order.filter { !desktop.hidden.contains($0) }
                for pair in zip(ordered, ordered.dropFirst()) {
                    XCTAssertEqual(workspace.modules[pair.0]!.frame.maxY + 8, workspace.modules[pair.1]!.frame.minY, accuracy: 0.001)
                }
                for id in ordered {
                    if narrow.collapsed.contains(id) {
                        XCTAssertEqual(workspace.modules[id]?.frame.height, ModuleGeometry.headerHeight)
                    } else {
                        XCTAssertGreaterThanOrEqual(workspace.modules[id]!.frame.height, narrow.minimumHeights[id] ?? 240)
                    }
                }
                XCTAssertEqual(workspace.modules[.chat]!.frame.width, 744, accuracy: 0.001)
                XCTAssertEqual(scroll.hasVerticalScroller, height < ModuleGeometry.contentHeight(layout: desktop, width: 760, viewportHeight: 0))
            }
            scroll.frame.size.height = 600; scroll.updateDocumentSize(); workspace.refresh()
            let narrow = try XCTUnwrap(desktop.narrow)
            let last = try XCTUnwrap(narrow.order.last { !desktop.hidden.contains($0) })
            let bottom = workspace.modules[last]!.frame
            workspace.scrollToVisible(bottom)
            XCTAssertTrue(scroll.contentView.documentVisibleRect.intersects(bottom))
            let collapsed = try XCTUnwrap(narrow.order.first { narrow.collapsed.contains($0) && !desktop.hidden.contains($0) })
            store.toggleCollapse(collapsed, narrow: true); workspace.refresh()
            XCTAssertGreaterThanOrEqual(workspace.modules[collapsed]!.frame.height, narrow.minimumHeights[collapsed] ?? 240)
            store.toggleCollapse(collapsed, narrow: true)
            scroll.frame.size.width = 1512; scroll.updateDocumentSize(); workspace.refresh()
            XCTAssertFalse(workspace.isNarrow)
            XCTAssertEqual(store.layout, desktop)
            XCTAssertEqual(workspace.modules.mapValues(ObjectIdentifier.init), hosts)
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, desktop)
            XCTAssertFalse(window.isOnAnyScreen)
        }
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
        let restored = ModuleLayoutStore(defaults: TestDefaults.suite(name)!)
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
        let column = try XCTUnwrap(store.layout.location(.chat)).column
        let end = store.layout.columns[column].count
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY)), ModuleSlot(column: column, index: end))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.minY + 5)), ModuleSlot(column: column, index: 0))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.maxY - 5)), ModuleSlot(column: column, index: end))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.minX + 5, y: chat.midY)), ModuleSlot(column: column, index: end))
        XCTAssertNil(workspace.dropTarget(at: CGPoint(x: -20, y: -20)))
        store.hide(.chat)
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY)), ModuleSlot(column: column, index: end))
        store.expand(.map)
        XCTAssertNil(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY)))
    }
    func testPreviewMatchesCommittedDropAndClearsAfterInvalidPayload() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.restore(.slack)
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let chat = try XCTUnwrap(workspace.modules[.chat]?.frame)
        let rect = try XCTUnwrap(workspace.modules[.slack]?.frame)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        workspace.beginPointerMove(.chat, at: CGPoint(x: chat.midX, y: chat.minY + 16))
        workspace.queuePointerMove(to: point); workspace.flushPointerMove()
        let previewed = store.layout
        XCTAssertEqual(workspace.previewFrame, workspace.modules[.chat]?.frame)
        workspace.endPointerMove(at: point)
        XCTAssertEqual(store.layout, previewed)
        XCTAssertEqual(store.layout.location(.chat)?.column, store.layout.location(.slack)?.column)
        XCTAssertNil(workspace.previewFrame); XCTAssertNil(workspace.previewTarget)
        // A stale event without an active pickup is the new API's invalid payload.
        workspace.queuePointerMove(to: point); workspace.flushPointerMove(); workspace.endPointerMove(at: point)
        XCTAssertEqual(store.layout, previewed)
        XCTAssertNil(workspace.previewFrame)
    }
    func testDragTargetsUseCurrentModelMidpointsAndEmptyColumn() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let chat = try XCTUnwrap(workspace.modules[.chat]?.frame)
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.minY + 5)), ModuleSlot(column: 1, index: 0))
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.maxY - 5)), ModuleSlot(column: 1, index: 1))
        XCTAssertNil(workspace.dropTarget(at: CGPoint(x: -20, y: -20)))
        store.hide(.chat)
        XCTAssertEqual(workspace.dropTarget(at: CGPoint(x: chat.midX, y: chat.midY)), ModuleSlot(column: 1, index: 1))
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
    /// 3 Dec: an empty column now closes and its width goes to the rest, so the Restore
    /// list appears only when nothing is open. The retained chat host survives throughout.
    func testEmptyWorkspaceExplainsHiddenModulesAndRestoresRetainedChat() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let chat = try XCTUnwrap(workspace.modules[.chat])
        store.hide(.chat)
        XCTAssertTrue(workspace.emptyState.isHidden)
        XCTAssertEqual(workspace.columnFrames[1].width, 0)
        store.restore(.chat)
        store.toggleCollapse(.chat)
        XCTAssertTrue(workspace.emptyState.isHidden)
        XCTAssertEqual(chat.frame.height, 32); XCTAssertGreaterThan(chat.frame.width, 180)
        store.toggleCollapse(.chat)
        for id in ModuleID.allCases { store.hide(id) }
        XCTAssertFalse(workspace.emptyState.isHidden)
        XCTAssertTrue(workspace.emptyState.subviews.compactMap { $0 as? NSButton }.contains { $0.title == "Restore Default layout" })
        let restore = try XCTUnwrap(workspace.emptyState.subviews.compactMap { $0 as? NSButton }.first { $0.title == "Restore Pulsar" })
        restore.performClick(nil)
        XCTAssertTrue(workspace.emptyState.isHidden)
        XCTAssertFalse(chat.isHidden); XCTAssertTrue(workspace.modules[.chat] === chat)
        XCTAssertEqual(chat.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
        // Every open module shrunk to its header: the list returns below the headers.
        store.toggleCollapse(.chat)
        XCTAssertFalse(workspace.emptyState.isHidden)
        XCTAssertGreaterThanOrEqual(workspace.emptyState.frame.minY, chat.frame.maxY)
        store.expand(.chat)
        XCTAssertTrue(workspace.emptyState.isHidden)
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
        XCTAssertEqual(menu.items.prefix(ModulePreset.allCases.count + 1).map(\.title), ["Default"] + ModulePreset.allCases.map(\.rawValue))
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
        for (id, module) in workspace.modules {
            module.layoutSubtreeIfNeeded()
            let buttons = module.header.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            // Expand, shrink and hide; web modules add Reload.
            XCTAssertEqual(buttons.count, WebModuleReload.isWebModule(id) ? 4 : 3, "\(id)")
            for button in buttons { XCTAssertGreaterThanOrEqual(button.frame.width, 28); XCTAssertGreaterThanOrEqual(button.frame.height, 28) }
        }
    }
    func testLivePreviewMatchesCommittedSlotAndOutsideDropCancels() throws {
        let (store, defaults, name) = isolatedStore(); defer { defaults.removePersistentDomain(forName: name) }
        store.restore(.slack)
        let (window, workspace) = workspace(store); defer { window.contentView = nil }
        let origin = store.layout
        let chat = try XCTUnwrap(workspace.modules[.chat]?.frame)
        let map = try XCTUnwrap(workspace.modules[.map]?.frame)
        workspace.beginPointerMove(.chat, at: CGPoint(x: chat.midX, y: chat.minY + 16))
        let point = CGPoint(x: map.midX, y: map.minY + 16)
        workspace.queuePointerMove(to: point); workspace.flushPointerMove()
        XCTAssertEqual(store.layout.columns[2].prefix(2), [.chat, .map])
        XCTAssertEqual(workspace.previewFrame, workspace.modules[.chat]?.frame)
        let shown = store.layout
        workspace.endPointerMove(at: point)
        XCTAssertEqual(store.layout, shown)
        XCTAssertNil(workspace.previewFrame)
        workspace.beginPointerMove(.chat, at: point)
        workspace.endPointerMove(at: CGPoint(x: -100, y: -100))
        XCTAssertEqual(store.layout, shown)
        XCTAssertNotEqual(store.layout, origin)
        XCTAssertEqual(workspace.modules[.chat]?.alphaValue, 1)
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
