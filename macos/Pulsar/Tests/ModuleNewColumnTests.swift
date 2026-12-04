import AppKit
import XCTest
@testable import Pulsar

/// Dropping between columns. Written against pointer events and stored layouts only.
@MainActor
final class ModuleNewColumnTests: XCTestCase {
    private let size = CGSize(width: 1920, height: 1000)
    private func mounted(_ size: CGSize, _ body: (ModuleLayoutStore, ModuleWorkspaceView, UserDefaults) throws -> Void) throws {
        _ = NSApplication.shared
        let name = "PulsarTests.newColumn." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        let view = ModuleWorkspaceView(store: store) { id, _ in NSTextField(labelWithString: id.title) }
        window.contentView = view; view.setFrameSize(size); view.layoutSubtreeIfNeeded(); view.refresh()
        defer { view.endMove(commit: false); window.contentView = nil }
        try body(store, view, defaults)
    }
    private enum Gap { case before, between(Int), after }
    private func x(_ gap: Gap, _ view: ModuleWorkspaceView) -> CGFloat {
        let shown = view.columnFrames.filter { $0.width > 0 }
        switch gap {
        case .before: return shown[0].minX - 4
        case .between(let left): return (shown[left].maxX + shown[left + 1].minX) / 2
        case .after: return shown.last!.maxX + 4
        }
    }
    /// Pick up in the middle of the header, travel to the gap, and let go there.
    private func drag(_ id: ModuleID, to gap: Gap, in view: ModuleWorkspaceView, over: ((CGPoint) throws -> Void)? = nil) throws {
        let frame = try XCTUnwrap(view.modules[id]).frame, header = try XCTUnwrap(view.modules[id]?.header)
        let start = CGPoint(x: frame.midX, y: frame.minY + 16), end = CGPoint(x: x(gap, view), y: 400)
        header.mouseDown(with: try dragEvent(.leftMouseDown, point: start, in: view))
        for step in 1...30 {
            let k = CGFloat(step) / 30
            let point = CGPoint(x: start.x + (end.x - start.x) * k, y: start.y + (end.y - start.y) * k)
            header.mouseDragged(with: try dragEvent(.leftMouseDragged, point: point, in: view))
            view.flushPointerMove()
        }
        try over?(end)
        header.mouseUp(with: try dragEvent(.leftMouseUp, point: end, in: view))
    }
    func testDropBetweenTwoColumnsMakesAColumnThere() throws {
        for (gap, at) in [(Gap.between(0), 1), (.between(1), 2)] {
            try mounted(size) { store, view, defaults in
                try drag(.missions, to: gap, in: view)
                XCTAssertEqual(store.layout.columns.count, 4)
                XCTAssertEqual(store.layout.columns[at], [.missions])
                XCTAssertTrue(store.layout.isValid)
                XCTAssertEqual(store.layout.widths.reduce(0, +), 1, accuracy: 0.0001)
                XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, store.layout, "Survives a restart")
                let frames = ModuleID.allCases.filter { !store.layout.hidden.contains($0) }.compactMap { view.modules[$0]?.frame }
                for (index, frame) in frames.enumerated() {
                    XCTAssertGreaterThan(frame.width, 100); XCTAssertTrue(view.bounds.contains(frame))
                    XCTAssertFalse(frames[(index + 1)...].contains { $0.intersects(frame) })
                }
                XCTAssertEqual(view.columnFrames.last!.maxX, size.width - 8, accuracy: 0.5, "No space left over")
            }
        }
    }
    func testDropBeforeTheFirstAndAfterTheLastColumn() throws {
        try mounted(size) { store, view, _ in
            try drag(.map, to: .before, in: view)
            XCTAssertEqual(store.layout.columns, [[.map], [.cast, .missions], [.chat], [.systemHealth, .slack]])
        }
        try mounted(size) { store, view, _ in
            try drag(.cast, to: .after, in: view)
            XCTAssertEqual(store.layout.columns, [[.missions], [.chat], [.map, .systemHealth, .slack], [.cast]])
        }
    }
    func testAModuleAloneInItsColumnMovesTheColumn() throws {
        try mounted(size) { store, view, _ in
            let chat = store.layout.widths[1]
            try drag(.chat, to: .before, in: view)
            XCTAssertEqual(store.layout.columns, [[.chat], [.cast, .missions], [.map, .systemHealth, .slack]])
            XCTAssertEqual(store.layout.widths[0], chat, "It keeps its width")
            try drag(.chat, to: .between(0), in: view)
            XCTAssertEqual(store.layout.columns[0], [.chat], "Already that column")
        }
    }
    func testTheMarkerShowsInTheGapAndNothingReflowsUnderIt() throws {
        try mounted(size) { store, view, _ in
            let origin = store.layout, before = view.columnFrames
            try drag(.missions, to: .between(1), in: view) { point in
                XCTAssertEqual(store.layout, origin); XCTAssertEqual(view.columnFrames, before)
                let marker = try XCTUnwrap(view.previewFrame)
                XCTAssertEqual(marker.midX, point.x, accuracy: 1); XCTAssertLessThan(marker.width, 9)
                XCTAssertEqual(marker.height, before[1].height, accuracy: 1)
            }
            XCTAssertNil(view.previewFrame)
            XCTAssertEqual(store.layout.columns.count, 4)
        }
    }
    func testNearMissesStillLandInTheGapAndColumnsStillTakeDrops() throws {
        for offset in [CGFloat(-14), 14] {
            try mounted(size) { store, view, _ in
                let header = try XCTUnwrap(view.modules[.missions]?.header), frame = view.modules[.missions]!.frame
                let end = CGPoint(x: x(.between(1), view) + offset, y: 300)
                header.mouseDown(with: try dragEvent(.leftMouseDown, point: CGPoint(x: frame.midX, y: frame.minY + 16), in: view))
                header.mouseDragged(with: try dragEvent(.leftMouseDragged, point: end, in: view)); view.flushPointerMove()
                header.mouseUp(with: try dragEvent(.leftMouseUp, point: end, in: view))
                XCTAssertEqual(store.layout.columns[2], [.missions])
            }
        }
        try mounted(size) { store, view, _ in
            let header = try XCTUnwrap(view.modules[.missions]?.header), frame = view.modules[.missions]!.frame
            let end = CGPoint(x: view.columnFrames[1].midX, y: view.columnFrames[1].maxY - 20)
            header.mouseDown(with: try dragEvent(.leftMouseDown, point: CGPoint(x: frame.midX, y: frame.minY + 16), in: view))
            header.mouseDragged(with: try dragEvent(.leftMouseDragged, point: end, in: view)); view.flushPointerMove()
            header.mouseUp(with: try dragEvent(.leftMouseUp, point: end, in: view))
            XCTAssertEqual(store.layout.columns, [[.cast], [.chat, .missions], [.map, .systemHealth, .slack]])
        }
    }
    func testPickingUpByTheHandleBesideAGapDoesNotOpenAColumn() throws {
        try mounted(size) { store, view, _ in
            let origin = store.layout
            let header = try XCTUnwrap(view.modules[.missions]?.header), frame = view.modules[.missions]!.frame
            let start = CGPoint(x: frame.minX + 10, y: frame.minY + 16), end = CGPoint(x: start.x + 1, y: start.y + 40)
            header.mouseDown(with: try dragEvent(.leftMouseDown, point: start, in: view))
            header.mouseDragged(with: try dragEvent(.leftMouseDragged, point: end, in: view)); view.flushPointerMove()
            header.mouseUp(with: try dragEvent(.leftMouseUp, point: end, in: view))
            XCTAssertEqual(store.layout, origin)
        }
    }
    func testEmptyingAnAddedColumnClosesItAndUndoBringsItBack() throws {
        try mounted(size) { store, view, _ in
            let origin = store.layout, undo = UndoManager(); undo.groupsByEvent = false
            @MainActor func move(_ change: @MainActor () -> Void) { undo.beginUndoGrouping(); store.beginMove(.missions); change(); store.finishMove(undoManager: undo); undo.endUndoGrouping() }
            move { for _ in 0..<3 { store.moveByKeyboard(.right) } }
            let wide = store.layout
            XCTAssertEqual(wide.columns.count, 4); XCTAssertEqual(wide.columns[3], [.missions])
            move { store.moveByKeyboard(.left) }
            XCTAssertEqual(store.layout.columns.count, 3); XCTAssertTrue(store.layout.isValid)
            undo.undo(); XCTAssertEqual(store.layout.columns, wide.columns); XCTAssertEqual(store.layout.widths, wide.widths)
            undo.undo(); XCTAssertEqual(store.layout.columns, origin.columns); XCTAssertEqual(store.layout.widths, origin.widths)
            undo.redo(); XCTAssertEqual(store.layout.columns, wide.columns); XCTAssertEqual(store.layout.widths, wide.widths)
            store.beginMove(.map); store.moveByKeyboard(.left); store.cancelMove()
            XCTAssertEqual(store.layout.columns, wide.columns, "Cancel")
            store.apply(.default); undo.undo()
            XCTAssertTrue(store.layout.isValid, "Undo after changing view never mixes column counts")
        }
    }
    func testEveryModuleCanHaveItsOwnColumnAndResizeAndNarrow() throws {
        try mounted(CGSize(width: 2400, height: 1000)) { store, view, defaults in
            for id in [ModuleID.slack, .systemHealth] { store.restore(id) }
            for id in [ModuleID.missions, .systemHealth, .slack] { try drag(id, to: .after, in: view) }
            XCTAssertEqual(store.layout.columns.count, 6); XCTAssertTrue(store.layout.isValid)
            for boundary in 0..<5 {
                let before = store.layout.widths
                view.resizeColumns(boundary, delta: 0.02, initial: before)
                XCTAssertEqual(store.layout.widths[boundary], before[boundary] + 0.02, accuracy: 0.0001)
                XCTAssertTrue(store.layout.isValid)
            }
            store.savePreset("Six")
            let six = store.layout
            store.apply(.default); XCTAssertEqual(store.layout.columns.count, 3)
            store.applySaved("Six"); XCTAssertEqual(store.layout, six)
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedPresets["Six"], six)
            store.hide(.chat)
            XCTAssertTrue(view.modules[.chat]!.isHidden)
            XCTAssertEqual(view.columnFrames.filter { $0.width > 0 }.last!.maxX, 2400 - 8, accuracy: 0.5)
            view.setFrameSize(CGSize(width: 700, height: 900)); view.layoutSubtreeIfNeeded()
            let shown = ModuleID.allCases.filter { !store.layout.hidden.contains($0) }
            for id in shown { XCTAssertEqual(view.modules[id]!.frame.width, 684, accuracy: 1) }
            store.beginMove(.missions)
            for _ in 0..<8 { store.moveByKeyboard(.right) }
            store.cancelMove(); XCTAssertTrue(store.layout.isValid)
        }
    }
    func testANarrowWindowRefusesAColumnTooThinToUse() throws {
        try mounted(CGSize(width: 920, height: 900)) { store, view, _ in
            try drag(.missions, to: .between(0), in: view)
            XCTAssertEqual(store.layout.columns.count, 4, "Four fit at 920")
            try drag(.cast, to: .after, in: view)
            try drag(.systemHealth, to: .before, in: view)
            XCTAssertLessThanOrEqual(store.layout.columns.count, 4)
            XCTAssertTrue(store.layout.isValid)
        }
    }
    /// The previous version reads exactly three columns and knows no wider form.
    func testAnOlderVersionReadsTheLayoutFoldedToThree() throws {
        try mounted(size) { store, view, defaults in
            try drag(.missions, to: .after, in: view)
            let data = try XCTUnwrap(defaults.data(forKey: ModuleLayoutStore.storageKey))
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["columns"] as? [[String]], [["cast"], ["chat"], ["map", "systemHealth", "slack", "missions"]])
            let widths = try XCTUnwrap(object["widths"] as? [Double])
            XCTAssertEqual(widths.count, 3); XCTAssertEqual(widths.reduce(0, +), 1, accuracy: 0.0001)
            XCTAssertTrue(widths.allSatisfy { $0 >= 0.1 && $0 <= 0.8 })
            XCTAssertEqual(ModuleLayoutReader.layout(data), store.layout)
            // A damaged wider form leaves the folded one; a module from a later version is dropped.
            var damaged = object; damaged["wide"] = ["columns": [["cast"]], "widths": [1.0]]
            XCTAssertEqual(ModuleLayoutReader.layout(try JSONSerialization.data(withJSONObject: damaged))?.columns.count, 3)
            var later = object, wide = try XCTUnwrap(object["wide"] as? [String: Any])
            var columns = try XCTUnwrap(wide["columns"] as? [[String]]); columns[3].append("future"); wide["columns"] = columns
            var folded = try XCTUnwrap(object["columns"] as? [[String]]); folded[2].append("future")
            later["wide"] = wide; later["columns"] = folded
            XCTAssertEqual(ModuleLayoutReader.layout(try JSONSerialization.data(withJSONObject: later))?.columns, store.layout.columns)
        }
    }
}
