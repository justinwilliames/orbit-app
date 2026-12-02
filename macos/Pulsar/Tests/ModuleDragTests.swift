import AppKit
import XCTest
@testable import Pulsar

@MainActor
final class ModuleDragTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private func isolated(_ body: (ModuleLayoutStore, UserDefaults) throws -> Void) rethrows {
        let name = "PulsarTests.drag." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(ModuleLayoutStore(defaults: defaults), defaults)
    }
    func testInsertAndMoveWithinColumnPreserveIdentityAndHiddenOrder() {
        var layout = ModuleLayout.preset(.default).inserting(.cast, at: ModuleSlot(column: 0, index: 1))
        layout = layout.inserting(.missions, at: ModuleSlot(column: 0, index: 1))
        XCTAssertEqual(layout.columns[0], [.cast, .missions])
        XCTAssertTrue(layout.isValid)
        XCTAssertEqual(layout.inserting(.missions, at: ModuleSlot(column: 0, index: 1)), layout)
        XCTAssertEqual(layout.inserting(.missions, at: ModuleSlot(column: 9, index: 1)), layout)
    }
    func testMoveAcrossColumnsAndIntoVacatedColumn() {
        let layout = ModuleLayout.preset(.default).inserting(.chat, at: ModuleSlot(column: 2, index: 1))
        XCTAssertEqual(layout.columns[2], [.map, .chat, .systemHealth, .slack])
        XCTAssertTrue(layout.columns[1].isEmpty)
        XCTAssertTrue(layout.isValid)
        XCTAssertEqual(layout.inserting(.map, at: ModuleSlot(column: 1, index: 0)).columns[1], [.map])
    }
    func testPointerSlotUsesModelAndDoesNotOscillateAfterReflow() throws {
        var layout = ModuleLayout.preset(.default)
        let size = CGSize(width: 1440, height: 900)
        let map = ModuleGeometry.frames(layout: layout, size: size).modules[.map]!
        let point = CGPoint(x: map.midX, y: map.minY + 20)
        let slot = try XCTUnwrap(layout.slot(for: .chat, at: point, size: size))
        XCTAssertEqual(slot, ModuleSlot(column: 2, index: 0))
        layout = layout.inserting(.chat, at: slot)
        for _ in 0..<120 {
            layout = layout.inserting(.chat, at: try XCTUnwrap(layout.slot(for: .chat, at: point, size: size)))
            XCTAssertEqual(layout.columns[2].first, .chat)
        }
        XCTAssertNil(layout.slot(for: .chat, at: CGPoint(x: -1, y: 30), size: size))
    }
    func testCancelRestoresExactLayoutWithoutPersistingPreview() {
        isolated { store, defaults in
            store.persist(); let saved = defaults.data(forKey: ModuleLayoutStore.storageKey)
            let origin = store.layout
            XCTAssertTrue(store.beginMove(.chat))
            store.previewMove(to: ModuleSlot(column: 0, index: 0))
            XCTAssertNotEqual(store.layout, origin)
            XCTAssertEqual(defaults.data(forKey: ModuleLayoutStore.storageKey), saved)
            store.cancelMove()
            XCTAssertEqual(store.layout, origin); XCTAssertNil(store.moving)
            XCTAssertEqual(defaults.data(forKey: ModuleLayoutStore.storageKey), saved)
        }
    }
    func testMoveUndoRedoUsesSingleUndoGroupAndPersistsRoundTrip() {
        isolated { store, defaults in
            let undo = UndoManager(); undo.groupsByEvent = false
            let origin = store.layout
            undo.beginUndoGrouping()
            store.beginMove(.chat)
            store.previewMove(to: ModuleSlot(column: 0, index: 0))
            store.previewMove(to: ModuleSlot(column: 2, index: 1))
            store.finishMove(undoManager: undo)
            undo.endUndoGrouping()
            let moved = store.layout
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, moved)
            XCTAssertEqual(undo.undoActionName, "Move module")
            undo.undo(); XCTAssertEqual(store.layout, origin)
            XCTAssertFalse(undo.canUndo); XCTAssertTrue(undo.canRedo)
            undo.redo(); XCTAssertEqual(store.layout, moved)
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, moved)
        }
    }
    func testUndoMovePreservesSubsequentResizeAndCancelledMoveAddsNoUndo() {
        isolated { store, _ in
            let undo = UndoManager(); undo.groupsByEvent = false
            undo.beginUndoGrouping()
            store.beginMove(.chat); store.moveByKeyboard(.left); store.finishMove(undoManager: undo)
            undo.endUndoGrouping()
            store.resizeColumns(0, delta: 0.04, initial: store.layout.widths)
            let widths = store.layout.widths
            undo.undo()
            XCTAssertEqual(store.layout.columns, ModuleLayout.preset(.default).columns)
            XCTAssertEqual(store.layout.widths, widths)
            undo.redo(); XCTAssertEqual(store.layout.widths, widths)
            undo.removeAllActions()
            store.beginMove(.map); store.moveByKeyboard(.left); store.cancelMove()
            XCTAssertFalse(undo.canUndo)
        }
    }
    func testKeyboardMovesSlotBySlotSkipsHiddenAndCancels() {
        isolated { store, _ in
            let origin = store.layout
            store.beginMove(.map)
            store.moveByKeyboard(.down)
            XCTAssertEqual(store.layout.columns[2], [.systemHealth, .map, .slack])
            store.moveByKeyboard(.up)
            XCTAssertEqual(store.layout, origin)
            store.moveByKeyboard(.left)
            XCTAssertEqual(store.layout.columns[1], [.map, .chat])
            store.moveByKeyboard(.down)
            XCTAssertEqual(store.layout.columns[1], [.chat, .map])
            store.cancelMove(); XCTAssertEqual(store.layout, origin)
        }
    }
    func testResizeReflowUsesSameGeometryAndLeavesOtherColumnsStill() {
        isolated { store, _ in
            store.drop(.cast, at: .insert(column: 0, before: nil))
            store.reveal(.cast)
            let size = CGSize(width: 1440, height: 900)
            let before = ModuleGeometry.frames(layout: store.layout, size: size)
            store.resizeRows(.missions, .cast, firstHeight: 600, secondHeight: 200)
            let after = ModuleGeometry.frames(layout: store.layout, size: size)
            XCTAssertEqual(before.modules[.chat], after.modules[.chat])
            XCTAssertGreaterThan(after.modules[.missions]!.height, before.modules[.missions]!.height)
            XCTAssertEqual(after.modules[.missions]!.maxY + ModuleGeometry.gutter, after.modules[.cast]!.minY)
            XCTAssertEqual(after.modules[.cast]!.maxY, size.height - 8, accuracy: 0.001)
            XCTAssertEqual(store.layout.slot(for: .chat, at: CGPoint(x: after.modules[.cast]!.midX, y: after.modules[.cast]!.maxY - 1), size: size), ModuleSlot(column: 0, index: 2))
        }
    }
    func testSavedPresetCapturesMovedLayoutAndSwitchingCancelsPreview() {
        isolated { store, defaults in
            store.beginMove(.missions); store.moveByKeyboard(.right); store.finishMove(undoManager: nil)
            let moved = store.layout; store.savePreset("Custom")
            store.beginMove(.map); store.moveByKeyboard(.left)
            store.apply(.mapFocus); XCTAssertNil(store.moving)
            store.applySaved("Custom"); XCTAssertEqual(store.layout, moved)
            let restored = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(restored.savedPresets["Custom"], moved)
            XCTAssertEqual(restored.layout, moved)
        }
    }
    func testRevealCancelsPreviewAndAcknowledgesUncollapsedNarrowPresentation() {
        isolated { store, defaults in
            store.hide(.map)
            let origin = store.layout
            store.beginMove(.missions); store.moveByKeyboard(.right)
            var presented: [ModuleID] = []
            store.revealPresentation = { id in
                XCTAssertNil(store.moving)
                XCTAssertFalse(store.layout.hidden.contains(id))
                XCTAssertFalse(store.layout.collapsed.contains(id))
                XCTAssertFalse(store.layout.narrow!.collapsed.contains(id))
                presented.append(id)
                return true
            }
            XCTAssertTrue(store.reveal(.map))
            XCTAssertEqual(store.layout.columns, origin.columns)
            XCTAssertEqual(presented, [.map])
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout)
        }
    }
    func testMenuAccessibilityReturnPresetCancellationAndResizeCoalescing() async throws {
        let name = "PulsarTests.dragUI." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        let view = ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) }
        window.contentView = view; view.layoutSubtreeIfNeeded(); view.refresh()
        defer { view.endMove(commit: false); window.contentView = nil }
        let origin = store.layout
        let header = try XCTUnwrap(view.modules[.chat]?.header)
        XCTAssertTrue(header.moveModule()); XCTAssertTrue(view.keyboardMoving)
        store.moveByKeyboard(.right)
        let shown = store.layout
        view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        XCTAssertEqual(store.layout, shown); XCTAssertNil(store.moving)
        XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, shown)
        let menu = ModuleMenu(store: store)
        menu.perform("move"); XCTAssertTrue(view.keyboardMoving)
        view.cancelOperation(nil); XCTAssertEqual(store.layout, shown)
        store.apply(.default)
        let point = CGPoint(x: view.modules[.chat]!.frame.midX, y: 24)
        try header.mouseDown(with: dragEvent(.leftMouseDown, point: point, in: view))
        try await SafeSleep.sleep(.milliseconds(350))
        XCTAssertEqual(store.moving, .chat, "Press and hold picks up without needing pointer travel")
        XCTAssertTrue(view.trackingDisplayRefresh)
        store.apply(.mapFocus)
        XCTAssertNil(store.moving); XCTAssertNil(view.previewFrame)
        XCTAssertFalse(view.trackingDisplayRefresh)
        XCTAssertEqual(view.modules[.chat]?.alphaValue, 1)
        store.apply(.default); XCTAssertEqual(store.layout, origin)
        var updates = 0
        view.queueResize { updates += 1 }
        view.queueResize { updates += 10 }
        XCTAssertEqual(updates, 0)
        view.finishResize(); XCTAssertEqual(updates, 10)
        XCTAssertFalse(view.trackingDisplayRefresh)
        try header.mouseDown(with: dragEvent(.leftMouseDown, point: point, in: view))
        window.close()
        try await SafeSleep.sleep(.milliseconds(350))
        XCTAssertNil(store.moving, "Closing during a pending hold cannot start a late drag")
        XCTAssertFalse(view.trackingDisplayRefresh)
        XCTAssertFalse(window.isOnAnyScreen)
    }
    func testHeaderSyntheticEventsCoalesceCancelAndWindowUndo() throws {
        try isolated { store, _ in
            _ = NSApplication.shared
            let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            let view = ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) }
            window.contentView = view; view.layoutSubtreeIfNeeded(); view.refresh()
            defer { view.endMove(commit: false); window.contentView = nil }
            let origin = store.layout
            let header = try XCTUnwrap(view.modules[.chat]?.header)
            let frame = view.modules[.chat]!.frame
            let start = CGPoint(x: frame.midX, y: frame.minY + 16)
            let target = CGPoint(x: 50, y: 50)
            header.mouseDown(with: try dragEvent(.leftMouseDown, point: start, in: view))
            for _ in 0..<100 { header.mouseDragged(with: try dragEvent(.leftMouseDragged, point: target, in: view)) }
            XCTAssertEqual(store.layout, origin, "Mouse event floods queue only the latest point")
            view.flushPointerMove()
            XCTAssertNotEqual(store.layout, origin)
            XCTAssertEqual(view.modules[.chat]?.alphaValue, 0)
            XCTAssertTrue(view.trackingDisplayRefresh)
            header.mouseUp(with: try dragEvent(.leftMouseUp, point: target, in: view))
            let moved = store.layout
            XCTAssertNotEqual(moved, origin); XCTAssertNil(store.moving)
            XCTAssertFalse(view.trackingDisplayRefresh)
            XCTAssertEqual(header.accessibilityCustomActions()?.first?.name, "Move module")
            let undoKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
            XCTAssertTrue(view.performKeyEquivalent(with: undoKey)); XCTAssertEqual(store.layout, origin)
            let redoKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "Z", charactersIgnoringModifiers: "Z", isARepeat: false, keyCode: 6))
            XCTAssertTrue(view.performKeyEquivalent(with: redoKey)); XCTAssertEqual(store.layout, moved)
            view.beginKeyboardMove(.chat)
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)))
            view.cancelOperation(nil); XCTAssertEqual(store.layout, moved)
            XCTAssertFalse(window.isOnAnyScreen)
        }
    }
}

@MainActor
func dragEvent(_ type: NSEvent.EventType, point: CGPoint, in view: NSView) throws -> NSEvent {
    try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
}
