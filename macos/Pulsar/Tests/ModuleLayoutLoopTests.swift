import Foundation
import XCTest
@testable import Pulsar

/// Every module, removed from every built-in view and a saved view, comes back through the reader.
final class ModuleLayoutLoopTests: XCTestCase {
    /// A saved view unlike any built-in: four columns, its own narrow order, hidden and collapsed modules.
    private static let saved = ModuleLayout(
        columns: [[.cast], [.missions, .chat], [.map], [.systemHealth, .slack]],
        widths: [0.2, 0.3, 0.25, 0.25],
        weights: [.missions: 2, .chat: 1],
        collapsed: [.map], hidden: [.slack],
        narrow: ModuleNarrowLayout(order: [.systemHealth, .slack, .cast, .map, .chat, .missions],
                                   collapsed: [.cast, .slack], minimumHeights: [.chat: 400]))

    private static var layouts: [(name: String, layout: ModuleLayout)] {
        ModulePreset.allCases.map { ($0.rawValue, ModuleLayout.preset($0)) } + [("saved view", saved)]
    }

    /// The layout as a version that never knew `id` would have written it.
    private static func removing(_ id: ModuleID, from layout: ModuleLayout) -> ModuleLayout {
        var value = layout
        value.columns = value.columns.map { $0.filter { $0 != id } }
        value.hidden.remove(id); value.collapsed.remove(id); value.weights[id] = nil
        value.narrow?.order.removeAll { $0 == id }
        value.narrow?.collapsed.remove(id); value.narrow?.minimumHeights[id] = nil
        value.filled = nil
        return value
    }

    func testReaderRestoresEveryModuleMissingFromEveryBuiltInAndSavedView() throws {
        XCTAssertTrue(Self.saved.isValid)
        for (name, original) in Self.layouts {
            XCTAssertTrue(original.isValid, name)
            for id in ModuleID.allCases {
                let old = Self.removing(id, from: original)
                let data = try JSONEncoder().encode(old)
                let read = try XCTUnwrap(ModuleLayoutReader.layout(data), "\(name) without \(id)")
                XCTAssertTrue(read.isValid, "\(name) without \(id)")
                let all = read.columns.flatMap { $0 }
                for module in ModuleID.allCases {
                    XCTAssertEqual(all.filter { $0 == module }.count, 1, "\(name) without \(id): \(module)")
                }
                XCTAssertEqual(read.columns.count, original.columns.count, "\(name) without \(id)")
                for other in ModuleID.allCases where other != id {
                    XCTAssertEqual(read.location(other)?.column, original.location(other)?.column, "\(name) without \(id): \(other) moved")
                }
                if let narrow = read.narrow {
                    XCTAssertEqual(narrow.order.count, ModuleID.allCases.count, "\(name) without \(id)")
                    XCTAssertEqual(Set(narrow.order), Set(ModuleID.allCases), "\(name) without \(id)")
                    XCTAssertEqual(narrow.order.filter { $0 != id }, original.narrow?.order.filter { $0 != id }, "\(name) without \(id)")
                }
                XCTAssertEqual(read.hidden.subtracting([id]), original.hidden.subtracting([id]), "\(name) without \(id)")
            }
        }
    }

    func testSavedViewRowsMissingAModuleAreReadNotDropped() throws {
        for id in ModuleID.allCases {
            let old = Self.removing(id, from: Self.saved)
            let row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)))
            let data = try JSONSerialization.data(withJSONObject: ["version": 1, "views": [["name": "Mine", "layout": row]]] as [String: Any])
            let list = try XCTUnwrap(ModuleLayoutReader.views(data))
            XCTAssertEqual(list.views.map(\.name), ["Mine"], "\(id)")
            XCTAssertTrue(list.unread.isEmpty, "\(id)")
            XCTAssertTrue(list.views.first?.layout.isValid == true, "\(id)")
        }
    }

    func testEveryModuleMissingFromALayoutStartsHidden() throws {
        for (name, original) in Self.layouts {
            for id in ModuleID.allCases {
                for keepNarrow in [true, false] {
                    var old = Self.removing(id, from: original)
                    if !keepNarrow { old.narrow = nil }
                    let read = try XCTUnwrap(ModuleLayoutReader.layout(JSONEncoder().encode(old)), "\(name) without \(id)")
                    XCTAssertTrue(read.hidden.contains(id), "\(name) without \(id) (narrow: \(keepNarrow)) should start hidden")
                }
            }
        }
    }

    func testCompleteLayoutsReadBackUnchanged() throws {
        for (name, original) in Self.layouts {
            // Built-in views carry their grid; a layout from before the grid gets one made from its columns.
            XCTAssertEqual(ModuleLayoutReader.layout(try JSONEncoder().encode(original)), original.resolvingGrid, name)
            XCTAssertEqual(ModuleLayoutReader.layout(try JSONEncoder().encode(original))?.withoutGrid, original.withoutGrid, name)
        }
    }
}

/// Below the narrow breakpoint each built-in view keeps its own first module.
@MainActor
final class NarrowViewOrderTests: XCTestCase {
    private func firstOpen(_ layout: ModuleLayout) -> ModuleID? {
        let shown = ModuleGeometry.presentation(layout: layout, width: 480)
        return shown.columns[0].first { !layout.hidden.contains($0) && !shown.collapsed.contains($0) }
    }

    func testEachViewLeadsWithItsOwnModuleWhenNarrow() {
        XCTAssertEqual(firstOpen(.preset(.default)), .missions)
        XCTAssertEqual(firstOpen(.preset(.comms)), .chat)
        XCTAssertEqual(firstOpen(.preset(.mapFocus)), .map)
        for preset in ModulePreset.allCases {
            XCTAssertTrue(ModuleLayout.preset(preset).isValid, preset.rawValue)
            XCTAssertTrue(ModuleGeometry.isNarrow(layout: .preset(preset), width: 480), preset.rawValue)
        }
    }

    func testOpenNarrowModulesAreShownNotHidden() {
        for preset in ModulePreset.allCases {
            let layout = ModuleLayout.preset(preset), narrow = try! XCTUnwrap(layout.narrow)
            let open = narrow.order.filter { !narrow.collapsed.contains($0) && !layout.hidden.contains($0) }
            XCTAssertFalse(open.isEmpty, "\(preset.rawValue) opens at least one module when narrow")
            for id in open { XCTAssertNotNil(narrow.minimumHeights[id], "\(preset.rawValue) sizes its open \(id)") }
        }
    }

    /// A view stored before this change carries the standard narrow order. It is not an edit.
    func testStoredViewWithOlderNarrowOrderIsNotEdited() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite("PulsarTests.narrow.order"))
        var stored = ModuleLayout.preset(.mapFocus)
        stored.narrow = .standard
        defaults.set(try JSONEncoder().encode(stored), forKey: ModuleLayoutStore.storageKey)
        defaults.set(ModulePreset.mapFocus.rawValue, forKey: ModuleLayoutStore.storageKey + ".selected")
        let store = ModuleLayoutStore(defaults: defaults)
        XCTAssertEqual(store.currentViewKey, ModulePreset.mapFocus.rawValue)
        XCTAssertFalse(store.isEdited)
        store.apply(.mapFocus)
        XCTAssertEqual(store.layout.narrow, .mapFocus)
        XCTAssertFalse(store.isEdited)
    }
}
