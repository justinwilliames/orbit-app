import AppKit
import XCTest
@testable import Pulsar

/// The layout API the Orchestrator seat drives: GET /layout and POST /layout.
@MainActor
final class LayoutRemoteTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private func store(_ body: (ModuleLayoutStore) throws -> Void) rethrows {
        let name = "PulsarTests.remote." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(ModuleLayoutStore(defaults: defaults))
    }
    private func plan(_ actions: [[String: Any]], views: [String] = []) throws -> LayoutRemote.Plan {
        try LayoutRemote.plan(["actions": actions], viewKey: { name in
            ModulePreset.named(name)?.rawValue ?? views.first { $0.caseInsensitiveCompare(name) == .orderedSame }
        }, canSave: { ModulePreset.named($0) == nil && !$0.isEmpty })
    }
    private func failure(_ body: () throws -> Any) -> LayoutRemote.Failure? {
        do { _ = try body(); return nil } catch { return error as? LayoutRemote.Failure }
    }

    // MARK: Names and parsing

    func testModulesResolveByIdTitleOrCommonName() {
        XCTAssertEqual(LayoutRemote.module("slack"), .slack)
        XCTAssertEqual(LayoutRemote.module("Live map"), .map)
        XCTAssertEqual(LayoutRemote.module("the map"), nil)
        XCTAssertEqual(LayoutRemote.module("Pulsar"), .chat)
        XCTAssertEqual(LayoutRemote.module("orchestrator"), .chat)
        XCTAssertEqual(LayoutRemote.module("system_health"), .systemHealth)
        XCTAssertEqual(LayoutRemote.module("systemHealth"), .systemHealth)
        XCTAssertEqual(LayoutRemote.module("Agents"), .cast)
        XCTAssertNil(LayoutRemote.module(3))
    }

    func testPlanReadsEveryOpAndKeepsOrder() throws {
        let plan = try plan([["op": "preset", "name": "map focus"],
                             ["op": "move", "module": "slack", "to": ["column": 0, "index": 1]],
                             ["op": "move", "module": "cast", "to": ["newColumnAt": 3]],
                             ["op": "resize", "module": "map", "width": 0.5, "height": 0.7],
                             ["op": "resize", "module": "chat", "widthBy": -0.1],
                             ["op": "hide", "module": "missions"], ["op": "show", "module": "health"],
                             ["op": "collapse", "module": "agents"], ["op": "expand", "module": "slack"],
                             ["op": "save_view", "name": "Focus"]])
        XCTAssertEqual(plan.view, "Map focus")
        XCTAssertEqual(plan.saveAs, "Focus")
        XCTAssertEqual(plan.edits, [.move(.slack, column: 0, index: 1), .moveToNewColumn(.cast, boundary: 3),
                                    .width(.map, 0.5), .height(.map, 0.7), .widthBy(.chat, -0.1),
                                    .hide(.missions), .show(.systemHealth), .collapse(.cast), .expand(.slack)])
        // One action object works without the list.
        let single = try LayoutRemote.plan(["op": "hide", "module": "slack"], viewKey: { _ in nil }, canSave: { _ in true })
        XCTAssertEqual(single.edits, [.hide(.slack)])
    }

    func testPlanRefusesWithTheActionThatFailed() {
        XCTAssertEqual(failure { try self.plan([["op": "hide", "module": "slack"], ["op": "fly", "module": "map"]]) }?.action, 1)
        XCTAssertEqual(failure { try self.plan([["op": "hide", "module": "telescope"]]) }?.action, 0)
        XCTAssertTrue(failure { try self.plan([["op": "preset", "name": "Nope"]]) }?.message.contains("Unknown view") == true)
        // A view switch goes first; a save goes last; a built-in name can't be saved over.
        XCTAssertNotNil(failure { try self.plan([["op": "hide", "module": "slack"], ["op": "preset", "name": "Comms"]]) })
        XCTAssertNotNil(failure { try self.plan([["op": "save_view", "name": "A"], ["op": "hide", "module": "slack"]]) })
        XCTAssertNotNil(failure { try self.plan([["op": "save_view", "name": "Default"]]) })
        XCTAssertTrue(failure { try self.plan([["op": "move", "module": "map", "to": ["grid": ["column": 0]]]]) }?.message.contains("Grid") == true)
        XCTAssertNotNil(failure { try self.plan([["op": "resize", "module": "map"]]) })
        XCTAssertNotNil(failure { try self.plan([["op": "resize", "module": "map", "width": "big"]]) })
        XCTAssertNotNil(failure { try LayoutRemote.plan(["actions": []], viewKey: { _ in nil }, canSave: { _ in true }) })
        XCTAssertNotNil(failure { try LayoutRemote.plan("nope", viewKey: { _ in nil }, canSave: { _ in true }) })
    }

    // MARK: Validation

    func testWidthStaysWithinEachColumnsLimits() throws {
        let start = ModuleLayout.preset(.default)
        let wider = try LayoutRemote.applying([.width(.map, 0.5)], to: start)
        XCTAssertEqual(wider.widths[2], 0.5, accuracy: 1e-9)
        XCTAssertEqual(wider.widths.reduce(0, +), 1, accuracy: 1e-9)
        XCTAssertTrue(wider.widths.allSatisfy { $0 >= 0.1 - 1e-9 && $0 <= 0.8 + 1e-9 })
        XCTAssertTrue(wider.isValid)
        // The other two keep their proportions: 0.24 : 0.48.
        XCTAssertEqual(wider.widths[0] / wider.widths[1], 0.5, accuracy: 1e-6)
        // A large width pins the narrowest column at the minimum instead of below it.
        let wide = try LayoutRemote.applying([.width(.chat, 0.75)], to: start)
        XCTAssertEqual(wide.widths[1], 0.75, accuracy: 1e-9)
        XCTAssertTrue(wide.widths.allSatisfy { $0 >= 0.1 - 1e-9 }, "\(wide.widths)")
        // Past the limits is refused, with the limit named.
        let over = failure { try LayoutRemote.applying([.width(.map, 0.9)], to: start) }
        XCTAssertTrue(over?.message.contains("0.80") == true, over?.message ?? "")
        XCTAssertNotNil(failure { try LayoutRemote.applying([.width(.map, 0.05)], to: start) })
        // A step grows from the current width.
        let step = try LayoutRemote.applying([.widthBy(.map, 0.1)], to: start)
        XCTAssertEqual(step.widths[2], 0.38, accuracy: 1e-9)
        XCTAssertNotNil(failure { try LayoutRemote.applying([.widthBy(.map, 0.6)], to: start) })
    }

    func testWidthRefusesWhenTheOtherColumnsCannotFit() {
        // Six columns at the 0.1 minimum leave at most 0.5 for one of them.
        var six = ModuleLayout.preset(.default)
        six.columns = ModuleID.allCases.map { [$0] }
        six.widths = Array(repeating: 1 / 6, count: 6)
        XCTAssertTrue(six.isValid)
        XCTAssertNoThrow(try LayoutRemote.applying([.width(.map, 0.5)], to: six))
        let refused = failure { try LayoutRemote.applying([.width(.map, 0.6)], to: six) }
        XCTAssertTrue(refused?.message.contains("other columns") == true, refused?.message ?? "")
    }

    func testHeightNeedsTwoOpenModulesAndStaysInRange() throws {
        var start = ModuleLayout.preset(.default)
        let taller = try LayoutRemote.applying([.height(.missions, 0.7)], to: start)
        XCTAssertEqual(LayoutRemote.heightShare(of: .missions, in: taller)!, 0.7, accuracy: 1e-9)
        XCTAssertEqual(LayoutRemote.heightShare(of: .cast, in: taller)!, 0.3, accuracy: 1e-9)
        XCTAssertNotNil(failure { try LayoutRemote.applying([.height(.missions, 0.95)], to: start) })
        // Chat is alone in its column.
        XCTAssertTrue(failure { try LayoutRemote.applying([.height(.chat, 0.5)], to: start) }?.message.contains("only open module") == true)
        // Hidden: Slack in the default view.
        XCTAssertNotNil(failure { try LayoutRemote.applying([.height(.slack, 0.5)], to: start) })
        start.collapsed.insert(.cast)
        XCTAssertNotNil(failure { try LayoutRemote.applying([.height(.missions, 0.5)], to: start) })
    }

    func testMovesShowTheModuleAndRejectMissingColumns() throws {
        let start = ModuleLayout.preset(.default)
        let moved = try LayoutRemote.applying([.move(.slack, column: 0, index: 0)], to: start)
        XCTAssertEqual(moved.columns[0].first, .slack)
        XCTAssertFalse(moved.hidden.contains(.slack), "moving a hidden module shows it")
        let order = try XCTUnwrap(moved.narrow?.order)
        XCTAssertLessThan(order.firstIndex(of: .slack)!, order.firstIndex(of: .cast)!, "the narrow order follows")
        XCTAssertTrue(moved.isValid)
        let end = try LayoutRemote.applying([.move(.map, column: 0, index: nil)], to: start)
        XCTAssertEqual(end.columns[0].last, .map)
        XCTAssertNotNil(failure { try LayoutRemote.applying([.move(.map, column: 5, index: nil)], to: start) })
        XCTAssertNotNil(failure { try LayoutRemote.applying([.move(.map, column: 0, index: 9)], to: start) })
        let opened = try LayoutRemote.applying([.moveToNewColumn(.map, boundary: 0)], to: start)
        XCTAssertEqual(opened.columns.count, 4); XCTAssertEqual(opened.columns[0], [.map]); XCTAssertTrue(opened.isValid)
        // Chat is alone in its column already.
        XCTAssertNotNil(failure { try LayoutRemote.applying([.moveToNewColumn(.chat, boundary: 1)], to: start) })
    }

    func testHidingEverythingIsRefusedAndTheFailureNamesTheAction() {
        let all = ModuleID.allCases.map { LayoutRemote.Edit.hide($0) }
        XCTAssertNotNil(failure { try LayoutRemote.applying(all, to: .preset(.default)) })
        let named = failure { try LayoutRemote.applying([.show(.slack), .width(.map, 2)], to: .preset(.default), offset: 1) }
        XCTAssertEqual(named?.action, 2)
    }

    // MARK: Store: apply live, all or nothing

    func testApplyChangesTheLiveLayoutAndSnapshotShowsIt() throws {
        try store { store in
            let before = store.remoteSnapshot()
            XCTAssertEqual((before["view"] as? [String: Any])?["name"] as? String, "Default")
            let result = store.applyRemote(["actions": [["op": "move", "module": "slack", "to": ["column": 0]],
                                                        ["op": "resize", "module": "map", "widthBy": 0.1]]])
            XCTAssertEqual(result.status, 200, "\(result.body)")
            XCTAssertEqual(store.layout.location(.slack)?.column, 0)
            XCTAssertFalse(store.layout.hidden.contains(.slack))
            XCTAssertEqual(store.layout.widths[2], 0.38, accuracy: 1e-9)
            XCTAssertTrue(store.isEdited)
            let modules = try XCTUnwrap((result.body["layout"] as? [String: Any])?["modules"] as? [[String: Any]])
            let slack = try XCTUnwrap(modules.first { $0["id"] as? String == "slack" })
            XCTAssertEqual((slack["position"] as? [String: Int])?["column"], 0)
            XCTAssertEqual(slack["shown"] as? Bool, true)
            // Saved to defaults: a relaunch keeps it.
            XCTAssertTrue(JSONSerialization.isValidJSONObject(store.remoteSnapshot()))
        }
    }

    func testRefusedRequestChangesNothing() {
        store { store in
            let before = store.layout
            let result = store.applyRemote(["actions": [["op": "move", "module": "slack", "to": ["column": 0]],
                                                        ["op": "resize", "module": "map", "width": 0.95]]])
            XCTAssertEqual(result.status, 422)
            XCTAssertEqual(result.body["action"] as? Int, 1)
            XCTAssertEqual(store.layout, before)
        }
    }

    func testPresetEditsAndSaveInOneRequest() throws {
        try store { store in
            let result = store.applyRemote(["actions": [["op": "preset", "name": "map focus"],
                                                        ["op": "hide", "module": "cast"],
                                                        ["op": "save_view", "name": "Focus"]]])
            XCTAssertEqual(result.status, 200, "\(result.body)")
            XCTAssertEqual(store.currentViewName, "Focus")
            XCTAssertEqual(store.layout.columns, ModuleLayout.preset(.mapFocus).columns)
            XCTAssertTrue(store.layout.hidden.contains(.cast))
            XCTAssertEqual(store.savedViews.map(\.name), ["Focus"])
            // Saved views switch by name too, then reset returns to Default.
            XCTAssertEqual(store.applyRemote(["op": "preset", "name": "Default"]).status, 200)
            XCTAssertEqual(store.applyRemote(["op": "preset", "name": "focus"]).status, 200)
            XCTAssertEqual(store.currentViewName, "Focus")
            XCTAssertEqual(store.applyRemote(["op": "reset"]).status, 200)
            XCTAssertEqual(store.layout, .preset(.default))
            // Overwriting a saved view of the same name is allowed; a built-in name is not.
            XCTAssertEqual(store.applyRemote(["op": "save_view", "name": "Focus"]).status, 200)
            XCTAssertEqual(store.applyRemote(["op": "save_view", "name": "Comms"]).status, 422)
        }
    }
}
