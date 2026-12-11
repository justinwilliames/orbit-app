import AppKit
import XCTest
@testable import Pulsar

/// Removing a module never leaves dead space: the rest fill it, in every combination.
@MainActor
final class ModuleFillTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private let sizes = [CGSize(width: 900, height: 520), CGSize(width: 1280, height: 800), CGSize(width: 1920, height: 1080), CGSize(width: 3000, height: 1300)]
    private func subsets() -> [Set<ModuleID>] {
        (0..<(1 << ModuleID.allCases.count)).map { bits in Set(ModuleID.allCases.enumerated().filter { bits & (1 << $0.offset) != 0 }.map(\.element)) }
    }
    private func store(_ body: (ModuleLayoutStore, UserDefaults) throws -> Void) rethrows {
        let name = "PulsarTests.fill." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(ModuleLayoutStore(defaults: defaults), defaults)
    }
    private func mounted(_ store: ModuleLayoutStore, _ size: CGSize) -> (NSWindow, ModuleWorkspaceView) {
        let workspace = ModuleWorkspaceView(store: store) { _, _ in NSView() }
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = workspace
        workspace.frame = CGRect(origin: .zero, size: size); workspace.layoutSubtreeIfNeeded()
        return (window, workspace)
    }
    private func key(_ layout: ModuleLayout, _ size: CGSize) -> String { "\(layout.columns) hidden \(layout.hidden.map(\.rawValue).sorted()) collapsed \(layout.collapsed.map(\.rawValue).sorted()) \(size)" }

    private func check(_ layout: ModuleLayout, _ size: CGSize) -> String? {
        let geometry = ModuleGeometry.frames(layout: layout, size: size)
        let shown = ModuleID.allCases.filter { !layout.hidden.contains($0) }
        guard Set(geometry.modules.keys) == Set(shown) else { return "every shown module needs a frame" }
        let area = CGRect(origin: .zero, size: size).insetBy(dx: 7.99, dy: 7.99)
        for id in shown {
            let frame = geometry.modules[id]!
            if !area.contains(frame) || frame.width < 80 || frame.height < 31.99 { return "\(id) at \(frame)" }
            for other in shown where other != id && frame.insetBy(dx: 0.01, dy: 0.01).intersects(geometry.modules[other]!.insetBy(dx: 0.01, dy: 0.01)) { return "\(id) overlaps \(other)" }
        }
        guard layout.hasOpenModule else { return nil }
        // Each used column reaches the bottom; columns meet with one gutter and span the window.
        let used = Dictionary(grouping: shown) { geometry.modules[$0]!.minX }.sorted { $0.key < $1.key }
        var x: CGFloat = 8
        for (minX, ids) in used {
            let frames = ids.map { geometry.modules[$0]! }.sorted { $0.minY < $1.minY }
            if abs(minX - x) > 0.01 { return "gap before \(ids)" }
            if Set(frames.map { ($0.width * 100).rounded() }).count != 1 { return "uneven column" }
            var y: CGFloat = 8
            for frame in frames {
                if abs(frame.minY - y) > 0.01 { return "gap above a row" }
                y = frame.maxY + 8
            }
            if abs(y - size.height) > 0.01 { return "dead space below \(ids)" }
            x = minX + frames[0].width + 8
        }
        return abs(x - size.width) > 0.01 ? "dead space at the right" : nil
    }

    func testEveryHiddenAndCollapsedCombinationFillsTheWindow() {
        var arrangements = ModulePreset.allCases.map(ModuleLayout.preset)
        arrangements.append(ModuleLayout.preset(.default).inserting(.chat, at: ModuleSlot(column: 0, index: 0)))
        arrangements.append(ModuleLayout(columns: [[], [], ModuleID.allCases], widths: [0.1, 0.1, 0.8], narrow: .standard))
        for base in arrangements {
            for hidden in subsets() {
                for collapsed in subsets() where collapsed.isDisjoint(with: hidden) {
                    var layout = base; layout.hidden = hidden; layout.collapsed = collapsed
                    for size in sizes where check(layout, size) != nil {
                        XCTFail(check(layout, size)! + " " + key(layout, size)); return
                    }
                }
            }
        }
    }
    func testEveryHiddenCombinationInTheNarrowColumn() {
        for hidden in subsets() {
            var layout = ModuleLayout.preset(.default); layout.hidden = hidden
            for size in [CGSize(width: 480, height: 600), CGSize(width: 899, height: 800)] {
                let frames = ModuleGeometry.frames(layout: layout, size: size).modules
                XCTAssertEqual(Set(frames.keys), Set(ModuleID.allCases).subtracting(hidden))
                XCTAssertTrue(frames.values.allSatisfy { abs($0.width - (size.width - 16)) < 0.01 }, key(layout, size))
            }
        }
    }
    func testReportedCaseGivesTheEmptyColumnToTheOrchestrator() {
        var layout = ModuleLayout.preset(.default)
        layout.widths = [0.24, 0.4462162162162162, 0.3137837837837838]
        layout.hidden = [.map, .systemHealth, .slack]
        let size = CGSize(width: 1600, height: 900)
        let frames = ModuleGeometry.frames(layout: layout, size: size).modules
        XCTAssertEqual(frames[.chat]!.maxX, size.width - 8, accuracy: 0.01)
        XCTAssertEqual(frames[.missions]!.width, (size.width - 24) * 0.24, accuracy: 0.01)
        layout.hidden.insert(.cast)
        let alone = ModuleGeometry.frames(layout: layout, size: size).modules[.missions]!
        XCTAssertEqual(alone.minY, 8, accuracy: 0.01); XCTAssertEqual(alone.maxY, size.height - 8, accuracy: 0.01)
    }
    func testWithoutTheOrchestratorTheRestShareInProportion() {
        var layout = ModuleLayout.preset(.default); layout.hidden = [.chat]
        XCTAssertEqual(layout.activeColumns, [0, 2])
        XCTAssertEqual(layout.activeWidths[0], 0.24 / 0.52, accuracy: 1e-9)
        layout.hidden = []; layout.collapsed = [.chat]
        XCTAssertEqual(layout.headerHosts, [1: 0])
        XCTAssertEqual(layout.activeWidths[0], 0.24 / 0.52, accuracy: 1e-9)
    }
    func testHideAndRestoreReturnsEverythingToItsExactPlaceAcrossRelaunch() {
        for size in sizes {
            for hidden in subsets() {
                store { store, defaults in
                    store.resizeColumns(0, delta: 0.05, initial: store.layout.widths)
                    store.resizeRows(.cast, .missions, firstHeight: 300, secondHeight: 500)
                    store.persist()
                    let layout = store.layout, frames = ModuleGeometry.frames(layout: layout, size: size).modules
                    for id in hidden where !layout.hidden.contains(id) { store.hide(id) }
                    XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout)
                    let relaunched = ModuleLayoutStore(defaults: defaults)
                    for id in hidden where !layout.hidden.contains(id) { relaunched.restore(id) }
                    XCTAssertEqual(relaunched.layout, layout)
                    XCTAssertEqual(ModuleGeometry.frames(layout: relaunched.layout, size: size).modules, frames)
                }
            }
        }
    }
    func testDividerResizeWhileAColumnIsEmptyPersistsAndLeavesSavedWidthsAlone() throws {
        for hidden in subsets() {
            for size in sizes {
                try store { store, defaults in
                    for id in ModuleID.allCases where hidden.contains(id) != store.layout.hidden.contains(id) { hidden.contains(id) ? store.hide(id) : store.restore(id) }
                    guard store.layout.activeColumns.count == 2 else { return }
                    let (window, workspace) = mounted(store, size); defer { window.contentView = nil }
                    let saved = store.layout.widths, before = store.layout.activeWidths
                    workspace.resizeColumns(0, delta: -0.06, initial: before); workspace.finishResize()
                    XCTAssertEqual(store.layout.widths, saved)
                    XCTAssertEqual(store.layout.activeWidths[0], max(180 / workspace.columnSpace, before[0] - 0.06), accuracy: 1e-6)
                    XCTAssertNil(check(store.layout, size), key(store.layout, size))
                    for delta in [-5.0, 5.0] { workspace.resizeColumns(0, delta: delta, initial: store.layout.activeWidths) }
                    for (column, width) in zip(store.layout.activeColumns, store.layout.activeWidths) {
                        XCTAssertGreaterThanOrEqual(width * workspace.columnSpace, 179.9, "\(column) " + key(store.layout, size))
                    }
                    workspace.finishResize()
                    XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout)
                }
            }
        }
    }
    func testCorruptDraggedWidthsFallBackAndMovingAcrossColumnsForgetsThem() {
        var layout = ModuleLayout.preset(.default); layout.hidden = [.map, .systemHealth, .slack]
        let plain = layout.activeWidths
        for bad in [[0.5], [0.9, 0.9], [0.0, 1.0], [.nan, 1]] { layout.filled = ["01": bad]; XCTAssertEqual(layout.activeWidths, plain) }
        store { store, _ in
            for id in [ModuleID.map, .systemHealth] { store.hide(id) }
            store.resizeFilled(0, delta: 0.1, initial: store.layout.activeWidths, minimumFraction: 0.1)
            XCTAssertNotNil(store.layout.filled)
            store.drop(.missions, at: .insert(column: 1, before: nil))
            XCTAssertNil(store.layout.filled)
        }
    }
    func testLayoutsSavedBeforeThisChangeStillLoad() throws {
        let old = #"{"columns":[["cast","missions"],["chat"],["map","systemHealth","slack"]],"version":1,"collapsed":[],"hidden":["systemHealth","slack","map"],"weights":[],"widths":[0.24,0.45,0.31]}"#
        let layout = try JSONDecoder().decode(ModuleLayout.self, from: Data(old.utf8))
        XCTAssertTrue(layout.isValid); XCTAssertNil(layout.filled); XCTAssertEqual(layout.activeColumns, [0, 1])
    }
    func testWorkspaceDividersExpandAndEmptyStateInEveryHiddenCombination() throws {
        for size in sizes + [CGSize(width: 480, height: 600)] {
            for hidden in subsets() {
                try store { store, _ in
                    let (window, workspace) = mounted(store, size); defer { window.contentView = nil }
                    for id in ModuleID.allCases where hidden.contains(id) != store.layout.hidden.contains(id) { hidden.contains(id) ? store.hide(id) : store.restore(id) }
                    workspace.layoutSubtreeIfNeeded()
                    let layout = store.layout
                    let columns = workspace.subviews.compactMap { $0 as? ModuleDividerView }.filter { if case .columns = $0.kind { return !$0.isHidden }; return false }
                    XCTAssertEqual(columns.count, workspace.isNarrow ? 0 : max(0, layout.activeColumns.count - 1), key(layout, size))
                    if size.width >= 900 { XCTAssertEqual(workspace.emptyState.isHidden, hidden.count < ModuleID.allCases.count, key(layout, size)) }
                    if hidden.count == ModuleID.allCases.count {
                        XCTAssertFalse(workspace.emptyState.isHidden)
                        XCTAssertEqual(workspace.emptyState.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
                        XCTAssertEqual(workspace.emptyState.subviews.compactMap { ($0 as? NSButton)?.identifier?.rawValue }.sorted(), ModuleID.allCases.map(\.rawValue).sorted())
                    }
                    let frames = workspace.modules.mapValues(\.frame)
                    for id in ModuleID.allCases where !hidden.contains(id) {
                        store.expand(id)
                        XCTAssertEqual(workspace.modules[id]?.frame, workspace.bounds.insetBy(dx: 8, dy: 8))
                        XCTAssertTrue(workspace.emptyState.isHidden)
                        store.expand(nil)
                    }
                    for id in ModuleID.allCases where !hidden.contains(id) { XCTAssertEqual(workspace.modules[id]?.frame, frames[id], key(layout, size)) }
                    XCTAssertEqual(store.layout, layout)
                }
            }
        }
    }
    func testDraggingOffersAnEmptyColumnWithoutMovingAnythingUnderThePointer() throws {
        for size in sizes {
            try store { store, _ in
                for id in [ModuleID.map, .systemHealth] { store.hide(id) }
                let (window, workspace) = mounted(store, size); defer { window.contentView = nil }
                let before = workspace.columnFrames, chat = try XCTUnwrap(workspace.modules[.chat]).frame
                let origin = store.layout
                // A short wobble at the far end of the header changes nothing.
                workspace.beginPointerMove(.chat, at: CGPoint(x: chat.maxX - 30, y: chat.minY + 10))
                XCTAssertEqual(Array(workspace.columnFrames[0...1]), Array(before[0...1]))
                workspace.queuePointerMove(to: CGPoint(x: chat.maxX - 25, y: chat.minY + 12)); workspace.flushPointerMove()
                XCTAssertEqual(store.layout, origin)
                // Leaving and coming back drops into the empty column, steadily.
                workspace.queuePointerMove(to: CGPoint(x: chat.midX, y: chat.midY)); workspace.flushPointerMove()
                for _ in 0..<30 {
                    workspace.queuePointerMove(to: CGPoint(x: chat.maxX - 25, y: chat.midY)); workspace.flushPointerMove()
                    XCTAssertEqual(store.layout.location(.chat)?.column, 2)
                }
                workspace.cancelOperation(nil)
                XCTAssertEqual(store.layout, origin); XCTAssertEqual(workspace.modules[.chat]?.frame, chat)
                // A new column really opens for a module dropped there.
                let missions = try XCTUnwrap(workspace.modules[.missions]).frame
                workspace.beginPointerMove(.missions, at: CGPoint(x: missions.minX + 40, y: missions.minY + 10))
                workspace.endPointerMove(at: CGPoint(x: size.width - 30, y: size.height / 2))
                XCTAssertEqual(store.layout.location(.missions)?.column, 2)
                XCTAssertEqual(store.layout.activeColumns, [0, 1, 2])
                XCTAssertNil(check(store.layout, size))
            }
        }
    }
    func testDraggingTheOnlyModuleOutCollapsesItsColumnOnDrop() throws {
        try store { store, _ in
            let size = CGSize(width: 1440, height: 900)
            let (window, workspace) = mounted(store, size); defer { window.contentView = nil }
            let chat = try XCTUnwrap(workspace.modules[.chat]).frame, map = try XCTUnwrap(workspace.modules[.map]).frame
            workspace.beginPointerMove(.chat, at: CGPoint(x: chat.minX + 40, y: chat.minY + 10))
            workspace.endPointerMove(at: CGPoint(x: map.midX, y: map.minY + 5))
            XCTAssertEqual(store.layout.activeColumns, [0, 2])
            XCTAssertNil(check(store.layout, size))
            XCTAssertEqual(store.layout.activeWidths[1], 0.76, accuracy: 1e-9)
        }
    }
    private func bar(_ store: ModuleLayoutStore, width: CGFloat) -> (NSWindow, ModuleToggleBar) {
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let coordinator = ModuleToolbar.Coordinator(store: store, viewModel: DashboardViewModel())
        coordinator.install(on: window); window.orderBack(nil)
        objc_setAssociatedObject(window, "coordinator", coordinator, .OBJC_ASSOCIATION_RETAIN)
        return (window, window.toolbar!.items.compactMap { $0.view as? ModuleToggleBar }[0])
    }
    func testHeaderToggleForEveryModuleShowsAndHidesItInOneClick() throws {
        XCTAssertEqual(Set(ModuleID.toggleOrder), Set(ModuleID.allCases))
        XCTAssertEqual(ModuleID.toggleOrder.count, ModuleID.allCases.count)
        // A new window opens at the default width, where the modules are named, not only drawn.
        XCTAssertGreaterThanOrEqual(DesignTokens.Layout.windowWidth, ModuleToggleBar.labelWidth)
        for width in [480.0, 900, 1280, 1600] {
            store { store, defaults in
                let (window, bar) = bar(store, width: width); defer { window.close() }
                for (segment, id) in ModuleID.toggleOrder.enumerated() {
                    for _ in 0..<2 {
                        let wasShown = !store.layout.hidden.contains(id)
                        XCTAssertEqual(bar.isSelected(forSegment: segment), wasShown)
                        bar.setSelected(!wasShown, forSegment: segment); bar.sendAction(bar.action, to: bar.target)
                        XCTAssertEqual(store.layout.hidden.contains(id), wasShown)
                        XCTAssertEqual(bar.isSelected(forSegment: segment), !wasShown)
                        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout)
                    }
                    XCTAssertEqual(bar.image(forSegment: segment)?.accessibilityDescription, id.title)
                    XCTAssertTrue(bar.toolTip(forSegment: segment)!.contains(id.title))
                    XCTAssertEqual(bar.label(forSegment: segment) ?? "", width >= ModuleToggleBar.labelWidth ? id.title : "")
                    XCTAssertGreaterThanOrEqual(bar.width(forSegment: segment) == 0 ? 40 : bar.width(forSegment: segment), 40)
                }
                XCTAssertGreaterThanOrEqual(bar.frame.height, 28)
                XCTAssertTrue(window.toolbar!.visibleItems!.contains { $0.view === bar }, "toggles always visible at \(width)")
            }
        }
    }
    func testEverySymbolExistsShownAndHiddenAndDiffersBetweenThem() {
        for id in ModuleID.allCases {
            XCTAssertNotEqual(id.symbol(shown: true), id.symbol(shown: false))
            for shown in [true, false] { XCTAssertNotNil(NSImage(systemSymbolName: id.symbol(shown: shown), accessibilityDescription: nil), "\(id) \(shown)") }
        }
    }
    func testViewMenuTogglesWithShortcutsThatClashWithNothing() throws {
        store { store, _ in
            let actions = ModuleMenu(store: store), menu = NSMenu(title: "View")
            actions.populate(menu)
            let keys = menu.items.filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue)+" + $0.keyEquivalent }
            XCTAssertEqual(keys.count, Set(keys).count)
            for (index, id) in ModuleID.toggleOrder.enumerated() {
                let item = menu.items.first { $0.title == "Show " + id.title }!
                XCTAssertEqual(item.keyEquivalent, "\(index + 1)"); XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
                let shown = !store.layout.hidden.contains(id)
                XCTAssertEqual(item.state, shown ? .on : .off)
                actions.select(item); XCTAssertEqual(store.layout.hidden.contains(id), shown)
                actions.select(item); XCTAssertEqual(store.layout.hidden.contains(id), !shown)
            }
            XCTAssertEqual(store.layout.columns, ModuleLayout.preset(.default).columns)
        }
    }
    func testVoiceOverReadsEachToggleAndItsState() throws {
        store { store, _ in
            let (window, bar) = bar(store, width: 900); defer { window.close() }
            XCTAssertEqual(bar.accessibilityLabel(), "Modules")
            let children = (bar.cell as? NSSegmentedCell)?.accessibilityChildren() ?? []
            XCTAssertEqual(children.count, ModuleID.allCases.count)
            for (child, id) in zip(children, ModuleID.toggleOrder) {
                let element = child as! NSAccessibilityProtocol
                XCTAssertTrue([element.accessibilityLabel(), element.accessibilityTitle()].contains(id.title), id.title)
                XCTAssertEqual((element.accessibilityValue() as? NSNumber)?.boolValue, !store.layout.hidden.contains(id), id.title)
            }
        }
    }
    func testEveryControlHasAWorkingOverflowEntry() throws {
        store { store, _ in
            let (window, _) = bar(store, width: 480); defer { window.close() }
            let items = window.toolbar!.items
            let modules = items.first { $0.label == "Modules" }?.menuFormRepresentation?.submenu
            XCTAssertEqual(modules?.items.map(\.title), ModuleID.toggleOrder.map { "Show " + $0.title })
            let layout = items.first { $0.label == "Layout" }?.menuFormRepresentation?.submenu
            XCTAssertEqual(items.first { $0.label == "Layout" }?.menuFormRepresentation?.title, "Views")
            XCTAssertEqual(layout?.items.prefix(3).map(\.title), ModulePreset.allCases.map(\.rawValue))
            let voice = items.first { $0.label == "Voice" }?.menuFormRepresentation
            XCTAssertNotNil(voice?.target); XCTAssertEqual(voice?.title, "Agents speak")
            let actions = voice?.target as? ModuleMenu
            var toggled = 0
            XCTAssertNotNil(actions?.toggleVoice)
            actions?.toggleVoice = { toggled += 1 }
            actions?.select(voice!)
            XCTAssertEqual(toggled, 1)
        }
    }
    func testPaneBannerNamesThePageLoadRatherThanAnUpdate() {
        XCTAssertTrue(LiveFreshness.pageLabel(Date()).hasPrefix("Page loaded "))
    }
}
