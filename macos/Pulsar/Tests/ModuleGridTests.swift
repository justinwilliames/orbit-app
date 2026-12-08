import AppKit
import XCTest
@testable import Pulsar

/// The 6 x 6 grid: limits, moves, resizes, showing modules, migration and per-view persistence.
@MainActor
final class ModuleGridTests: XCTestCase {
    override func setUp() async throws { _ = NSApplication.shared }
    private func store(_ body: (ModuleLayoutStore, UserDefaults) throws -> Void) rethrows {
        let name = "PulsarTests.grid." + UUID().uuidString
        let defaults = TestDefaults.suite(name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(ModuleLayoutStore(defaults: defaults), defaults)
    }

    func testEveryBuiltInViewHasAValidGridWithTheNavWhereItFits() {
        for preset in ModulePreset.allCases {
            let layout = ModuleLayout.preset(preset)
            let grid = try! XCTUnwrap(layout.grid)
            XCTAssertTrue(grid.isValid(hidden: layout.hidden), preset.rawValue)
            XCTAssertEqual(Set(grid.rects.keys), Set(GridKey.all), preset.rawValue)
            XCTAssertTrue(layout.isValid, preset.rawValue)
        }
        XCTAssertEqual(ModuleGrid.preset(.default)[.nav], GridRect(0, 0, 1, 6), "left rail")
        XCTAssertEqual(ModuleGrid.preset(.comms)[.nav], GridRect(0, 0, 6, 1), "top strip")
        XCTAssertEqual(ModuleGrid.preset(.mapFocus)[.nav], GridRect(5, 0, 1, 6), "right rail")
        XCTAssertTrue(ModuleGrid.preset(.comms).navIsStrip)
        XCTAssertFalse(ModuleGrid.preset(.default).navIsStrip)
    }

    func testLimitsTableClampsEverySpan() {
        for key in GridKey.all where key != .nav {
            let limits = ModuleGridLimits.table[key]!
            XCTAssertGreaterThanOrEqual(limits.minColumns * limits.minRows, 2, "\(key) never sits at 1 x 1")
            XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 1, 1), for: key).columnSpan, limits.minColumns)
            XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 1, 1), for: key).rowSpan, limits.minRows)
            XCTAssertEqual(ModuleGridLimits.clamp(GridRect(3, 3, 6, 6), for: key), GridRect(6 - limits.maxColumns, 6 - limits.maxRows, limits.maxColumns, limits.maxRows))
        }
        XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 6, 6), for: .module(.systemHealth)).columnSpan, 3)
        XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 1, 1), for: .module(.map)), GridRect(0, 0, 2, 2))
        // The nav is a rail one column wide, three to six rows, or a strip one row high, three to six columns.
        XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 1, 2), for: .nav), GridRect(0, 0, 1, 3))
        XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 2, 1), for: .nav), GridRect(0, 0, 3, 1))
        XCTAssertEqual(ModuleGridLimits.clamp(GridRect(0, 0, 3, 4), for: .nav).columnSpan, 1)
    }

    func testMovingIntoFreeSpaceSnapsAndAnOccupiedPlaceIsRefused() {
        var grid = ModuleGrid.preset(.default)
        let hidden: Set<ModuleID> = [.slack]
        // Full grid: a plain move onto another module is refused.
        XCTAssertNil(grid.moving(.module(.cast), toColumn: 3, row: 0, hidden: hidden))
        // Make room, then the move lands on whole cells.
        grid = grid.resizing(.module(.map), edges: .bottom, toColumnLine: 0, rowLine: 2, hidden: hidden)
        XCTAssertEqual(grid[.module(.map)], GridRect(4, 0, 2, 2))
        let moved = try! XCTUnwrap(grid.moving(.module(.systemHealth), toColumn: 4, row: 2, hidden: hidden))
        XCTAssertEqual(moved[.module(.systemHealth)], GridRect(4, 2, 2, 2))
        XCTAssertTrue(moved.isValid(hidden: hidden))
        // Off the edge is pulled back inside.
        let edge = try! XCTUnwrap(grid.moving(.module(.systemHealth), toColumn: 9, row: 9, hidden: hidden))
        XCTAssertEqual(edge[.module(.systemHealth)], GridRect(4, 4, 2, 2))
    }

    func testDroppingOnAModuleSwapsPlacesWithinEachOnesLimits() {
        let grid = ModuleGrid.preset(.default), hidden: Set<ModuleID> = [.slack]
        let same = try! XCTUnwrap(grid.swapping(.module(.cast), with: .module(.missions), hidden: hidden))
        XCTAssertEqual(same[.module(.cast)], GridRect(1, 3, 1, 3)); XCTAssertEqual(same[.module(.missions)], GridRect(1, 0, 1, 3))
        let swapped = try! XCTUnwrap(grid.swapping(.module(.chat), with: .module(.map), hidden: hidden))
        XCTAssertEqual(swapped[.module(.chat)], GridRect(4, 0, 2, 4)); XCTAssertEqual(swapped[.module(.map)], GridRect(2, 0, 2, 6))
        XCTAssertTrue(swapped.isValid(hidden: hidden))
        // Pulsar chat needs two columns; the one-column Agents slot can't take it.
        XCTAssertNil(grid.swapping(.module(.cast), with: .module(.chat), hidden: hidden))
        // The map needs two columns; the one-column Agents slot can't take it.
        XCTAssertNil(grid.swapping(.module(.map), with: .module(.cast), hidden: hidden))
        // System Health is at most 3 x 3: swapped into the map's four-row slot it keeps three rows.
        let health = try! XCTUnwrap(grid.swapping(.module(.systemHealth), with: .module(.map), hidden: hidden))
        XCTAssertEqual(health[.module(.systemHealth)], GridRect(4, 0, 2, 3)); XCTAssertEqual(health[.module(.map)], GridRect(4, 4, 2, 2))
    }

    func testResizePushesNeighboursUntilTheirLimitsThenStops() {
        let grid = ModuleGrid.preset(.default), hidden: Set<ModuleID> = [.slack]
        // Chat's right edge into the map: the map gives up one column, then stops at its two-column minimum.
        let wider = grid.resizing(.module(.chat), edges: .right, toColumnLine: 5, rowLine: 0, hidden: hidden)
        XCTAssertEqual(wider, grid, "the map can't drop below two columns, and System Health shares the edge")
        // Agents' bottom edge pushes Missions down by one row; Missions stops at two.
        let taller = grid.resizing(.module(.cast), edges: .bottom, toColumnLine: 0, rowLine: 6, hidden: hidden)
        XCTAssertEqual(taller[.module(.cast)], GridRect(1, 0, 1, 4))
        XCTAssertEqual(taller[.module(.missions)], GridRect(1, 4, 1, 2))
        XCTAssertTrue(taller.isValid(hidden: hidden))
        // Shrinking leaves free cells and never moves a neighbour.
        let shorter = grid.resizing(.module(.map), edges: .bottom, toColumnLine: 0, rowLine: 2, hidden: hidden)
        XCTAssertEqual(shorter[.module(.map)], GridRect(4, 0, 2, 2)); XCTAssertEqual(shorter[.module(.systemHealth)], GridRect(4, 4, 2, 2))
        // A corner moves both axes as far as each allows. Health maxes out at 3 x 3.
        let corner = shorter.resizing(.module(.systemHealth), edges: [.top, .left], toColumnLine: 0, rowLine: 0, hidden: hidden)
        // Leftward it would squeeze Pulsar chat below two columns, so only the top edge moves.
        XCTAssertEqual(corner[.module(.systemHealth)], GridRect(4, 3, 2, 3))
        XCTAssertTrue(corner.isValid(hidden: hidden))
        // The nav stays one column wide.
        XCTAssertEqual(grid.resizing(.nav, edges: .right, toColumnLine: 3, rowLine: 0, hidden: hidden)[.nav], GridRect(0, 0, 1, 6))
    }

    func testShowingAModuleMakesRoomWithoutOverlap() {
        for preset in ModulePreset.allCases {
            let layout = ModuleLayout.preset(preset)
            for id in layout.hidden {
                var hidden = layout.hidden; hidden.remove(id)
                let grid = layout.grid!.revealing(.module(id), hidden: hidden)
                XCTAssertTrue(grid.isValid(hidden: hidden), "\(preset.rawValue) showing \(id)")
            }
        }
        // Every module, hidden then shown in turn, in every view.
        for preset in ModulePreset.allCases {
            var layout = ModuleLayout.preset(preset)
            for id in ModuleID.allCases {
                layout.hidden.remove(id)
                layout.grid = layout.grid!.revealing(.module(id), hidden: layout.hidden)
                XCTAssertTrue(layout.grid!.isValid(hidden: layout.hidden), "\(preset.rawValue) +\(id)")
            }
        }
    }

    func testStoreRevealAndToggleNavKeepTheGridValid() {
        store { store, _ in
            store.reveal(.slack)
            XCTAssertTrue(store.layout.grid!.isValid(hidden: store.layout.hidden))
            XCTAssertFalse(store.layout.hidden.contains(.slack))
            store.toggleNav(); XCTAssertFalse(store.navShown)
            XCTAssertTrue(store.layout.grid!.isValid(hidden: store.layout.hidden))
            store.toggleNav(); XCTAssertTrue(store.navShown)
            XCTAssertTrue(store.layout.grid!.isValid(hidden: store.layout.hidden))
        }
    }

    func testEachBuiltInViewKeepsItsOwnGridAcrossSwitchesAndLaunches() {
        store { store, defaults in
            let hidden = store.layout.hidden
            let resized = store.layout.grid!.resizing(.module(.map), edges: .bottom, toColumnLine: 0, rowLine: 2, hidden: hidden)
            store.setGrid(resized)
            XCTAssertFalse(store.isEdited, "placement in a built-in view is kept, not an edit")
            store.apply(.comms)
            XCTAssertEqual(store.layout.grid, ModuleGrid.preset(.comms))
            store.apply(.default)
            XCTAssertEqual(store.layout.grid, resized)
            let relaunched = ModuleLayoutStore(defaults: defaults)
            relaunched.apply(.comms); relaunched.apply(.default)
            XCTAssertEqual(relaunched.layout.grid, resized)
            relaunched.reset()
            XCTAssertEqual(relaunched.layout.grid, ModuleGrid.preset(.default))
        }
    }

    func testSavedViewsKeepTheirGrid() {
        store { store, defaults in
            let grid = store.layout.grid!.resizing(.module(.chat), edges: .left, toColumnLine: 1, rowLine: 0, hidden: store.layout.hidden)
            store.setGrid(store.layout.grid!.resizing(.module(.cast), edges: .bottom, toColumnLine: 0, rowLine: 4, hidden: store.layout.hidden))
            store.savePreset("Tall agents")
            let saved = store.layout.grid
            store.setGrid(grid); store.apply(.comms)
            let relaunched = ModuleLayoutStore(defaults: defaults)
            relaunched.applySaved("Tall agents")
            XCTAssertEqual(relaunched.layout.grid, saved)
        }
    }

    func testColumnLayoutsMigrateWithoutLosingAModule() throws {
        let old: [ModuleLayout] = [
            ModuleLayout(columns: [[.missions, .cast], [.chat], [.map, .slack, .systemHealth]], widths: [0.23, 0.49, 0.28],
                         weights: [.missions: 3, .cast: 1], collapsed: [.cast], hidden: [.systemHealth]),
            ModuleLayout(columns: [[.cast], [.missions, .chat], [.map], [.systemHealth, .slack]], widths: [0.2, 0.3, 0.25, 0.25],
                         weights: [.missions: 2, .chat: 1], hidden: [.slack]),
            ModuleLayout(columns: [[.cast], [.missions], [.chat], [.map], [.systemHealth], [.slack]],
                         widths: [1, 1, 1, 1, 1, 1].map { $0 / 6 }),
            ModuleLayout(columns: [[.cast, .missions, .chat, .map, .systemHealth, .slack], [], []], widths: [0.5, 0.25, 0.25]),
        ] + ModulePreset.allCases.map { ModuleLayout.preset($0).withoutGrid }
        for layout in old {
            XCTAssertTrue(layout.isValid)
            let grid = ModuleGrid.migrating(layout)
            XCTAssertTrue(grid.isValid(hidden: layout.hidden), "\(layout.columns)")
            XCTAssertEqual(Set(grid.rects.keys), Set(GridKey.all))
            XCTAssertEqual(grid[.nav], GridRect(0, 0, 1, 6))
            // Read back through the reader exactly as a stored `modules.layout.v1` value.
            let read = try XCTUnwrap(ModuleLayoutReader.layout(JSONEncoder().encode(layout)))
            XCTAssertEqual(read.grid, grid); XCTAssertEqual(read.withoutGrid, layout)
        }
        // Columns left to right stay left to right.
        let grid = ModuleGrid.migrating(old[0])
        XCTAssertLessThan(grid[.module(.missions)]!.column, grid[.module(.chat)]!.column)
        XCTAssertLessThan(grid[.module(.chat)]!.column, grid[.module(.map)]!.column)
        XCTAssertLessThan(grid[.module(.missions)]!.row, grid[.module(.cast)]!.row)
    }

    func testOlderVersionsStillReadAGridLayout() throws {
        var layout = ModuleLayout.preset(.default)
        layout.grid = layout.grid!.resizing(.module(.map), edges: .bottom, toColumnLine: 0, rowLine: 2, hidden: layout.hidden)
        let data = try JSONEncoder().encode(layout)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // The columns an older version reads are still there and valid; the grid is one extra key.
        let columns = try XCTUnwrap(object["columns"] as? [[String]])
        XCTAssertEqual(Set(columns.flatMap { $0 }), Set(ModuleID.allCases.map(\.rawValue)))
        XCTAssertFalse(columns.flatMap { $0 }.contains("nav"))
        let grid = try XCTUnwrap(object["grid"] as? [String: Any])
        XCTAssertEqual(grid["version"] as? Int, 1)
        var older = object; older.removeValue(forKey: "grid")
        let legacy = try JSONDecoder().decode(ModuleLayout.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertTrue(legacy.isValid)
        // A grid from a newer version naming an unknown item, or a broken grid, still opens.
        var future = object
        var futureGrid = grid; var rects = futureGrid["rects"] as! [String: Any]; rects["usage"] = ["column": 0, "row": 0, "columnSpan": 1, "rowSpan": 1]
        futureGrid["rects"] = rects; future["grid"] = futureGrid
        let read = try XCTUnwrap(ModuleLayoutReader.layout(JSONSerialization.data(withJSONObject: future)))
        XCTAssertEqual(read.grid, layout.grid)
        var broken = object; broken["grid"] = ["version": 1, "rects": ["chat": ["column": 0, "row": 0, "columnSpan": 6, "rowSpan": 6]]]
        let repaired = try XCTUnwrap(ModuleLayoutReader.layout(JSONSerialization.data(withJSONObject: broken)))
        XCTAssertTrue(repaired.grid!.isValid(hidden: repaired.hidden))
    }

    func testMinimumSpansFitTheirContentAtFullAndSeventyPercent() {
        let size = CGSize(width: DesignTokens.Layout.windowWidth, height: DesignTokens.Layout.windowHeight)
        for scale in [1.0, 0.75, 0.70] {
            for key in GridKey.all {
                // The item alone at its smallest spans, beside a rail in the first column.
                var grid = ModuleGrid.preset(.default)
                let limits = ModuleGridLimits.table[key]!
                for other in GridKey.all where other != key && other != .nav { grid.rects[other] = GridRect(5, 5, 1, 1) }
                grid.rects[key] = key == .nav ? GridRect(0, 0, 1, limits.minRows) : GridRect(1, 0, limits.minColumns, limits.minRows)
                let hidden = Set(ModuleID.allCases.filter { GridKey.module($0) != key })
                let frame = ModuleGridGeometry.frames(grid: grid, hidden: hidden, size: size, scale: scale).items[key]!
                let need = ModuleGridLimits.minimumContent[key]!
                XCTAssertGreaterThanOrEqual(frame.width, need.width * scale, "\(key) at \(scale)")
                XCTAssertGreaterThanOrEqual(frame.height, need.height * scale, "\(key) at \(scale)")
            }
        }
    }

    func testGeometryGivesTheRailItsWidthAndClearsTheWindowButtons() {
        let size = CGSize(width: 1280, height: 820)
        let rail = ModuleGridGeometry.frames(grid: .preset(.default), hidden: [.slack], size: size)
        XCTAssertEqual(rail.items[.nav]!.minX, 0); XCTAssertEqual(rail.items[.nav]!.minY, 0)
        XCTAssertEqual(rail.items[.nav]!.width, ModuleGridGeometry.railWidth)
        XCTAssertEqual(rail.items[.nav]!.height, size.height)
        let zone = CGRect(origin: .zero, size: ModuleGridGeometry.windowButtons)
        for (key, frame) in rail.items where key != .nav && key != .module(.slack) { XCTAssertFalse(frame.intersects(zone), "\(key)") }
        let strip = ModuleGridGeometry.frames(grid: .preset(.comms), hidden: ModuleLayout.preset(.comms).hidden, size: size)
        XCTAssertEqual(strip.items[.nav]!.minY, 0); XCTAssertEqual(strip.items[.nav]!.width, size.width)
        XCTAssertEqual(strip.items[.nav]!.height, ModuleGridGeometry.stripHeight + ModuleGridGeometry.gutter)
        let right = ModuleGridGeometry.frames(grid: .preset(.mapFocus), hidden: [.slack], size: size)
        XCTAssertEqual(right.items[.nav]!.maxX, size.width)
        XCTAssertGreaterThanOrEqual(right.items[.module(.map)]!.minY, ModuleGridGeometry.windowButtons.height)
        // At 70% the rail is narrower and the grid drops below the window buttons.
        let small = ModuleGridGeometry.frames(grid: .preset(.default), hidden: [.slack], size: size, scale: 0.7)
        XCTAssertEqual(small.items[.nav]!.width, (ModuleGridGeometry.railWidth * 0.7).rounded())
        for (key, frame) in small.items where key != .nav && key != .module(.slack) { XCTAssertFalse(frame.intersects(zone), "\(key) at 70%") }
        // No two shown items overlap, in any view.
        for preset in ModulePreset.allCases {
            let layout = ModuleLayout.preset(preset)
            let frames = ModuleGridGeometry.frames(grid: layout.grid!, hidden: layout.hidden, size: size)
            let shown = layout.grid!.shownKeys(hidden: layout.hidden)
            for (index, a) in shown.enumerated() { for b in shown.dropFirst(index + 1) { XCTAssertFalse(frames.items[a]!.intersects(frames.items[b]!), "\(a) \(b)") } }
        }
    }

    func testApportionKeepsMinimumsAndTotals() {
        XCTAssertEqual(ModuleGrid.apportion([0.24, 0.48, 0.28], total: 5, minimums: [1, 2, 2]), [1, 2, 2])
        XCTAssertEqual(ModuleGrid.apportion([1, 1], total: 6, minimums: [2, 2]), [3, 3])
        XCTAssertEqual(ModuleGrid.apportion([3, 1], total: 6, minimums: [2, 2]), [4, 2])
        XCTAssertEqual(ModuleGrid.apportion([1, 1, 1, 1], total: 6, minimums: [2, 2, 2, 2]).reduce(0, +), 6)
    }
}
