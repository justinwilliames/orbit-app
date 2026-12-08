import CoreGraphics
import Foundation

/// One rectangle on the workspace grid, counted in cells from the top-left.
struct GridRect: Codable, Equatable, Hashable {
    static let size = 6
    var column: Int
    var row: Int
    var columnSpan: Int
    var rowSpan: Int

    init(_ column: Int, _ row: Int, _ columnSpan: Int, _ rowSpan: Int) {
        self.column = column; self.row = row; self.columnSpan = columnSpan; self.rowSpan = rowSpan
    }
    /// Exclusive ends.
    var maxColumn: Int { column + columnSpan }
    var maxRow: Int { row + rowSpan }
    var area: Int { columnSpan * rowSpan }
    var isInBounds: Bool {
        column >= 0 && row >= 0 && columnSpan >= 1 && rowSpan >= 1 && maxColumn <= Self.size && maxRow <= Self.size
    }
    func intersects(_ other: GridRect) -> Bool {
        column < other.maxColumn && other.column < maxColumn && row < other.maxRow && other.row < maxRow
    }
    func contains(column c: Int, row r: Int) -> Bool { c >= column && c < maxColumn && r >= row && r < maxRow }
    /// Moved, keeping its spans, so it lies inside the grid.
    var shiftedInside: GridRect {
        var rect = self
        rect.columnSpan = min(max(1, columnSpan), Self.size); rect.rowSpan = min(max(1, rowSpan), Self.size)
        rect.column = min(max(0, column), Self.size - rect.columnSpan)
        rect.row = min(max(0, row), Self.size - rect.rowSpan)
        return rect
    }
}

/// What sits on the grid: the six modules and the navigation bar.
/// The nav is a grid item beside `ModuleID`, so the module list, the column model older
/// versions read and every per-module menu stay as they were.
enum GridKey: Hashable, Comparable {
    case nav
    case module(ModuleID)
    static let all: [GridKey] = [.nav] + ModuleID.allCases.map(GridKey.module)
    var rawValue: String {
        switch self {
        case .nav: return "nav"
        case .module(let id): return id.rawValue
        }
    }
    init?(rawValue: String) {
        if rawValue == "nav" { self = .nav } else if let id = ModuleID(rawValue: rawValue) { self = .module(id) } else { return nil }
    }
    var module: ModuleID? { if case .module(let id) = self { return id }; return nil }
    var title: String { module?.title ?? "Navigation" }
    static func < (lhs: GridKey, rhs: GridKey) -> Bool {
        (all.firstIndex(of: lhs) ?? 0) < (all.firstIndex(of: rhs) ?? 0)
    }
}

struct GridSpanLimits: Equatable {
    var minColumns: Int
    var minRows: Int
    var maxColumns: Int
    var maxRows: Int
    func admits(_ rect: GridRect) -> Bool {
        (minColumns...maxColumns).contains(rect.columnSpan) && (minRows...maxRows).contains(rect.rowSpan)
    }
}

/// Per-module span limits in one table, so they are easy to tune. Applied on every resize
/// and whenever a built-in or saved layout loads.
enum ModuleGridLimits {
    /// The nav is a rail (one column) or a strip (one row). Its own entry is the rail.
    static let navRail = GridSpanLimits(minColumns: 1, minRows: 3, maxColumns: 1, maxRows: 6)
    static let navStrip = GridSpanLimits(minColumns: 3, minRows: 1, maxColumns: 6, maxRows: 1)
    static let table: [GridKey: GridSpanLimits] = [
        .nav: navRail,
        .module(.map): GridSpanLimits(minColumns: 2, minRows: 2, maxColumns: 6, maxRows: 6),
        .module(.chat): GridSpanLimits(minColumns: 2, minRows: 2, maxColumns: 6, maxRows: 6),
        .module(.slack): GridSpanLimits(minColumns: 2, minRows: 2, maxColumns: 6, maxRows: 6),
        .module(.missions): GridSpanLimits(minColumns: 1, minRows: 2, maxColumns: 6, maxRows: 6),
        .module(.cast): GridSpanLimits(minColumns: 1, minRows: 2, maxColumns: 6, maxRows: 6),
        .module(.systemHealth): GridSpanLimits(minColumns: 1, minRows: 2, maxColumns: 3, maxRows: 3),
    ]
    /// The smallest content each module needs, in points at interface scale 1.0, header included.
    /// Checked against the minimum spans in tests at 100% and 70%.
    static let minimumContent: [GridKey: CGSize] = [
        .nav: CGSize(width: 56, height: 300),
        .module(.map): CGSize(width: 260, height: 200),
        .module(.chat): CGSize(width: 260, height: 200),
        .module(.slack): CGSize(width: 260, height: 200),
        .module(.missions): CGSize(width: 150, height: 160),
        .module(.cast): CGSize(width: 150, height: 160),
        .module(.systemHealth): CGSize(width: 150, height: 150),
    ]
    static func isStrip(_ rect: GridRect) -> Bool { rect.rowSpan == 1 && rect.columnSpan > 1 }
    static func limits(_ key: GridKey, for rect: GridRect) -> GridSpanLimits {
        if key == .nav { return isStrip(rect) ? navStrip : navRail }
        return table[key]!
    }
    /// Spans clamped to the limits, then moved inside the grid.
    static func clamp(_ rect: GridRect, for key: GridKey) -> GridRect {
        let limits = limits(key, for: rect)
        var result = rect
        result.columnSpan = min(max(rect.columnSpan, limits.minColumns), limits.maxColumns)
        result.rowSpan = min(max(rect.rowSpan, limits.minRows), limits.maxRows)
        return result.shiftedInside
    }
}

/// Where every module and the nav sit on the 6 x 6 grid. Stored inside the layout as
/// `"grid"`, beside the column model that older versions still read.
struct ModuleGrid: Equatable {
    static let currentVersion = 1
    var version = currentVersion
    var rects: [GridKey: GridRect]
    var navHidden = false

    subscript(_ key: GridKey) -> GridRect? {
        get { rects[key] }
        set { rects[key] = newValue }
    }
    func isShown(_ key: GridKey, hidden: Set<ModuleID>) -> Bool {
        switch key {
        case .nav: return !navHidden
        case .module(let id): return !hidden.contains(id)
        }
    }
    func shownKeys(hidden: Set<ModuleID>) -> [GridKey] { GridKey.all.filter { rects[$0] != nil && isShown($0, hidden: hidden) } }
    var navIsStrip: Bool { rects[.nav].map(ModuleGridLimits.isStrip) ?? false }

    /// Every item placed inside the grid within its limits, and no two shown items overlap.
    func isValid(hidden: Set<ModuleID>) -> Bool {
        guard version == Self.currentVersion, Set(rects.keys) == Set(GridKey.all) else { return false }
        for (key, rect) in rects where !rect.isInBounds || !ModuleGridLimits.limits(key, for: rect).admits(rect) { return false }
        let shown = shownKeys(hidden: hidden)
        for (index, key) in shown.enumerated() {
            for other in shown.dropFirst(index + 1) where rects[key]!.intersects(rects[other]!) { return false }
        }
        return true
    }
    func occupant(column: Int, row: Int, hidden: Set<ModuleID>, except: GridKey? = nil) -> GridKey? {
        shownKeys(hidden: hidden).first { $0 != except && rects[$0]!.contains(column: column, row: row) }
    }
    private func isFree(_ rect: GridRect, hidden: Set<ModuleID>, except: Set<GridKey>) -> Bool {
        rect.isInBounds && !shownKeys(hidden: hidden).contains { !except.contains($0) && rects[$0]!.intersects(rect) }
    }

    // MARK: Repair

    /// Clamps every item, then places any shown item that overlaps an earlier one in the
    /// nearest free space. Used on load, so a damaged or older layout always opens.
    func normalized(hidden: Set<ModuleID>) -> ModuleGrid {
        var result = self
        result.version = Self.currentVersion
        for key in GridKey.all {
            let rect = rects[key] ?? ModuleGrid.preset(.default).rects[key]!
            result.rects[key] = ModuleGridLimits.clamp(rect, for: key)
        }
        // The nav keeps its place first, then modules in reading order.
        var placed: [GridKey] = []
        let order = result.shownKeys(hidden: hidden).sorted { a, b in
            if a == .nav || b == .nav { return a == .nav }
            let ra = result.rects[a]!, rb = result.rects[b]!
            return (ra.row, ra.column) < (rb.row, rb.column)
        }
        // Everything that fits stays put; only the items in the way move.
        var pending: [GridKey] = []
        for key in order {
            if placed.contains(where: { result.rects[$0]!.intersects(result.rects[key]!) }) { pending.append(key) } else { placed.append(key) }
        }
        for key in pending {
            if let free = result.room(for: key, preferring: result.rects[key]!, among: placed) { result.rects[key] = free; placed.append(key) }
        }
        if !result.isValid(hidden: hidden) { result = result.repacked(hidden: hidden) }
        return result
    }
    /// The free rectangle nearest `preferring`, as large as fits up to its spans, never below the limits.
    func room(for key: GridKey, preferring wanted: GridRect, among keys: [GridKey]) -> GridRect? {
        let limits = ModuleGridLimits.limits(key, for: wanted)
        var best: (score: Int, rect: GridRect)?
        for rows in stride(from: min(wanted.rowSpan, limits.maxRows), through: limits.minRows, by: -1) {
            for columns in stride(from: min(wanted.columnSpan, limits.maxColumns), through: limits.minColumns, by: -1) {
                for row in 0...(GridRect.size - rows) {
                    for column in 0...(GridRect.size - columns) {
                        let rect = GridRect(column, row, columns, rows)
                        guard !keys.contains(where: { rects[$0]!.intersects(rect) }) else { continue }
                        // Bigger first, then closer to where it wanted to be.
                        let score = rect.area * 100 - abs(column - wanted.column) - abs(row - wanted.row)
                        if best == nil || score > best!.score { best = (score, rect) }
                    }
                }
            }
        }
        return best?.rect
    }
    /// Last resort: the nav where it is, then every shown module at its smallest spans, in reading order.
    func repacked(hidden: Set<ModuleID>) -> ModuleGrid {
        var result = self
        var placed: [GridKey] = []
        if isShown(.nav, hidden: hidden), let nav = rects[.nav], nav.isInBounds { placed.append(.nav) }
        for key in shownKeys(hidden: hidden) where key != .nav {
            var rect = result.rects[key]!
            let limits = ModuleGridLimits.limits(key, for: rect)
            rect.columnSpan = limits.minColumns; rect.rowSpan = limits.minRows
            if let free = result.room(for: key, preferring: rect, among: placed) { result.rects[key] = free; placed.append(key) }
        }
        return result
    }

    // MARK: Showing a module

    /// Room for a module coming back: its saved place when free, else a share split off the
    /// module most in the way, else the largest free space.
    func revealing(_ key: GridKey, hidden: Set<ModuleID>) -> ModuleGrid {
        var result = self
        let wanted = ModuleGridLimits.clamp(rects[key] ?? ModuleGrid.preset(.default).rects[key]!, for: key)
        let others = shownKeys(hidden: hidden).filter { $0 != key }
        if isFree(wanted, hidden: hidden, except: [key]) { result.rects[key] = wanted; return result }
        let candidates = others.filter { $0 != .nav }.sorted { a, b in
            let overlapA = rects[a]!.intersects(wanted), overlapB = rects[b]!.intersects(wanted)
            if overlapA != overlapB { return overlapA }
            return rects[a]!.area > rects[b]!.area
        }
        for other in candidates {
            if let split = split(other, for: key) {
                result.rects[other] = split.kept; result.rects[key] = split.given
                return result
            }
        }
        if let free = room(for: key, preferring: wanted, among: others) { result.rects[key] = free; return result }
        result.rects[key] = wanted
        var unhidden = hidden; if let id = key.module { unhidden.remove(id) }
        return result.repacked(hidden: unhidden)
    }
    /// Halves a module along its longer side when both halves meet their limits.
    private func split(_ other: GridKey, for key: GridKey) -> (kept: GridRect, given: GridRect)? {
        let rect = rects[other]!
        for vertical in rect.rowSpan >= rect.columnSpan ? [true, false] : [false, true] {
            let span = vertical ? rect.rowSpan : rect.columnSpan
            guard span >= 2 else { continue }
            for keptSpan in [span - span / 2, span / 2, span - 1, 1] where keptSpan >= 1 && keptSpan < span {
                var kept = rect, given = rect
                if vertical {
                    kept.rowSpan = keptSpan; given.row = rect.row + keptSpan; given.rowSpan = span - keptSpan
                } else {
                    kept.columnSpan = keptSpan; given.column = rect.column + keptSpan; given.columnSpan = span - keptSpan
                }
                if ModuleGridLimits.limits(other, for: kept).admits(kept), ModuleGridLimits.limits(key, for: given).admits(given) {
                    return (kept, given)
                }
            }
        }
        return nil
    }

    // MARK: Moving

    /// Moves an item so its top-left cell lands on `column`, `row`. Over another item the two
    /// swap places, each clamped to its own limits. Anything that would still overlap is refused.
    func moving(_ key: GridKey, toColumn column: Int, row: Int, hidden: Set<ModuleID>) -> ModuleGrid? {
        guard let origin = rects[key] else { return nil }
        var target = origin; target.column = column; target.row = row
        target = target.shiftedInside
        if target == origin { return self }
        var result = self
        if isFree(target, hidden: hidden, except: [key]) {
            result.rects[key] = target
            return result
        }
        return nil
    }
    /// Swaps the places of two items, each clamped to its own limits.
    func swapping(_ key: GridKey, with other: GridKey, hidden: Set<ModuleID>) -> ModuleGrid? {
        guard key != other, let a = rects[key], let b = rects[other] else { return nil }
        var result = self
        result.rects[key] = Self.fit(key, into: b)
        result.rects[other] = Self.fit(other, into: a)
        return result.isValid(hidden: hidden) ? result : nil
    }
    /// The largest placement of `key` inside `area` that its limits allow, anchored top-left.
    /// The nav keeps rail or strip shape by the area's shape.
    static func fit(_ key: GridKey, into area: GridRect) -> GridRect {
        var rect = area
        if key == .nav {
            if area.columnSpan > area.rowSpan { rect.rowSpan = 1 } else { rect.columnSpan = 1 }
        }
        let limits = ModuleGridLimits.limits(key, for: rect)
        rect.columnSpan = min(rect.columnSpan, limits.maxColumns); rect.rowSpan = min(rect.rowSpan, limits.maxRows)
        return ModuleGridLimits.clamp(rect, for: key)
    }

    // MARK: Resizing

    struct Edges: OptionSet, Hashable {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }
    /// Drags the given edges to grid lines (0...6). A growing edge pushes the facing edge of
    /// neighbours that sit wholly on that side, as far as their limits allow; past that it stops.
    func resizing(_ key: GridKey, edges: Edges, toColumnLine columnLine: Int, rowLine: Int, hidden: Set<ModuleID>) -> ModuleGrid {
        guard let origin = rects[key] else { return self }
        var result = self
        // Each axis separately, so a corner drag still moves the axis that can.
        if edges.contains(.left) || edges.contains(.right) {
            let line = min(max(0, columnLine), GridRect.size)
            result = result.resizedAxis(key, horizontal: true, leading: edges.contains(.left), to: line, hidden: hidden, origin: origin)
        }
        if edges.contains(.top) || edges.contains(.bottom) {
            let line = min(max(0, rowLine), GridRect.size)
            result = result.resizedAxis(key, horizontal: false, leading: edges.contains(.top), to: line, hidden: hidden, origin: result.rects[key]!)
        }
        return result
    }
    private func resizedAxis(_ key: GridKey, horizontal: Bool, leading: Bool, to line: Int, hidden: Set<ModuleID>, origin: GridRect) -> ModuleGrid {
        let start = horizontal ? (leading ? origin.column : origin.maxColumn) : (leading ? origin.row : origin.maxRow)
        guard line != start else { return self }
        let step = line > start ? 1 : -1
        var best = self
        var current = start
        while current != line {
            current += step
            guard let next = resized(key, horizontal: horizontal, leading: leading, edge: current, hidden: hidden, origin: origin) else { break }
            best = next
        }
        return best
    }
    private func resized(_ key: GridKey, horizontal: Bool, leading: Bool, edge: Int, hidden: Set<ModuleID>, origin: GridRect) -> ModuleGrid? {
        var rect = origin
        if horizontal {
            if leading { rect.columnSpan = origin.maxColumn - edge; rect.column = edge } else { rect.columnSpan = edge - origin.column }
        } else {
            if leading { rect.rowSpan = origin.maxRow - edge; rect.row = edge } else { rect.rowSpan = edge - origin.row }
        }
        guard rect.isInBounds, ModuleGridLimits.limits(key, for: rect).admits(rect) else { return nil }
        var result = self
        result.rects[key] = rect
        for other in shownKeys(hidden: hidden) where other != key && rect.intersects(rects[other]!) {
            var pushed = rects[other]!
            let originEdge = horizontal ? (leading ? origin.column : origin.maxColumn) : (leading ? origin.row : origin.maxRow)
            if horizontal {
                if !leading, pushed.column >= originEdge { pushed.columnSpan -= rect.maxColumn - pushed.column; pushed.column = rect.maxColumn }
                else if leading, pushed.maxColumn <= originEdge { pushed.columnSpan = rect.column - pushed.column }
                else { return nil }
            } else {
                if !leading, pushed.row >= originEdge { pushed.rowSpan -= rect.maxRow - pushed.row; pushed.row = rect.maxRow }
                else if leading, pushed.maxRow <= originEdge { pushed.rowSpan = rect.row - pushed.row }
                else { return nil }
            }
            guard pushed.isInBounds, ModuleGridLimits.limits(other, for: pushed).admits(pushed) else { return nil }
            result.rects[other] = pushed
        }
        return result.isValid(hidden: hidden) ? result : nil
    }

    // MARK: Built-in arrangements

    /// Each built-in view places the nav where it suits: a left rail, a top strip, a right rail.
    static func preset(_ preset: ModulePreset) -> ModuleGrid {
        switch preset {
        case .default:
            return ModuleGrid(rects: [
                .nav: GridRect(0, 0, 1, 6),
                .module(.cast): GridRect(1, 0, 1, 3), .module(.missions): GridRect(1, 3, 1, 3),
                .module(.chat): GridRect(2, 0, 2, 6),
                .module(.map): GridRect(4, 0, 2, 4), .module(.systemHealth): GridRect(4, 4, 2, 2),
                // Hidden here; shown, it takes a share of the right-hand side.
                .module(.slack): GridRect(4, 4, 2, 2),
            ])
        case .comms:
            return ModuleGrid(rects: [
                .nav: GridRect(0, 0, 6, 1),
                .module(.cast): GridRect(0, 1, 1, 5), .module(.chat): GridRect(1, 1, 3, 5), .module(.slack): GridRect(4, 1, 2, 5),
                .module(.missions): GridRect(0, 3, 1, 3), .module(.map): GridRect(4, 1, 2, 3), .module(.systemHealth): GridRect(4, 4, 2, 2),
            ])
        case .mapFocus:
            return ModuleGrid(rects: [
                .nav: GridRect(5, 0, 1, 6),
                .module(.map): GridRect(0, 0, 3, 6),
                .module(.chat): GridRect(3, 0, 2, 2), .module(.missions): GridRect(3, 2, 1, 2), .module(.cast): GridRect(4, 2, 1, 2),
                .module(.systemHealth): GridRect(3, 4, 2, 2), .module(.slack): GridRect(3, 4, 2, 2),
            ])
        }
    }

    // MARK: From the column model

    /// A layout saved before the grid: the nav becomes a left rail and the columns share the
    /// other five grid columns by their widths. Rows go by each module's weight.
    static func migrating(_ layout: ModuleLayout) -> ModuleGrid {
        var grid = ModuleGrid(rects: [.nav: GridRect(0, 0, 1, 6)])
        // Six old columns fold the last two together: five grid columns remain.
        var columns = layout.columns, widths = layout.widths
        while columns.count > 5 {
            let last = columns.removeLast(), width = widths.removeLast()
            columns[columns.count - 1] += last; widths[widths.count - 1] += width
        }
        let shown = columns.map { $0.filter { !layout.hidden.contains($0) } }
        // Columns with nothing shown give their width to the others.
        let active = columns.indices.filter { !shown[$0].isEmpty }
        let spans = apportion(active.map { widths[$0] }, total: 5,
                              minimums: active.map { column in shown[column].map { ModuleGridLimits.table[.module($0)]!.minColumns }.max() ?? 1 })
        var start = 1
        var columnArea: [Int: (start: Int, span: Int)] = [:]
        for (index, column) in active.enumerated() { columnArea[column] = (start, spans[index]); start += spans[index] }
        for (column, modules) in columns.enumerated() {
            let area = columnArea[column] ?? columnArea[active.min { abs($0 - column) < abs($1 - column) } ?? 0] ?? (1, 5)
            let visible = shown[column]
            let rows = apportion(visible.map { layout.weights[$0] ?? 1 }, total: 6,
                                 minimums: visible.map { ModuleGridLimits.table[.module($0)]!.minRows })
            var row = 0
            for (index, id) in visible.enumerated() {
                grid.rects[.module(id)] = GridRect(area.start, row, area.span, rows[index]); row += rows[index]
            }
            // A hidden module returns where its column is.
            for id in modules where layout.hidden.contains(id) {
                grid.rects[.module(id)] = GridRect(area.start, 0, area.span, 6)
            }
        }
        for id in ModuleID.allCases where grid.rects[.module(id)] == nil { grid.rects[.module(id)] = ModuleGrid.preset(.default).rects[.module(id)] }
        return grid.normalized(hidden: layout.hidden)
    }
    /// Whole cells in proportion to `weights`, each at least its minimum, summing to `total`.
    /// When the minimums don't fit, each gets one cell and the overflow is left to the repair.
    static func apportion(_ weights: [Double], total: Int, minimums: [Int]) -> [Int] {
        guard !weights.isEmpty else { return [] }
        let minimums = minimums.reduce(0, +) <= total ? minimums : Array(repeating: 1, count: weights.count)
        guard minimums.reduce(0, +) <= total else { return weights.indices.map { $0 < total ? 1 : 0 } }
        let sum = max(Double.leastNonzeroMagnitude, weights.reduce(0) { $0 + max(0, $1) })
        let spare = total - minimums.reduce(0, +)
        let exact = weights.map { max(0, $0) / sum * Double(spare) }
        var result = zip(exact, minimums).map { Int($0.rounded(.down)) + $1 }
        var left = total - result.reduce(0, +)
        for index in exact.indices.sorted(by: { exact[$0] - exact[$0].rounded(.down) > exact[$1] - exact[$1].rounded(.down) }) where left > 0 {
            result[index] += 1; left -= 1
        }
        return result
    }
}

extension ModuleGrid: Codable {
    private enum CodingKeys: String, CodingKey { case version, rects, navHidden }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        let raw = try values.decode([String: GridRect].self, forKey: .rects)
        // Items this version doesn't know are dropped; missing ones are filled in on load.
        rects = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in GridKey(rawValue: key).map { ($0, value) } })
        navHidden = try values.decodeIfPresent(Bool.self, forKey: .navHidden) ?? false
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(Dictionary(uniqueKeysWithValues: rects.map { ($0.key.rawValue, $0.value) }), forKey: .rects)
        try values.encode(navHidden, forKey: .navHidden)
    }
}

/// Point geometry for the grid, shared by drawing, hit testing and tests.
enum ModuleGridGeometry {
    /// Designed sizes at interface scale 1.0.
    static let railWidth: CGFloat = 70
    static let stripHeight: CGFloat = 52
    static let gutter: CGFloat = 8
    /// The window's close, minimise and zoom buttons, from the top-left corner.
    static let windowButtons = CGSize(width: 78, height: 30)

    struct Frames: Equatable {
        var items: [GridKey: CGRect]
        /// Grid lines: x of each column's start and the last column's end (7 values), and the same for rows.
        var columnLines: [CGFloat]
        var rowLines: [CGFloat]
        /// Space kept clear above the grid for the window buttons.
        var topInset: CGFloat
    }

    static func frames(grid: ModuleGrid, hidden: Set<ModuleID>, size: CGSize, scale: Double = 1) -> Frames {
        let s = CGFloat(InterfaceScale.clamp(scale))
        let gutter = (gutter * s).rounded(), rail = (railWidth * s).rounded(), strip = (stripHeight * s).rounded()
        let shown = grid.shownKeys(hidden: hidden)
        let nav = shown.contains(.nav) ? grid.rects[.nav] : nil
        func navOnly(column: Int) -> Bool {
            guard let nav, !ModuleGridLimits.isStrip(nav), nav.contains(column: column, row: nav.row) else { return false }
            return !shown.contains { $0 != .nav && grid.rects[$0]!.column <= column && column < grid.rects[$0]!.maxColumn }
        }
        func navOnly(row: Int) -> Bool {
            guard let nav, ModuleGridLimits.isStrip(nav), nav.contains(column: nav.column, row: row) else { return false }
            return !shown.contains { $0 != .nav && grid.rects[$0]!.row <= row && row < grid.rects[$0]!.maxRow }
        }
        // The nav meets the window edge on its outer sides, like a sidebar; modules keep a gutter.
        let navFlushLeft = nav.map { $0.column == 0 } ?? false, navFlushRight = nav.map { $0.maxColumn == GridRect.size } ?? false
        let navFlushTop = nav.map { $0.row == 0 } ?? false
        func tracks(count: Int, length: CGFloat, leadInset: CGFloat, trailInset: CGFloat, fixed: (Int) -> CGFloat?) -> [CGFloat] {
            let fixedTotal = (0..<count).compactMap(fixed).reduce(0, +)
            let flexible = (0..<count).filter { fixed($0) == nil }.count
            let free = max(0, length - leadInset - trailInset - gutter * CGFloat(count - 1) - fixedTotal)
            var lines: [CGFloat] = [leadInset]
            for index in 0..<count {
                let width = fixed(index) ?? free / CGFloat(max(1, flexible))
                lines.append(lines.last! + width + (index < count - 1 ? gutter : 0))
            }
            return lines
        }
        let left: CGFloat = navOnly(column: 0) && navFlushLeft ? 0 : gutter
        let right: CGFloat = navOnly(column: GridRect.size - 1) && navFlushRight ? 0 : gutter
        let columnLines = tracks(count: GridRect.size, length: size.width, leadInset: left, trailInset: right) { navOnly(column: $0) ? rail : nil }
        // Window buttons: clear them unless the nav owns the top-left corner.
        let navOwnsCorner = nav.map { $0.column == 0 && $0.row == 0 } ?? false
        var top: CGFloat = navOwnsCorner ? gutter : max(gutter, windowButtons.height)
        let bottom = gutter
        var rowLines = tracks(count: GridRect.size, length: size.height, leadInset: top, trailInset: bottom) { navOnly(row: $0) ? strip : nil }
        func rect(_ r: GridRect, lines columns: [CGFloat], _ rows: [CGFloat]) -> CGRect {
            let x0 = columns[r.column], x1 = columns[r.maxColumn] - (r.maxColumn < GridRect.size ? gutter : 0)
            let y0 = rows[r.row], y1 = rows[r.maxRow] - (r.maxRow < GridRect.size ? gutter : 0)
            return CGRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }
        // A module beside a narrow rail still under the window buttons pushes the grid down.
        if navOwnsCorner, let nav, !ModuleGridLimits.isStrip(nav) {
            let zone = CGRect(origin: .zero, size: windowButtons)
            if shown.contains(where: { $0 != .nav && rect(grid.rects[$0]!, lines: columnLines, rowLines).intersects(zone) }) {
                top = windowButtons.height
                rowLines = tracks(count: GridRect.size, length: size.height, leadInset: top, trailInset: bottom) { navOnly(row: $0) ? strip : nil }
            }
        }
        var items: [GridKey: CGRect] = [:]
        for key in GridKey.all {
            guard let r = grid.rects[key] else { continue }
            var frame = rect(r, lines: columnLines, rowLines)
            if key == .nav {
                if r.column == 0 { frame.size.width += frame.minX; frame.origin.x = 0 }
                if r.maxColumn == GridRect.size { frame.size.width = size.width - frame.minX }
                if navFlushTop { frame.size.height += frame.minY; frame.origin.y = 0 }
                if r.maxRow == GridRect.size { frame.size.height = size.height - frame.minY }
            }
            items[key] = frame
        }
        return Frames(items: items, columnLines: columnLines, rowLines: rowLines, topInset: top)
    }
    /// The grid cell under a point, clamped to the grid.
    static func cell(at point: CGPoint, frames: Frames) -> (column: Int, row: Int) {
        func index(_ value: CGFloat, _ lines: [CGFloat]) -> Int {
            var result = 0
            for line in 1..<GridRect.size where value >= lines[line] { result = line }
            return result
        }
        return (index(point.x, frames.columnLines), index(point.y, frames.rowLines))
    }
    /// The grid line (0...6) nearest a point, for edge drags.
    static func line(near value: CGFloat, lines: [CGFloat], gutter: CGFloat) -> Int {
        // A track ends one gutter before the next starts; line i sits between track i-1 and i.
        var positions: [CGFloat] = [lines[0]]
        for index in 1..<GridRect.size { positions.append(lines[index] - gutter / 2) }
        positions.append(lines[GridRect.size])
        return positions.indices.min { abs(positions[$0] - value) < abs(positions[$1] - value) } ?? 0
    }
}
