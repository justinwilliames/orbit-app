import AppKit
import XCTest
@testable import Pulsar

@MainActor
final class SavedViewTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private let key = ModuleLayoutStore.storageKey
    private func store(_ body: (ModuleLayoutStore, UserDefaults) throws -> Void) rethrows {
        let name = "PulsarTests.views." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(ModuleLayoutStore(defaults: defaults), defaults)
    }
    private func arrange(_ store: ModuleLayoutStore) {
        store.drop(.missions, at: .insert(column: 2, before: .map))
        store.hide(.systemHealth); store.toggleCollapse(.map)
        store.resizeColumns(0, delta: 0.05, initial: store.layout.widths)
        store.resizeRows(.missions, .map, firstHeight: 300, secondHeight: 100)
        store.persist()
    }
    func testSaveSwitchAndRelaunchKeepTheWholeArrangement() {
        store { store, defaults in
            XCTAssertEqual(store.currentViewName, "Default"); XCTAssertFalse(store.isEdited)
            arrange(store)
            XCTAssertTrue(store.isEdited)
            let mine = store.layout
            store.savePreset("  Mine ")
            XCTAssertEqual(store.currentViewName, "Mine"); XCTAssertFalse(store.isEdited)
            store.hide(.cast); store.savePreset("Other")
            let other = store.layout
            store.applyView("Mine"); XCTAssertEqual(store.layout, mine)
            store.applyView("Default"); XCTAssertFalse(store.isEdited)
            XCTAssertEqual(store.layout.columns, ModuleLayout.preset(.default).columns)
            store.applyView("Other")
            let relaunched = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(relaunched.viewNames, ["Default", "Comms", "Map focus", "Mine", "Other"])
            XCTAssertEqual(relaunched.currentViewName, "Other"); XCTAssertEqual(relaunched.layout, other); XCTAssertFalse(relaunched.isEdited)
            relaunched.applyView("Mine"); XCTAssertEqual(relaunched.layout, mine)
            relaunched.reset(); XCTAssertEqual(relaunched.layout, .preset(.default)); XCTAssertEqual(relaunched.currentViewName, "Default")
        }
    }
    func testEditedMarkUpdateAndRename() {
        store { store, defaults in
            arrange(store); store.savePreset("Mine")
            XCTAssertEqual(ModuleMenu.viewTitle(store), "Mine")
            store.hide(.cast); XCTAssertEqual(ModuleMenu.viewTitle(store), "Mine · edited")
            store.restore(.cast); XCTAssertEqual(ModuleMenu.viewTitle(store), "Mine")
            store.hide(.cast); store.updateCurrentView(); XCTAssertFalse(store.isEdited)
            store.applyView("Default"); store.applyView("Mine"); XCTAssertTrue(store.layout.hidden.contains(.cast))
            XCTAssertFalse(store.canName("default")); XCTAssertFalse(store.canName("MINE")); XCTAssertFalse(store.canName("  "))
            XCTAssertTrue(store.canName("mine", renaming: "Mine"))
            XCTAssertFalse(store.renameView("Mine", to: "Comms"))
            XCTAssertTrue(store.renameView("Mine", to: "Yours"))
            XCTAssertEqual(store.currentViewName, "Yours")
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).currentViewName, "Yours")
        }
    }
    func testDeleteKeepsTheScreenAndUndoPutsItBackInPlace() {
        store { store, defaults in
            let undo = UndoManager(); undo.groupsByEvent = false
            store.undoManager = { undo }
            store.savePreset("One"); store.hide(.cast); store.savePreset("Two"); store.savePreset("Three")
            store.applyView("Two")
            let screen = store.layout
            undo.beginUndoGrouping(); store.deleteView("Two"); undo.endUndoGrouping()
            XCTAssertEqual(store.layout, screen); XCTAssertEqual(store.currentViewName, "Custom")
            XCTAssertEqual(store.savedViews.map(\.name), ["One", "Three"])
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedViews.map(\.name), ["One", "Three"])
            undo.undo()
            XCTAssertEqual(store.savedViews.map(\.name), ["One", "Two", "Three"]); XCTAssertEqual(store.currentViewName, "Two")
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedViews.map(\.name), ["One", "Two", "Three"])
            undo.beginUndoGrouping(); store.deleteView("One"); undo.endUndoGrouping()
            let menu = NSMenu(title: "View"), actions = ModuleMenu(store: store)
            actions.populate(menu)
            let item = menu.items.first { $0.representedObject as? String == "undelete" }!
            XCTAssertEqual(item.title, "Undo delete of “One”")
            actions.select(item)
            XCTAssertEqual(store.savedViews.map(\.name), ["One", "Two", "Three"])
            actions.populate(menu)
            XCTAssertNil(menu.items.first { $0.representedObject as? String == "undelete" })
        }
    }
    func testCorruptListKeepsTheBytesAndOneBadViewNeverHidesTheRest() throws {
        try store { store, defaults in
            store.savePreset("Good"); arrange(store); store.savePreset("Also good")
            let saved = try XCTUnwrap(defaults.data(forKey: key + ".views"))
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
            XCTAssertEqual(root["version"] as? Int, 1)
            var rows = try XCTUnwrap(root["views"] as? [Any])
            rows.insert("junk", at: 0); rows.insert(["name": "Bad", "layout": ["columns": 5]], at: 1); rows.append(["name": "", "layout": [:]])
            root["views"] = rows
            defaults.set(try JSONSerialization.data(withJSONObject: root), forKey: key + ".views")
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedViews.map(\.name), ["Good", "Also good"])
            let junk = Data("not json".utf8)
            defaults.set(junk, forKey: key + ".views")
            let recovered = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(Set(recovered.savedViews.map(\.name)), ["Good", "Also good"], "the older copy still holds them")
            XCTAssertEqual(defaults.data(forKey: key + ".views.unreadable"), junk)
            defaults.set(junk, forKey: key)
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).layout, .preset(.default))
        }
    }
    func testUnknownModulesAreIgnoredAndMissingOnesComeBackAtDefault() throws {
        let newer = #"{"version":1,"columns":[["cast","future"],["chat"],["map","slack"]],"widths":[0.3,0.4,0.3],"collapsed":["future","map"],"hidden":["slack","future"],"weights":["future",2,"cast",1.5],"narrow":{"order":["chat","future","map","cast","slack"],"collapsed":["future"],"minimumHeights":["future",100,"chat",440]}}"#
        let layout = try XCTUnwrap(ModuleLayoutReader.layout(Data(newer.utf8)))
        XCTAssertTrue(layout.isValid)
        XCTAssertEqual(layout.columns, [["cast", "missions"], ["chat"], ["map", "slack", "systemHealth"]].map { $0.map { ModuleID(rawValue: $0)! } })
        // Modules the saved layout lacked come back hidden, so a new module starts off.
        XCTAssertEqual(layout.hidden, [.slack, .missions, .systemHealth]); XCTAssertEqual(layout.collapsed, [.map])
        XCTAssertEqual(layout.weights, [.cast: 1.5]); XCTAssertEqual(layout.widths, [0.3, 0.4, 0.3])
        XCTAssertEqual(Set(layout.narrow!.order), Set(ModuleID.allCases)); XCTAssertEqual(layout.narrow!.minimumHeights, [.chat: 440])
        XCTAssertNil(ModuleLayoutReader.layout(Data(#"{"columns":[["chat","chat"],[],[]],"widths":[1]}"#.utf8)))
        XCTAssertNil(ModuleLayoutReader.layout(Data(#"{"columns":[["future"],[],[]],"version":1,"widths":[0.3,0.4,0.3]}"#.utf8)))
    }
    func testViewsFromTheOlderFormatAreCarriedOver() throws {
        try store { _, defaults in
            defaults.set(try JSONEncoder().encode(["B": ModuleLayout.preset(.comms), "A": .preset(.mapFocus)]), forKey: key + ".presets")
            let store = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(store.savedViews.map(\.name), ["A", "B"])
            store.savePreset("C")
            XCTAssertEqual(Set(try JSONDecoder().decode([String: ModuleLayout].self, from: defaults.data(forKey: key + ".presets")!).keys), ["A", "B", "C"])
        }
    }
    func testNothingIsLostGoingBackAVersionAndForwardAgain() throws {
        try store { store, defaults in
            store.savePreset("A")
            // The older app knows only .presets: it adds one view.
            var old = try XCTUnwrap(JSONSerialization.jsonObject(with: defaults.data(forKey: key + ".presets")!) as? [String: Any])
            old["X"] = old["A"]; old["Newer"] = ["columns": "unknown shape"]
            defaults.set(try JSONSerialization.data(withJSONObject: old), forKey: key + ".presets")
            let again = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(again.savedViews.map(\.name), ["A", "X"])
            again.savePreset("B")
            let presets = try XCTUnwrap(JSONSerialization.jsonObject(with: defaults.data(forKey: key + ".presets")!) as? [String: Any])
            XCTAssertEqual(Set(presets.keys), ["A", "X", "B", "Newer"])
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedViews.map(\.name), ["A", "X", "B"])
            again.deleteView("X")
            XCTAssertEqual(ModuleLayoutStore(defaults: defaults).savedViews.map(\.name), ["A", "B"], "a delete sticks")
        }
    }
    func testAnUnreadableRowSurvivesTheNextSaveAndAnUnreadableLayoutIsKept() throws {
        try store { store, defaults in
            store.savePreset("A")
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: defaults.data(forKey: key + ".views")!) as? [String: Any])
            root["views"] = (root["views"] as! [Any]) + [["name": "Future", "layout": ["shape": 9]]]
            defaults.set(try JSONSerialization.data(withJSONObject: root), forKey: key + ".views")
            let next = ModuleLayoutStore(defaults: defaults)
            next.savePreset("B")
            let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: defaults.data(forKey: key + ".views")!) as? [String: Any])
            XCTAssertEqual((saved["views"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["A", "B", "Future"])
            let junk = Data("{".utf8)
            defaults.set(junk, forKey: key)
            _ = ModuleLayoutStore(defaults: defaults)
            XCTAssertEqual(defaults.data(forKey: key + ".unreadable"), junk)
        }
    }
    func testUndoingTwoDeletesBringsBothBack() {
        store { store, _ in
            let undo = UndoManager(); undo.groupsByEvent = false; store.undoManager = { undo }
            for name in ["One", "Two", "Three"] { store.savePreset(name) }
            for name in ["One", "Two"] { undo.beginUndoGrouping(); store.deleteView(name); undo.endUndoGrouping() }
            undo.undo(); undo.undo()
            XCTAssertEqual(store.savedViews.map(\.name), ["One", "Two", "Three"])
        }
    }
    func testEverySavedViewFitsSmallWindowsAndSwitchingIsOneRearrangement() throws {
        try store { store, _ in
            arrange(store); store.savePreset("Mine")
            for width in [480.0, 700, 899, 900, 1000, 1600] {
                let size = CGSize(width: width, height: 560)
                let workspace = ModuleWorkspaceView(store: store) { _, _ in NSView() }
                let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
                window.contentView = workspace; defer { window.contentView = nil }
                workspace.frame = CGRect(origin: .zero, size: size)
                for name in store.viewNames {
                    store.applyView(name)
                    XCTAssertFalse(store.switching)
                    workspace.layoutSubtreeIfNeeded()
                    for (id, module) in workspace.modules where !module.isHidden {
                        XCTAssertGreaterThanOrEqual(module.frame.width, 80, "\(id) in \(name) at \(width)")
                        XCTAssertLessThanOrEqual(module.frame.maxX, width - 7.9)
                    }
                }
                var changes = 0
                let previous = store.changed
                store.changed = { changes += 1; previous?() }
                store.applyView("Mine"); XCTAssertEqual(changes, 1)
                store.changed = previous
            }
        }
    }
    func testShortcutsCoverTheFirstNineViewsAndNeverClash() {
        store { store, _ in
            for index in 1...8 { store.savePreset("View \(index)") }
            let menu = NSMenu(title: "View"), actions = ModuleMenu(store: store)
            actions.populate(menu)
            let keyed = menu.items.filter { !$0.keyEquivalent.isEmpty }
            let all = keyed.map { "\($0.keyEquivalentModifierMask.rawValue)+" + $0.keyEquivalent }
            XCTAssertEqual(all.count, Set(all).count)
            let views = menu.items.filter { ($0.representedObject as? String)?.hasPrefix("view:") == true }
            XCTAssertEqual(views.map(\.title), store.viewNames)
            XCTAssertEqual(views.map(\.keyEquivalent), (1...9).map(String.init) + ["", ""])
            XCTAssertEqual(views.filter { $0.state == .on }.map(\.title), ["View 8"])
            actions.select(views[1]); XCTAssertEqual(store.currentViewName, "Comms")
            let update = menu.items.first { $0.representedObject as? String == "update" }!
            XCTAssertFalse(actions.validateMenuItem(update), "a built-in view is never overwritten")
            actions.select(views[3]); store.toggle(.cast); XCTAssertTrue(actions.validateMenuItem(update))
        }
    }
    func testToolbarHasSaveViewBesideTheViewsMenuShowingTheCurrentName() async throws {
        let name = "PulsarTests.viewbar." + UUID().uuidString, defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let coordinator = ModuleToolbar.Coordinator(store: store, viewModel: DashboardViewModel())
        coordinator.install(on: window)
        let items = try XCTUnwrap(window.toolbar?.items)
        XCTAssertEqual(items.suffix(3).map(\.label), ["Save view", "Layout", "Settings"])
        let popup = try XCTUnwrap(items.first { $0.label == "Layout" }?.view as? NSPopUpButton)
        XCTAssertEqual(popup.accessibilityLabel(), "Views"); XCTAssertEqual(popup.item(at: 0)?.title, "Default")
        store.hide(.cast)
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertEqual(popup.item(at: 0)?.title, "Default · edited")
        store.savePreset("Mine")
        try await SafeSleep.sleep(.milliseconds(60))
        XCTAssertEqual(popup.item(at: 0)?.title, "Mine")
        var asked = 0
        let token = NotificationCenter.default.addObserver(forName: ModuleMenu.saveRequested, object: nil, queue: nil) { _ in asked += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        let save = try XCTUnwrap(items.first { $0.label == "Save view" })
        XCTAssertTrue(NSApp.sendAction(save.action!, to: save.target, from: save)); XCTAssertEqual(asked, 1)
    }
    func testBuiltInRoutesUseRawValueNotTitle() {
        store { store, _ in
            let menu = NSMenu(title: "View"), actions = ModuleMenu(store: store)
            actions.populate(menu)
            let views = menu.items.filter { ($0.representedObject as? String)?.hasPrefix("view:") == true }
            for (index, preset) in ModulePreset.allCases.enumerated() {
                XCTAssertEqual(views[index].representedObject as? String, "view:" + preset.rawValue)
                XCTAssertEqual(views[index].title, preset.title)
                XCTAssertEqual(store.viewTitle(preset.rawValue), preset.title)
                actions.select(views[index])
                XCTAssertEqual(store.selectedPreset, preset); XCTAssertEqual(store.currentViewKey, preset.rawValue)
                XCTAssertEqual(store.currentViewName, preset.title)
            }
        }
    }
    func testSavedViewNamesCannotTakeABuiltInKeyOrTitle() {
        store { store, _ in
            for preset in ModulePreset.allCases {
                for name in [preset.rawValue, preset.title, preset.title.uppercased(), " " + preset.rawValue + " "] {
                    XCTAssertFalse(store.canName(name), name)
                    store.savePreset(name)
                    XCTAssertTrue(store.savedViews.isEmpty, name)
                }
            }
            XCTAssertTrue(store.canName("Mine"))
        }
    }
}
