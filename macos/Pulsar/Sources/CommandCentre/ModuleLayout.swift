import AppKit
import Combine

/// Stable identifiers are also the on-disk schema.
enum ModuleID: String, CaseIterable, Codable, Identifiable {
    case missions, chat, map, cast, slack, systemHealth
    var id: String { rawValue }
    var title: String {
        switch self {
        case .missions: return "Missions"
        case .chat: return "Pulsar"
        case .map: return "Live map"
        case .cast: return "Agents"
        case .slack: return "Slack"
        case .systemHealth: return "System Health"
        }
    }
    /// Header order, left to right.
    static let toggleOrder: [ModuleID] = [.cast, .missions, .chat, .map, .systemHealth, .slack]
    /// Outline when hidden, filled when shown, so state never rests on colour alone.
    func symbol(shown: Bool) -> String {
        let name: String
        switch self {
        case .cast: name = "person.2"
        case .missions: name = "flag"
        case .chat: name = "bubble.left"
        case .map: name = "map"
        case .systemHealth: name = "heart.text.square"
        case .slack: name = "number.square"
        }
        return shown ? name + ".fill" : name
    }
}

/// The raw value is the stored key (defaults, routes, event history) and never changes.
/// `title` is what people see, so a built-in view can be renamed without losing its history.
enum ModulePreset: String, CaseIterable, Codable {
    case `default` = "Default", comms = "Comms", mapFocus = "Map focus"
    var title: String {
        switch self {
        case .default: return "Default"
        case .comms: return "Comms"
        case .mapFocus: return "Map focus"
        }
    }
    /// A built-in view by its stored key or its shown title.
    static func named(_ name: String) -> ModulePreset? {
        allCases.first { $0.rawValue.caseInsensitiveCompare(name) == .orderedSame || $0.title.caseInsensitiveCompare(name) == .orderedSame }
    }
}

/// Stored with a preset, so future built-in changes cannot rewrite saved layouts.
struct ModuleNarrowLayout: Codable, Equatable {
    var order: [ModuleID]
    var collapsed: Set<ModuleID>
    var minimumHeights: [ModuleID: Double]

    static let standard = Self(order: [.missions, .chat, .map, .cast, .slack, .systemHealth],
                               collapsed: [.map, .cast, .slack, .systemHealth],
                               minimumHeights: [.missions: 420, .chat: 440])
    /// Comms opens the conversation and Slack first in a narrow window.
    static let comms = Self(order: [.chat, .slack, .missions, .cast, .map, .systemHealth],
                            collapsed: [.missions, .cast, .map, .systemHealth],
                            minimumHeights: [.chat: 440, .slack: 440])
    /// Map focus opens the live map first in a narrow window, with Missions below it.
    static let mapFocus = Self(order: [.map, .missions, .chat, .cast, .slack, .systemHealth],
                               collapsed: [.chat, .cast, .slack, .systemHealth],
                               minimumHeights: [.map: 440, .missions: 320])
}

struct ModuleLayout: Codable, Equatable {
    var version = 1
    var columns: [[ModuleID]]
    var widths: [Double]
    var weights: [ModuleID: Double] = [:]
    var collapsed: Set<ModuleID> = []
    var hidden: Set<ModuleID> = []

    // Optional for schema-v1 compatibility: existing arrangements have no new defaults applied.
    var narrow: ModuleNarrowLayout?
    /// Widths dragged while some columns were empty, keyed by the open columns ("02").
    /// `widths` stays untouched so a restored module returns at its saved size.
    var filled: [String: [Double]]?
    /// Where each module and the nav sit on the 6 x 6 grid. Older versions ignore it and keep
    /// reading the columns above, which stay valid.
    var grid: ModuleGrid?

    /// A workspace keeps three columns; drops between columns add more, one per module at most.
    static let baseColumns = 3
    static let maximumColumns = ModuleID.allCases.count

    static func preset(_ preset: ModulePreset) -> Self {
        switch preset {
        case .default:
            // When Usage ships, append it below System Health on the right, collapsed.
            return Self(columns: [[.cast, .missions], [.chat], [.map, .systemHealth, .slack]], widths: [0.24, 0.48, 0.28], hidden: [.slack], narrow: .standard, grid: .preset(.default))
        case .comms:
            return Self(columns: [[.cast, .missions], [.chat], [.slack, .map, .systemHealth]], widths: [0.24, 0.48, 0.28], hidden: [.missions, .map, .systemHealth], narrow: .comms, grid: .preset(.comms))
        case .mapFocus:
            // Slack starts hidden here: the grid gives the map most of the window.
            return Self(columns: [[.missions], [.map], [.chat, .cast, .slack, .systemHealth]], widths: [0.28, 0.44, 0.28], collapsed: [.cast, .slack, .systemHealth], hidden: [.slack], narrow: .mapFocus, grid: .preset(.mapFocus))
        }
    }
    /// Reject a corrupt/unknown schema rather than producing missing or duplicate panes.
    var isValid: Bool {
        version == 1 && (Self.baseColumns...Self.maximumColumns).contains(columns.count) && widths.count == columns.count &&
        widths.allSatisfy { $0.isFinite && $0 >= 0.1 - 1e-9 && $0 <= 0.8 + 1e-9 } &&
        abs(widths.reduce(0, +) - 1) < 0.001 &&
        columns.flatMap { $0 }.count == ModuleID.allCases.count &&
        Set(columns.flatMap { $0 }) == Set(ModuleID.allCases) &&
        weights.values.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 1000 } &&
        (narrow.map { Set($0.order) == Set(ModuleID.allCases) && $0.order.count == ModuleID.allCases.count &&
            $0.minimumHeights.values.allSatisfy { $0.isFinite && $0 >= 32 && $0 <= 10000 } } ?? true)
    }
    /// With a grid that fits its hidden set: kept, repaired, or made from the columns.
    var resolvingGrid: ModuleLayout {
        if let grid, grid.isValid(hidden: hidden) { return self }
        var value = self
        value.grid = grid.map { $0.normalized(hidden: hidden) } ?? ModuleGrid.migrating(self)
        return value
    }
    /// The column model alone, for comparisons that predate the grid.
    var withoutGrid: ModuleLayout { var value = self; value.grid = nil; return value }
    func location(_ id: ModuleID) -> (column: Int, index: Int)? {
        for (column, modules) in columns.enumerated() {
            if let index = modules.firstIndex(of: id) { return (column, index) }
        }
        return nil
    }
}

/// Older versions read exactly three columns. A wider layout is written folded to three for
/// them, with the real columns beside it, so going back a version keeps a usable arrangement.
extension ModuleLayout {
    private struct Wide: Codable {
        var columns: [[ModuleID]]
        var widths: [Double]
        var filled: [String: [Double]]?
    }
    private enum CodingKeys: String, CodingKey { case version, columns, widths, weights, collapsed, hidden, narrow, filled, wide, grid }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        columns = try values.decode([[ModuleID]].self, forKey: .columns)
        widths = try values.decode([Double].self, forKey: .widths)
        weights = try values.decode([ModuleID: Double].self, forKey: .weights)
        collapsed = try values.decode(Set<ModuleID>.self, forKey: .collapsed)
        hidden = try values.decode(Set<ModuleID>.self, forKey: .hidden)
        narrow = try values.decodeIfPresent(ModuleNarrowLayout.self, forKey: .narrow)
        filled = try values.decodeIfPresent([String: [Double]].self, forKey: .filled)
        // An unreadable grid is rebuilt from the columns.
        grid = (try? values.decodeIfPresent(ModuleGrid.self, forKey: .grid)) ?? nil
        // An unreadable wider form leaves the folded one standing.
        if let wide = try? values.decodeIfPresent(Wide.self, forKey: .wide) {
            var candidate = self
            candidate.columns = wide.columns; candidate.widths = wide.widths; candidate.filled = wide.filled
            if candidate.isValid { self = candidate }
        }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(weights, forKey: .weights)
        try values.encode(collapsed, forKey: .collapsed)
        try values.encode(hidden, forKey: .hidden)
        try values.encodeIfPresent(narrow, forKey: .narrow)
        try values.encodeIfPresent(grid, forKey: .grid)
        let last = Self.baseColumns - 1
        if columns.count > Self.baseColumns, widths.count == columns.count {
            try values.encode(Array(columns[..<last]) + [columns[last...].flatMap { $0 }], forKey: .columns)
            try values.encode(Array(widths[..<last]) + [widths[last...].reduce(0, +)], forKey: .widths)
            try values.encode(Wide(columns: columns, widths: widths, filled: filled), forKey: .wide)
        } else {
            try values.encode(columns, forKey: .columns)
            try values.encode(widths, forKey: .widths)
            try values.encodeIfPresent(filled, forKey: .filled)
        }
    }
}

/// A layout the user named. Stored as a versioned list so order and shortcuts are stable.
struct SavedView: Equatable {
    var name: String
    var layout: ModuleLayout
}

/// Reads a layout written by any version of the app: modules this build doesn't know are
/// ignored, and modules the saved layout doesn't have appear at their default place, hidden.
enum ModuleLayoutReader {
    static func layout(_ data: Data) -> ModuleLayout? {
        if let strict = try? JSONDecoder().decode(ModuleLayout.self, from: data), strict.isValid { return strict.resolvingGrid }
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let wide = object.removeValue(forKey: "wide") as? [String: Any] {
            for key in ["columns", "widths", "filled"] { object[key] = wide[key] }
        }
        guard let columns = object["columns"] as? [[String]],
              (ModuleLayout.baseColumns...ModuleLayout.maximumColumns).contains(columns.count) else { return nil }
        let known = Set(ModuleID.allCases.map(\.rawValue))
        guard columns.flatMap({ $0 }).contains(where: known.contains) else { return nil }
        // Only repair what a different version explains; duplicates are corruption.
        let flat = columns.flatMap { $0 }
        guard Set(flat).count == flat.count else { return nil }
        let preset = ModuleLayout.preset(.default)
        var kept = columns.map { $0.filter(known.contains) }
        var hidden = ((object["hidden"] as? [String]) ?? []).filter(known.contains)
        let missing = ModuleID.allCases.filter { !flat.contains($0.rawValue) }
        for id in missing {
            kept[preset.location(id)?.column ?? columns.count - 1].append(id.rawValue)
            // A module new to a saved layout starts hidden; the user turns it on.
            hidden.append(id.rawValue)
        }
        object["columns"] = kept; object["hidden"] = hidden
        object["collapsed"] = ((object["collapsed"] as? [String]) ?? []).filter(known.contains)
        object["weights"] = pairs(object["weights"], known)
        object["filled"] = missing.isEmpty ? object["filled"] : nil
        if var narrow = object["narrow"] as? [String: Any] {
            let order = ((narrow["order"] as? [String]) ?? []).filter(known.contains)
            narrow["order"] = order + ModuleNarrowLayout.standard.order.map(\.rawValue).filter { !order.contains($0) }
            narrow["collapsed"] = ((narrow["collapsed"] as? [String]) ?? []).filter(known.contains)
                + missing.filter(ModuleNarrowLayout.standard.collapsed.contains).map(\.rawValue)
            narrow["minimumHeights"] = pairs(narrow["minimumHeights"], known)
            object["narrow"] = narrow
        }
        guard let repaired = try? JSONSerialization.data(withJSONObject: object),
              let value = try? JSONDecoder().decode(ModuleLayout.self, from: repaired), value.isValid else { return nil }
        return value.resolvingGrid
    }
    /// Swift writes dictionaries keyed by an enum as [key, value, key, value].
    private static func pairs(_ raw: Any?, _ known: Set<String>) -> [Any] {
        guard let list = raw as? [Any] else { return [] }
        return stride(from: 0, to: list.count - 1, by: 2).flatMap { index -> [Any] in
            (list[index] as? String).map(known.contains) == true ? [list[index], list[index + 1]] : []
        }
    }
    /// Rows this version can't read are handed back untouched, so saving never erases them.
    static func views(_ data: Data) -> (views: [SavedView], unread: [Any])? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rows = root["views"] as? [Any] else { return nil }
        var seen = Set<String>(), views: [SavedView] = [], unread: [Any] = []
        for row in rows {
            if let object = row as? [String: Any], let name = object["name"] as? String, !name.isEmpty, !seen.contains(name),
               let value = (object["layout"] as? [String: Any]).flatMap(layout(object:)) {
                seen.insert(name); views.append(SavedView(name: name, layout: value))
            } else { unread.append(row) }
        }
        return (views, unread)
    }
    /// The list before views were versioned: one object keyed by name.
    static func legacy(_ data: Data) -> (views: [SavedView], unread: [String: Any]) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], [:]) }
        var views: [SavedView] = [], unread: [String: Any] = [:]
        for (name, value) in root.sorted(by: { $0.key < $1.key }) {
            if let value = (value as? [String: Any]).flatMap(layout(object:)) { views.append(SavedView(name: name, layout: value)) }
            else { unread[name] = value }
        }
        return (views, unread)
    }
    private static func layout(object: [String: Any]) -> ModuleLayout? {
        (try? JSONSerialization.data(withJSONObject: object)).flatMap(layout)
    }
    private static func object(_ layout: ModuleLayout) -> Any? {
        (try? JSONEncoder().encode(layout)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
    static func data(_ views: [SavedView], unread: [Any] = []) -> Data? {
        let rows: [Any] = views.compactMap { view in object(view.layout).map { ["name": view.name, "layout": $0] } }
        return try? JSONSerialization.data(withJSONObject: ["version": 1, "views": rows + unread] as [String: Any], options: [.sortedKeys])
    }
    static func legacyData(_ views: [SavedView], unread: [String: Any]) -> Data? {
        var root = unread
        for view in views { root[view.name] = object(view.layout) }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }
}

enum ModuleDrop: Equatable {
    case swap(ModuleID)
    case insert(column: Int, before: ModuleID?)
}

/// Mutations are explicit user actions; counts and content updates never change the layout.
@MainActor
final class ModuleLayoutStore: ObservableObject {
    static let shared: ModuleLayoutStore = {
        let store = ModuleLayoutStore()
        store.startDailyTick()
        return store
    }()
    static let storageKey = "modules.layout.v1"
    @Published private(set) var layout: ModuleLayout
    @Published private(set) var savedViews: [SavedView] = []
    var savedPresets: [String: ModuleLayout] { Dictionary(savedViews.map { ($0.name, $0.layout) }) { first, _ in first } }
    /// The saved view in use, or nil while a built-in one is.
    private(set) var selectedView: String?
    private var unreadViews: [Any] = []
    private var unreadPresets: [String: Any] = [:]
    /// The last view deleted in this run, so the Views menu can bring it back.
    private(set) var deletedView: (view: SavedView, index: Int, selected: Bool)?
    /// True only while a whole view is being applied: its one animated rearrangement.
    private(set) var switching = false
    /// Window undo, when there is a window.
    var undoManager: (() -> UndoManager?)?
    @Published private(set) var expanded: ModuleID?
    @Published var focused: ModuleID = .missions { didSet { ExceptionCapture.shared.updateContext() } }
    private(set) var moveOrigin: ModuleLayout?
    private(set) var moving: ModuleID?
    /// The gap a moving module would open as a new column, counted in columns before it.
    private(set) var newColumn: Int?
    var moveRequested: ((ModuleID) -> Void)?
    private let defaults: UserDefaults
    /// Where layout events go, and the clock that dates the daily active-view row.
    private let events: LocalEvents
    private let clock: () -> Date
    private var dailyTick: Timer?
    private(set) var selectedPreset: ModulePreset?
    private var presetWidths: [String: [Double]] = [:]
    /// Each built-in view's own grid, so moves and resizes made there come back with it.
    private var presetGrids: [String: ModuleGrid] = [:]
    var changed: (() -> Void)?
    /// The retained native workspace acknowledges that the revealed module has usable pixels.
    var revealPresentation: ((ModuleID) -> Bool)?
    let presetApplied = PassthroughSubject<Void, Never>()

    init(defaults: UserDefaults = UISnapshotMode.defaults, events: LocalEvents = .shared, clock: @escaping () -> Date = Date.init) {
        SlackVisibilityMigration.run(defaults)
        self.defaults = defaults; self.events = events; self.clock = clock
        selectedPreset = defaults.string(forKey: Self.storageKey + ".selected").flatMap(ModulePreset.init(rawValue:))
        presetWidths = (defaults.dictionary(forKey: Self.storageKey + ".widths") as? [String: [Double]] ?? [:])
            .filter { ModulePreset(rawValue: $0.key) != nil }
        presetGrids = (defaults.data(forKey: Self.storageKey + ".grids").flatMap { try? JSONDecoder().decode([String: ModuleGrid].self, from: $0) } ?? [:])
            .filter { ModulePreset(rawValue: $0.key) != nil }
        let restored = defaults.data(forKey: Self.storageKey).flatMap(ModuleLayoutReader.layout)
        let presets = defaults.data(forKey: Self.storageKey + ".presets").flatMap { try? JSONDecoder().decode([String: ModuleLayout].self, from: $0) } ?? [:]
        let selection = defaults.string(forKey: Self.storageKey + ".selected")
        let retired = ModuleLayout(columns: [[.map, .chat], [.missions], [.cast, .slack, .systemHealth]], widths: [0.42, 0.34, 0.24], collapsed: [.cast], hidden: [.systemHealth])
        let removed = (selection != nil && selectedPreset == nil) || (selection == nil && restored?.withoutGrid == retired && !presets.values.contains(where: { value in
            (try? JSONEncoder().encode(value)).flatMap(ModuleLayoutReader.layout)?.withoutGrid == retired }))
        layout = !removed && restored?.isValid == true ? restored! : .preset(.default)
        if removed { selectedPreset = .default }
        if restored == nil { selectedPreset = .default }
        let older: (views: [SavedView], unread: [String: Any]) = defaults.data(forKey: Self.storageKey + ".presets").map(ModuleLayoutReader.legacy) ?? (views: [], unread: [:])
        unreadPresets = older.unread
        if let stored = defaults.data(forKey: Self.storageKey + ".views") {
            if let list = ModuleLayoutReader.views(stored) {
                savedViews = list.views; unreadViews = list.unread
            } else {
                // Keep what can't be read; the next save writes a fresh list beside it.
                defaults.set(stored, forKey: Self.storageKey + ".views.unreadable")
            }
        }
        // Both lists are always written together, so a name only in the older one was saved
        // by an older version of the app.
        let names = Set(savedViews.map(\.name))
        savedViews += older.views.filter { !names.contains($0.name) }
        if let current = defaults.data(forKey: Self.storageKey), restored == nil {
            defaults.set(current, forKey: Self.storageKey + ".unreadable")
        }
        if let name = defaults.string(forKey: Self.storageKey + ".selectedView"), selectedPreset == nil,
           savedViews.contains(where: { $0.name == name }) { selectedView = name }
        if removed && selection != nil { persist() }
        recordActiveIfNewDay()
    }
    private func persistViews() {
        if let data = ModuleLayoutReader.data(savedViews, unread: unreadViews) { defaults.set(data, forKey: Self.storageKey + ".views") }
        // Also in the older form, so going back a version keeps them.
        if let data = ModuleLayoutReader.legacyData(savedViews, unread: unreadPresets) { defaults.set(data, forKey: Self.storageKey + ".presets") }
        persist()
        changed?()
    }
    func persist() {
        defaults.set(selectedView, forKey: Self.storageKey + ".selectedView")
        if let selectedPreset {
            // Only widths that still describe that view's own columns.
            let own = ModuleLayout.preset(selectedPreset).columns
            if layout.columns.count == own.count, zip(own, layout.columns).allSatisfy({ mine, now in now.isEmpty || now.contains { mine.contains($0) } }) { presetWidths[selectedPreset.rawValue] = layout.widths }
            defaults.set(selectedPreset.rawValue, forKey: Self.storageKey + ".selected")
        } else { defaults.removeObject(forKey: Self.storageKey + ".selected") }
        defaults.set(presetWidths, forKey: Self.storageKey + ".widths")
        if let selectedPreset, let grid = layout.grid { presetGrids[selectedPreset.rawValue] = grid }
        if let data = try? JSONEncoder().encode(presetGrids) { defaults.set(data, forKey: Self.storageKey + ".grids") }
        if let data = try? JSONEncoder().encode(layout) { defaults.set(data, forKey: Self.storageKey) }
    }
    private func update(_ body: (inout ModuleLayout) -> Void, persist: Bool = true) {
        let before = layout
        body(&layout)
        if !switching, ModuleID.allCases.contains(where: { before.location($0)?.column != layout.location($0)?.column }) { layout.filled = nil }
        // A module shown again gets room on the grid; nothing shown ever overlaps.
        if !switching, var grid = layout.grid {
            for id in ModuleID.allCases where before.hidden.contains(id) && !layout.hidden.contains(id) {
                grid = grid.revealing(.module(id), hidden: layout.hidden)
            }
            layout.grid = grid.isValid(hidden: layout.hidden) ? grid : grid.normalized(hidden: layout.hidden)
        }
        if !switching, let old = before.grid, let new = layout.grid {
            for key in GridKey.all where old[key] != new[key] {
                if let rect = new[key] {
                    events.record("module.place", surface: key.rawValue, target: key.rawValue,
                                  props: ["column": rect.column, "row": rect.row, "columnSpan": rect.columnSpan, "rowSpan": rect.rowSpan])
                }
            }
        }
        for id in ModuleID.allCases {
            let wasOpen = !before.hidden.contains(id) && !before.collapsed.contains(id)
            let isOpen = !layout.hidden.contains(id) && !layout.collapsed.contains(id)
            if wasOpen != isOpen {
                events.record(isOpen ? "module.open" : "module.close", surface: id.rawValue, target: id.rawValue)
                if isOpen && id == .map { events.record("map.open", surface: "map") }
            }
            if before.location(id)?.column != layout.location(id)?.column || before.location(id)?.index != layout.location(id)?.index {
                events.record("module.move", surface: id.rawValue, target: id.rawValue, props: ["column": layout.location(id)?.column ?? -1, "index": layout.location(id)?.index ?? -1])
            }
        }
        if persist { self.persist() }
        changed?()
    }
    // MARK: Views

    /// Stored keys: a built-in view's raw value, or a saved view's name. Routes use these.
    static let builtInViews = ModulePreset.allCases.map(\.rawValue)
    var viewNames: [String] { Self.builtInViews + savedViews.map(\.name) }
    /// The shown name for a view key.
    func viewTitle(_ key: String) -> String { ModulePreset(rawValue: key)?.title ?? key }
    /// The key of the view in use, or nil for a custom arrangement.
    var currentViewKey: String? { selectedView ?? selectedPreset?.rawValue }
    var currentViewName: String { selectedView ?? selectedPreset?.title ?? "Custom" }
    /// Built-in views remember their own widths, so widths alone are not an edit there.
    var isEdited: Bool {
        if let selectedView, let saved = savedViews.first(where: { $0.name == selectedView }) { return saved.layout != layout }
        guard let selectedPreset else { return false }
        var base = ModuleLayout.preset(selectedPreset), now = layout
        base.widths = []; now.widths = []; base.filled = nil; now.filled = nil
        // Like widths, a built-in view keeps its own grid: placement there is not an edit.
        base.grid = nil; now.grid = nil
        // Before each view had its own narrow order, every view stored the standard one.
        // A stored view saved then is not an edit just because its narrow order is older.
        if now.narrow == .standard { now.narrow = base.narrow }
        return base != now
    }
    private func switchTo(preset: ModulePreset?, saved: SavedView?, remember: Bool = true, cause: String) {
        cancelMove()
        expanded = nil
        if remember { persist() }
        selectedPreset = preset; selectedView = saved?.name
        switching = true; defer { switching = false }
        update { value in
            if let saved { value = saved.layout; return }
            guard let preset else { return }
            value = .preset(preset)
            if remember, let widths = presetWidths[preset.rawValue] {
                var candidate = value; candidate.widths = widths
                if candidate.isValid { value = candidate }
            }
            if remember, let grid = presetGrids[preset.rawValue] { value.grid = grid.normalized(hidden: value.hidden) }
        }
        presetApplied.send()
        // The stored key, never the shown title, so history survives a rename.
        events.record("layout.apply", surface: "layout", target: saved?.name ?? preset?.rawValue ?? "custom",
                      props: ["source": saved != nil ? "saved" : "built-in", "cause": cause])
        recordActiveIfNewDay()
    }
    func apply(_ preset: ModulePreset, cause: String = "app") { switchTo(preset: preset, saved: nil, cause: cause) }
    func reset(cause: String = "reset") {
        presetWidths[ModulePreset.default.rawValue] = ModuleLayout.preset(.default).widths
        presetGrids[ModulePreset.default.rawValue] = nil
        switchTo(preset: .default, saved: nil, remember: false, cause: cause)
    }
    func applySaved(_ name: String, cause: String = "app") {
        guard let saved = savedViews.first(where: { $0.name == name }) else { return }
        switchTo(preset: nil, saved: saved, cause: cause)
    }
    /// The layout a view would show, with a built-in view's remembered widths and grid, without switching.
    func viewLayout(_ key: String) -> ModuleLayout? {
        if let saved = savedViews.first(where: { $0.name == key }) { return saved.layout }
        guard let preset = ModulePreset(rawValue: key) else { return nil }
        var value = ModuleLayout.preset(preset)
        if let widths = presetWidths[preset.rawValue] {
            var candidate = value; candidate.widths = widths
            if candidate.isValid { value = candidate }
        }
        if let grid = presetGrids[preset.rawValue] { value.grid = grid.normalized(hidden: value.hidden) }
        return value
    }
    /// A whole arrangement checked elsewhere (LayoutRemote), applied and saved as one change.
    func replaceLayout(_ next: ModuleLayout, cause: String = "orchestrator") {
        guard next.isValid, next != layout else { return }
        cancelMove()
        expanded = nil
        update { $0 = next }
        events.record("layout.remote", surface: "layout", target: currentViewKey ?? "custom", props: ["cause": cause])
    }
    func applyView(_ name: String, cause: String = "app") {
        if let preset = ModulePreset(rawValue: name) { apply(preset, cause: cause) }
        else if savedViews.contains(where: { $0.name == name }) { applySaved(name, cause: cause) }
        else if let preset = ModulePreset.named(name) { apply(preset, cause: cause) }
    }
    // MARK: Daily active view

    static let activeDayKey = storageKey + ".activeDay"
    /// One `layout.active` row per calendar day: the view in use the first time Orbit is seen that day.
    func recordActiveIfNewDay() {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current; formatter.dateFormat = "yyyy-MM-dd"
        let now = clock(), day = formatter.string(from: now)
        guard defaults.string(forKey: Self.activeDayKey) != day else { return }
        defaults.set(day, forKey: Self.activeDayKey)
        events.record("layout.active", surface: "layout", target: currentViewKey ?? "custom",
                      props: ["source": selectedView != nil ? "saved" : selectedPreset != nil ? "built-in" : "custom",
                              "edited": isEdited, "day": day], at: now)
    }
    /// While Orbit stays open past midnight, the next day still gets its row.
    func startDailyTick(every interval: TimeInterval = 15 * 60) {
        dailyTick?.invalidate()
        dailyTick = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordActiveIfNewDay() }
        }
    }
    /// A view name people can tell apart from the others.
    func canName(_ raw: String, renaming: String? = nil) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.count <= 60 && ModulePreset.named(name) == nil
            && !viewNames.contains { $0 != renaming && $0.caseInsensitiveCompare(name) == .orderedSame }
    }
    func savePreset(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, ModulePreset.named(name) == nil else { return }
        cancelMove()
        if let index = savedViews.firstIndex(where: { $0.name == name }) { savedViews[index].layout = layout }
        else { savedViews.append(SavedView(name: name, layout: layout)) }
        // Leaving a built-in view: keep its widths before the new view takes over.
        persist()
        selectedPreset = nil; selectedView = name
        persistViews()
    }
    func updateCurrentView() {
        guard let selectedView, let index = savedViews.firstIndex(where: { $0.name == selectedView }) else { return }
        cancelMove()
        savedViews[index].layout = layout
        persistViews()
    }
    @discardableResult func renameView(_ name: String, to raw: String) -> Bool {
        let next = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canName(next, renaming: name), let index = savedViews.firstIndex(where: { $0.name == name }) else { return false }
        savedViews[index].name = next
        if selectedView == name { selectedView = next }
        persistViews()
        return true
    }
    /// The arrangement on screen stays as it is; only the saved copy goes.
    func deleteView(_ name: String) {
        guard let index = savedViews.firstIndex(where: { $0.name == name }) else { return }
        let deleted = (view: savedViews.remove(at: index), index: index, selected: selectedView == name)
        deletedView = deleted
        if selectedView == name { selectedView = nil }
        persistViews()
        let undo = undoManager?()
        undo?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.restore(deleted) }
        }
        undo?.setActionName("Delete view")
    }
    func restoreDeletedView() { if let deletedView { restore(deletedView) } }
    private func restore(_ deleted: (view: SavedView, index: Int, selected: Bool)) {
        if deletedView?.view.name == deleted.view.name { deletedView = nil }
        guard !savedViews.contains(where: { $0.name == deleted.view.name }) else { return }
        savedViews.insert(deleted.view, at: min(deleted.index, savedViews.count))
        if deleted.selected && selectedPreset == nil && selectedView == nil { selectedView = deleted.view.name }
        persistViews()
    }
    @discardableResult func beginMove(_ id: ModuleID) -> Bool {
        guard expanded == nil, !layout.hidden.contains(id), moving == nil else { return false }
        moveOrigin = layout; moving = id; focused = id
        return true
    }
    func previewMove(to slot: ModuleSlot) {
        guard let moving else { return }
        newColumn = nil
        // Derive each preview from the pickup arrangement. Desktop and narrow orders
        // can differ, so returning to the pickup slot must restore both exactly.
        let next = (moveOrigin ?? layout).inserting(moving, at: slot)
        guard next != layout else { return }
        update({ $0 = next }, persist: false)
    }
    /// Marks a gap. Nothing reflows until the drop, so the gap stays under the pointer.
    func previewNewColumn(_ boundary: Int) {
        guard let moving, let origin = moveOrigin else { return }
        let possible = origin.canOpenColumn(for: moving, at: boundary)
        newColumn = possible ? boundary : nil
        if layout != origin { update({ $0 = origin }, persist: false) }
    }
    func moveByKeyboard(_ direction: ModuleMoveDirection) {
        guard let moving else { return }
        if let edge = newColumn {
            // Back from the edge to where the module was.
            if direction == (edge == 0 ? .right : .left) { newColumn = nil }
            return
        }
        guard let slot = layout.slot(for: moving, direction: direction) else {
            guard let column = layout.location(moving)?.column else { return }
            if direction == .left, column == 0 { previewNewColumn(0) }
            else if direction == .right, column == layout.columns.count - 1 { previewNewColumn(layout.columns.count) }
            return
        }
        previewMove(to: slot)
    }
    func cancelMove() {
        guard let origin = moveOrigin else { return }
        moving = nil; moveOrigin = nil; newColumn = nil
        update({ $0 = origin }, persist: false)
    }
    func finishMove(undoManager: UndoManager?) {
        guard let origin = moveOrigin else { return }
        let id = moving, boundary = newColumn
        moving = nil; moveOrigin = nil; newColumn = nil
        let next = id.flatMap { id in boundary.map { origin.inserting(id, newColumnAt: $0) } } ?? layout.withoutEmptyExtraColumns
        if next != layout { update({ $0 = next }, persist: false) }
        guard origin != layout else { return }
        registerRestore(origin, widths: origin.widths != layout.widths, undoManager: undoManager)
        persist()
    }
    private func registerRestore(_ value: ModuleLayout, widths: Bool, undoManager: UndoManager?) {
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] target in
            target.cancelMove()
            let previous = target.layout
            target.update {
                // A move keeps later resizing; a move that made or closed a column brings its widths.
                if widths || $0.widths.count != value.columns.count { $0.widths = value.widths; $0.filled = value.filled }
                $0.columns = value.columns
                if let order = value.narrow?.order { $0.narrow?.order = order }
            }
            target.registerRestore(previous, widths: widths, undoManager: undoManager)
        }
        undoManager?.setActionName("Move module")
    }
    // MARK: Grid

    /// Sets the whole grid, as a drag or resize preview (`persist: false`) or on drop.
    func setGrid(_ grid: ModuleGrid, persist: Bool = true) {
        guard grid != layout.grid, grid.isValid(hidden: layout.hidden) else { return }
        update({ $0.grid = grid }, persist: persist)
    }
    /// Puts back a grid saved at the start of a drag, without an undo step.
    func restoreGrid(_ grid: ModuleGrid?) {
        guard let grid, grid != layout.grid else { return }
        update({ $0.grid = grid }, persist: false)
    }
    /// One undo step for a finished grid drag or resize.
    func commitGrid(from origin: ModuleGrid?, undoManager: UndoManager?, name: String) {
        guard let origin, origin != layout.grid else { persist(); return }
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] target in
            MainActor.assumeIsolated {
                let previous = target.layout.grid
                target.restoreGrid(origin); target.persist()
                target.commitGrid(from: previous, undoManager: undoManager, name: name)
            }
        }
        undoManager?.setActionName(name)
        persist()
    }
    var navShown: Bool { layout.grid.map { !$0.navHidden } ?? true }
    func toggleNav() {
        cancelMove()
        update { value in
            guard var grid = value.grid else { return }
            if grid.navHidden {
                grid.navHidden = false
                grid = grid.revealing(.nav, hidden: value.hidden)
            } else { grid.navHidden = true }
            value.grid = grid.isValid(hidden: value.hidden) ? grid : grid.normalized(hidden: value.hidden)
        }
    }
    func hide(_ id: ModuleID) {
        cancelMove()
        if expanded == id { expanded = nil }
        update { $0.hidden.insert(id) }
    }
    func toggle(_ id: ModuleID) { if layout.hidden.contains(id) { reveal(id) } else { hide(id) } }
    func restore(_ id: ModuleID) { cancelMove(); update { $0.hidden.remove(id) } }
    func toggleCollapse(_ id: ModuleID, narrow: Bool = false) {
        cancelMove()
        if expanded == id { expanded = nil }
        update {
            if narrow, $0.narrow != nil {
                if !$0.narrow!.collapsed.insert(id).inserted { $0.narrow!.collapsed.remove(id) }
            } else if !$0.collapsed.insert(id).inserted { $0.collapsed.remove(id) }
        }
    }
    func expand(_ id: ModuleID?) {
        cancelMove()
        if let id { focused = id }
        expanded = expanded == id ? nil : id
        changed?()
    }
    @discardableResult func reveal(_ id: ModuleID) -> Bool {
        cancelMove()
        expanded = nil; focused = id
        update {
            if $0.location(id) == nil { $0.columns[$0.columns.count - 1].append(id) }
            $0.hidden.remove(id); $0.collapsed.remove(id); $0.narrow?.collapsed.remove(id)
        }
        return revealPresentation?(id) ?? false
    }
    func drop(_ source: ModuleID, at target: ModuleDrop) {
        guard let from = layout.location(source) else { return }
        update { value in
            switch target {
            case .swap(let other):
                guard source != other, let to = value.location(other) else { return }
                value.columns[from.column][from.index] = other
                value.columns[to.column][to.index] = source
            case .insert(let column, let before):
                guard value.columns.indices.contains(column), before != source,
                      before == nil || value.columns[column].contains(before!) else { return }
                value.columns[from.column].remove(at: from.index)
                let index = before.flatMap { value.columns[column].firstIndex(of: $0) } ?? value.columns[column].endIndex
                value.columns[column].insert(source, at: index)
            }
            value.hidden.remove(source)
            value = value.withoutEmptyExtraColumns
        }
    }
    /// During native divider tracking only frames change. Disk IO occurs on mouse-up.
    func resizeColumns(_ boundary: Int, delta: Double, initial: [Double], minimumFraction: Double = 0.1) {
        guard initial.count == layout.widths.count, initial.indices.contains(boundary), initial.indices.contains(boundary + 1) else { return }
        let sum = initial[boundary] + initial[boundary + 1]
        let minimum = min(max(0.1, minimumFraction), sum / 2)
        let first = min(sum - minimum, max(minimum, initial[boundary] + delta))
        update({ $0.widths[boundary] = first; $0.widths[boundary + 1] = sum - first }, persist: false)
    }
    /// Divider between two neighbouring open columns while another column is empty.
    func resizeFilled(_ boundary: Int, delta: Double, initial: [Double], minimumFraction: Double) {
        let key = layout.fillKey
        guard key.count == initial.count, initial.indices.contains(boundary + 1) else { return }
        let sum = initial[boundary] + initial[boundary + 1]
        let minimum = min(max(0.05, minimumFraction), sum / 2)
        let first = min(sum - minimum, max(minimum, initial[boundary] + delta))
        var widths = initial
        widths[boundary] = first; widths[boundary + 1] = sum - first
        update({ $0.filled = ($0.filled ?? [:]).merging([key: widths]) { $1 } }, persist: false)
    }
    func resizeRows(_ first: ModuleID, _ second: ModuleID, firstHeight: Double, secondHeight: Double) {
        let total = (layout.weights[first] ?? 1) + (layout.weights[second] ?? 1)
        let fraction = max(1, firstHeight) / (max(1, firstHeight) + max(1, secondHeight))
        update({ $0.weights[first] = total * fraction; $0.weights[second] = total * (1 - fraction) }, persist: false)
    }
}

/// Model geometry, independent of views, presentation frames and animation progress.
enum ModuleGeometry {
    static let gutter: CGFloat = 8
    static let headerHeight: CGFloat = 32
    static let narrowBreakpoint: CGFloat = 900
    static let minimumWindowWidth: CGFloat = 480

    static func isNarrow(layout: ModuleLayout, width: CGFloat) -> Bool {
        width < narrowBreakpoint && layout.narrow != nil
    }
    static func presentation(layout: ModuleLayout, width: CGFloat) -> ModuleLayout {
        guard isNarrow(layout: layout, width: width), let narrow = layout.narrow else { return layout }
        var result = layout
        result.columns = [narrow.order] + Array(repeating: [], count: layout.columns.count - 1)
        result.widths = [1] + Array(repeating: 0, count: layout.columns.count - 1)
        result.collapsed = narrow.collapsed
        return result
    }
    static func contentHeight(layout: ModuleLayout, width: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard isNarrow(layout: layout, width: width), let narrow = layout.narrow else { return viewportHeight }
        let ids = narrow.order.filter { !layout.hidden.contains($0) }
        let rows = ids.reduce(CGFloat.zero) { $0 + (narrow.collapsed.contains($1) ? headerHeight : CGFloat(narrow.minimumHeights[$1] ?? 240)) }
        return max(viewportHeight, rows + CGFloat(max(0, ids.count - 1)) * gutter + 16)
    }
    /// Column rectangles. An empty column has no width and takes no gutter.
    static func columnRects(layout: ModuleLayout, size: CGSize) -> [CGRect] {
        let inset: CGFloat = 8
        let narrow = isNarrow(layout: layout, width: size.width)
        let height = max(0, contentHeight(layout: layout, width: size.width, viewportHeight: size.height) - inset * 2)
        let layout = presentation(layout: layout, width: size.width)
        let active = narrow ? [0] : layout.activeColumns
        let fractions = narrow ? [1] : layout.activeWidths
        let available = max(0, size.width - inset * 2 - gutter * CGFloat(max(0, active.count - 1)))
        var x = inset
        return layout.columns.indices.map { column in
            guard let index = active.firstIndex(of: column) else {
                // At the boundary where the column would open again.
                return CGRect(x: max(inset, min(x - gutter / 2, size.width - inset)), y: inset, width: 0, height: height)
            }
            let rect = CGRect(x: x, y: inset, width: available * fractions[index], height: height)
            x = rect.maxX + gutter
            return rect
        }
    }
    /// Columns to use while a pointer is dragging: nothing reflows sideways under the
    /// pointer, and each empty column offers a strip to drop on.
    static let dropStripWidth: CGFloat = 56
    static func dragColumns(layout: ModuleLayout, size: CGSize) -> (columns: [CGRect], strips: Set<Int>) {
        var columns = columnRects(layout: layout, size: size)
        guard !isNarrow(layout: layout, width: size.width) else { return (columns, []) }
        let strips = Set(layout.columns.indices).subtracting(layout.activeColumns)
        // Neighbouring empty columns share one boundary: sit their strips side by side.
        for column in strips {
            let peers = strips.filter { abs(columns[$0].minX - columns[column].minX) < 1 }.sorted()
            let total = dropStripWidth * CGFloat(peers.count)
            let start = min(max(8, columns[column].minX - total / 2), max(8, size.width - 8 - total))
            let offset = CGFloat(peers.firstIndex(of: column) ?? 0) * dropStripWidth
            columns[column] = CGRect(x: start + offset, y: columns[column].minY, width: 0, height: columns[column].height)
        }
        for column in strips { columns[column].size.width = dropStripWidth }
        return (columns, strips)
    }
    static func frames(layout: ModuleLayout, size: CGSize, columns fixed: [CGRect]? = nil) -> (columns: [CGRect], modules: [ModuleID: CGRect]) {
        let narrow = isNarrow(layout: layout, width: size.width)
        let columns = fixed ?? columnRects(layout: layout, size: size)
        let layout = presentation(layout: layout, width: size.width)
        let hosts = narrow ? [:] : layout.headerHosts
        let inset: CGFloat = 8
        var frames: [ModuleID: CGRect] = [:]
        for column in layout.columns.indices where hosts[column] == nil {
            let rect = columns[column]
            // Headers from a column holding nothing else keep their side of the host column.
            let ids = ((0..<column).filter { hosts[$0] == column } + [column] + (column..<layout.columns.count).filter { hosts[$0] == column })
                .flatMap { layout.columns[$0] }.filter { !layout.hidden.contains($0) }
            let open = ids.filter { !layout.collapsed.contains($0) }
            let fixed = CGFloat(ids.count - open.count) * Self.headerHeight + CGFloat(max(0, ids.count - 1)) * Self.gutter
            let minimums = open.reduce(0.0) { $0 + (narrow ? layout.narrow?.minimumHeights[$1] ?? 240 : 0) }
            let budget = max(0, rect.height - fixed - minimums)
            let weight = open.reduce(0.0) { $0 + (layout.weights[$1] ?? 1) }
            var y = inset
            for id in ids {
                let h = layout.collapsed.contains(id) ? Self.headerHeight : (narrow ? CGFloat(layout.narrow?.minimumHeights[id] ?? 240) : 0) + budget * (layout.weights[id] ?? 1) / max(Double.leastNonzeroMagnitude, weight)
                frames[id] = CGRect(x: rect.minX, y: y, width: rect.width, height: h)
                y += h + Self.gutter
            }
        }
        return (columns, frames)
    }
}

extension ModuleLayout {
    private func visible(_ column: Int) -> [ModuleID] { columns[column].filter { !hidden.contains($0) } }
    private func isOpen(_ column: Int) -> Bool { visible(column).contains { !collapsed.contains($0) } }
    var hasOpenModule: Bool { columns.indices.contains(where: isOpen) }
    /// Columns that get width: those with an open module, or, when nothing is open,
    /// those with a header left to show.
    var activeColumns: [Int] {
        let open = columns.indices.filter(isOpen)
        return open.isEmpty ? columns.indices.filter { !visible($0).isEmpty } : open
    }
    /// A column of shrunk headers gives its width away; its headers sit in the nearest open column.
    var headerHosts: [Int: Int] {
        guard hasOpenModule else { return [:] }
        let active = activeColumns
        var result: [Int: Int] = [:]
        for column in columns.indices where !active.contains(column) && !visible(column).isEmpty {
            result[column] = active.min { (abs($0 - column), $0) < (abs($1 - column), $1) }
        }
        return result
    }
    var fillKey: String { activeColumns.map(String.init).joined() }
    /// Fractions for `activeColumns`, summing to 1. Freed width goes to an open Orchestrator
    /// first, otherwise to the remaining columns in proportion.
    var activeWidths: [Double] {
        let active = activeColumns
        if active.count == columns.count { return widths }
        if let saved = filled?[fillKey], saved.count == active.count,
           saved.allSatisfy({ $0.isFinite && $0 >= 0.04 }), abs(saved.reduce(0, +) - 1) < 0.001 { return saved }
        let total = active.reduce(0.0) { $0 + widths[$1] }
        if !hidden.contains(.chat), !collapsed.contains(.chat), let chat = location(.chat)?.column {
            return active.map { widths[$0] + ($0 == chat ? 1 - total : 0) }
        }
        return active.map { widths[$0] / max(Double.leastNonzeroMagnitude, total) }
    }
}

struct ModuleSlot: Equatable {
    var column: Int
    /// Index after removing the moving module; hidden modules keep their relative order.
    var index: Int
}

/// New columns: dropping in the gap between two columns, or beyond the first or last.
extension ModuleLayout {
    static let minimumColumnWidth: CGFloat = 180
    struct Gap: Equatable {
        /// The new column's index, before the module leaves its old place.
        var boundary: Int
        var zone: CGRect
        var marker: CGRect
    }
    /// `reach` is how far a gap's hit area runs into the columns beside it.
    func newColumnGaps(size: CGSize, columns rects: [CGRect], reach: CGFloat) -> [Gap] {
        guard !ModuleGeometry.isNarrow(layout: self, width: size.width), rects.count == columns.count else { return [] }
        let active = activeColumns, gutter = ModuleGeometry.gutter
        guard let first = active.first, let last = active.last,
              (size.width - 16 - gutter * CGFloat(active.count)) / CGFloat(active.count + 1) >= Self.minimumColumnWidth else { return [] }
        func gap(_ boundary: Int, _ from: CGFloat, _ to: CGFloat) -> Gap {
            let rect = rects[first]
            return Gap(boundary: boundary, zone: CGRect(x: from - reach, y: 0, width: to - from + reach * 2, height: size.height),
                       marker: CGRect(x: (from + to) / 2 - 3, y: rect.minY, width: 6, height: rect.height))
        }
        return [gap(first, rects[first].minX - gutter, rects[first].minX)]
            + zip(active, active.dropFirst()).map { gap($1, rects[$0].maxX, rects[$1].minX) }
            + [gap(last + 1, rects[last].maxX, rects[last].maxX + gutter)]
    }
    /// A module alone on its side of the gap is already that column.
    func canOpenColumn(for id: ModuleID, at boundary: Int) -> Bool {
        guard let origin = location(id), (0...columns.count).contains(boundary) else { return false }
        let alone = !columns[origin.column].contains { $0 != id && !hidden.contains($0) }
        if alone, boundary == origin.column || boundary == origin.column + 1 { return false }
        return columns.count < Self.maximumColumns || columns[origin.column] == [id] || columns.contains([])
    }
    func inserting(_ id: ModuleID, newColumnAt boundary: Int) -> Self {
        guard canOpenColumn(for: id, at: boundary), let origin = location(id) else { return self }
        var next = self
        next.columns[origin.column].remove(at: origin.index)
        next.hidden.remove(id)
        // Its own emptied column moves, or a spare one is used, before any new one is made.
        if let spare = next.columns[origin.column].isEmpty ? origin.column : next.columns.firstIndex(of: []) {
            let width = next.widths.remove(at: spare)
            next.columns.remove(at: spare)
            let index = spare < boundary ? boundary - 1 : boundary
            next.columns.insert([id], at: index); next.widths.insert(width, at: index)
            return next
        }
        let share = 1 / Double(columns.count + 1)
        next.columns.insert([id], at: boundary)
        next.widths = widths.map { $0 * (1 - share) }
        next.widths.insert(share, at: boundary)
        next.widths = Self.atLeastMinimum(next.widths)
        return next
    }
    private static func atLeastMinimum(_ widths: [Double]) -> [Double] {
        let least = 0.1, spare = widths.reduce(0) { $0 + max(0, $1 - least) }
        guard spare > 0, widths.contains(where: { $0 < least }) else { return widths }
        let available = 1 - least * Double(widths.count)
        return widths.map { least + max(0, $0 - least) * available / spare }
    }
    /// An added column goes when its last module leaves; the first three always stay.
    var withoutEmptyExtraColumns: Self {
        var next = self
        while next.columns.count > Self.baseColumns, let empty = next.columns.firstIndex(of: []) {
            next.columns.remove(at: empty); next.widths.remove(at: empty); next.filled = nil
            let total = next.widths.reduce(0, +)
            next.widths = next.widths.map { $0 / total }
        }
        return next
    }
}

enum ModuleMoveDirection { case up, down, left, right }

extension ModuleLayout {
    func inserting(_ id: ModuleID, at slot: ModuleSlot) -> Self {
        guard let origin = location(id), columns.indices.contains(slot.column) else { return self }
        if origin.column == slot.column && origin.index == slot.index { return self }
        var next = self
        next.columns[origin.column].remove(at: origin.index)
        let index = min(max(0, slot.index), next.columns[slot.column].count)
        let before = next.columns[slot.column].dropFirst(index).first
        next.columns[slot.column].insert(id, at: index)
        if var narrow = next.narrow {
            narrow.order.removeAll { $0 == id }
            narrow.order.insert(id, at: before.flatMap { narrow.order.firstIndex(of: $0) } ?? narrow.order.endIndex)
            next.narrow = narrow
        }
        next.hidden.remove(id)
        return next
    }
    /// Use current model rectangles, never animated view frames. Retain the current slot
    /// while the pointer is inside it; this prevents oscillation as neighbours reflow.
    func slot(for id: ModuleID, at point: CGPoint, size: CGSize, columns fixed: [CGRect]? = nil, strips: Set<Int> = []) -> ModuleSlot? {
        let geometry = ModuleGeometry.frames(layout: self, size: size, columns: fixed)
        // Strips lie over their neighbours, so they are tested first.
        let order = strips.sorted() + columns.indices.filter { !strips.contains($0) }
        guard let column = order.first(where: { geometry.columns[$0].insetBy(dx: 4, dy: 0).contains(point) }) else { return nil }
        if ModuleGeometry.isNarrow(layout: self, width: size.width), let narrow {
            if geometry.modules[id]?.contains(point) == true, let origin = location(id) {
                return ModuleSlot(column: origin.column, index: origin.index)
            }
            for other in narrow.order where other != id && !hidden.contains(other) {
                if let rect = geometry.modules[other], point.y < rect.midY, let target = location(other) {
                    let adjustment = location(id).map { $0.column == target.column && $0.index < target.index ? 1 : 0 } ?? 0
                    return ModuleSlot(column: target.column, index: target.index - adjustment)
                }
            }
            return ModuleSlot(column: columns.count - 1, index: columns[columns.count - 1].filter { $0 != id }.count)
        }
        let remaining = columns[column].filter { $0 != id }
        if let own = geometry.modules[id], own.contains(point), let origin = location(id),
           origin.column == column || (!strips.contains(column) && headerHosts[origin.column] == column) {
            return ModuleSlot(column: origin.column, index: origin.index)
        }
        for (index, other) in remaining.enumerated() where !hidden.contains(other) {
            if let rect = geometry.modules[other], point.y < rect.midY { return ModuleSlot(column: column, index: index) }
        }
        return ModuleSlot(column: column, index: remaining.count)
    }
    func slot(for id: ModuleID, direction: ModuleMoveDirection) -> ModuleSlot? {
        guard let origin = location(id) else { return nil }
        switch direction {
        case .up, .down:
            let remaining = columns[origin.column].filter { $0 != id }
            let visible = remaining.enumerated().filter { !hidden.contains($0.element) }
            let index = direction == .up
                ? visible.last(where: { $0.offset < origin.index })?.offset
                : visible.first(where: { $0.offset >= origin.index }).map { $0.offset + 1 }
            return index.map { ModuleSlot(column: origin.column, index: $0) }
        case .left, .right:
            let column = origin.column + (direction == .left ? -1 : 1)
            guard columns.indices.contains(column) else { return nil }
            return ModuleSlot(column: column, index: min(origin.index, columns[column].count))
        }
    }
}
