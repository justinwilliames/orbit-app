import AppKit
import Combine

/// Stable identifiers are also the on-disk schema.
enum ModuleID: String, CaseIterable, Codable, Identifiable {
    case missions, chat, map, cast, slack, systemHealth
    var id: String { rawValue }
    var title: String {
        switch self {
        case .missions: return "Missions"
        case .chat: return "Orchestrator"
        case .map: return "Live map"
        case .cast: return "Agents"
        case .slack: return "Slack"
        case .systemHealth: return "System Health"
        }
    }
}

enum ModulePreset: String, CaseIterable, Codable {
    case `default` = "Default", comms = "Comms", mapFocus = "Map focus"
}

/// Stored with a preset, so future built-in changes cannot rewrite saved layouts.
struct ModuleNarrowLayout: Codable, Equatable {
    var order: [ModuleID]
    var collapsed: Set<ModuleID>
    var minimumHeights: [ModuleID: Double]

    static let standard = Self(order: [.missions, .chat, .map, .cast, .slack, .systemHealth],
                               collapsed: [.map, .cast, .slack, .systemHealth],
                               minimumHeights: [.missions: 420, .chat: 440])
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

    static func preset(_ preset: ModulePreset) -> Self {
        switch preset {
        case .default:
            // When Usage ships, append it below System Health on the right, collapsed.
            return Self(columns: [[.cast, .missions], [.chat], [.map, .systemHealth, .slack]], widths: [0.24, 0.48, 0.28], hidden: [.slack], narrow: .standard)
        case .comms:
            return Self(columns: [[.cast, .missions], [.chat], [.slack, .map, .systemHealth]], widths: [0.24, 0.48, 0.28], hidden: [.missions, .map, .systemHealth], narrow: .standard)
        case .mapFocus:
            return Self(columns: [[.missions], [.map], [.chat, .cast, .slack, .systemHealth]], widths: [0.28, 0.44, 0.28], collapsed: [.cast, .slack, .systemHealth], narrow: .standard)
        }
    }
    /// Add a newly shipped module without discarding the user's saved arrangement.
    var addingHealthIfNeeded: Self {
        var result = self
        if version == 1, columns.count == 3, !columns.flatMap({ $0 }).contains(.systemHealth) {
            result.columns[2].append(.systemHealth); result.hidden.insert(.systemHealth)
        }
        return result
    }
    /// Reject a corrupt/unknown schema rather than producing missing or duplicate panes.
    var isValid: Bool {
        version == 1 && columns.count == 3 && widths.count == 3 &&
        widths.allSatisfy { $0.isFinite && $0 >= 0.1 - 1e-9 && $0 <= 0.8 + 1e-9 } &&
        abs(widths.reduce(0, +) - 1) < 0.001 &&
        columns.flatMap { $0 }.count == ModuleID.allCases.count &&
        Set(columns.flatMap { $0 }) == Set(ModuleID.allCases) &&
        weights.values.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 1000 } &&
        (narrow.map { Set($0.order) == Set(ModuleID.allCases) && $0.order.count == ModuleID.allCases.count &&
            $0.minimumHeights.values.allSatisfy { $0.isFinite && $0 >= 32 && $0 <= 10000 } } ?? true)
    }
    func location(_ id: ModuleID) -> (column: Int, index: Int)? {
        for (column, modules) in columns.enumerated() {
            if let index = modules.firstIndex(of: id) { return (column, index) }
        }
        return nil
    }
}

enum ModuleDrop: Equatable {
    case swap(ModuleID)
    case insert(column: Int, before: ModuleID?)
}

/// Mutations are explicit user actions; counts and content updates never change the layout.
@MainActor
final class ModuleLayoutStore: ObservableObject {
    static let shared = ModuleLayoutStore()
    static let storageKey = "modules.layout.v1"
    @Published private(set) var layout: ModuleLayout
    @Published private(set) var savedPresets: [String: ModuleLayout]
    @Published private(set) var expanded: ModuleID?
    @Published var focused: ModuleID = .missions { didSet { ExceptionCapture.shared.updateContext() } }
    private(set) var moveOrigin: ModuleLayout?
    private(set) var moving: ModuleID?
    var moveRequested: ((ModuleID) -> Void)?
    private let defaults: UserDefaults
    private(set) var selectedPreset: ModulePreset?
    private var presetWidths: [String: [Double]] = [:]
    var changed: (() -> Void)?
    /// The retained native workspace acknowledges that the revealed module has usable pixels.
    var revealPresentation: ((ModuleID) -> Bool)?
    let presetApplied = PassthroughSubject<Void, Never>()

    init(defaults: UserDefaults = UISnapshotMode.defaults) {
        self.defaults = defaults
        selectedPreset = defaults.string(forKey: Self.storageKey + ".selected").flatMap(ModulePreset.init(rawValue:))
        presetWidths = (defaults.dictionary(forKey: Self.storageKey + ".widths") as? [String: [Double]] ?? [:])
            .filter { ModulePreset(rawValue: $0.key) != nil }
        let restored = defaults.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode(ModuleLayout.self, from: $0).addingHealthIfNeeded }
        let presets = defaults.data(forKey: Self.storageKey + ".presets").flatMap { try? JSONDecoder().decode([String: ModuleLayout].self, from: $0) } ?? [:]
        let selection = defaults.string(forKey: Self.storageKey + ".selected")
        let retired = ModuleLayout(columns: [[.map, .chat], [.missions], [.cast, .slack, .systemHealth]], widths: [0.42, 0.34, 0.24], collapsed: [.cast], hidden: [.systemHealth])
        let removed = (selection != nil && selectedPreset == nil) || (selection == nil && restored == retired && !presets.values.contains(where: { $0.addingHealthIfNeeded == retired }))
        layout = !removed && restored?.isValid == true ? restored! : .preset(.default)
        if removed { selectedPreset = .default }
        if restored == nil { selectedPreset = .default }
        savedPresets = presets.mapValues(\.addingHealthIfNeeded).filter { $0.value.isValid }
        if removed && selection != nil { persist() }
    }
    func persist() {
        if let selectedPreset {
            presetWidths[selectedPreset.rawValue] = layout.widths
            defaults.set(selectedPreset.rawValue, forKey: Self.storageKey + ".selected")
        } else { defaults.removeObject(forKey: Self.storageKey + ".selected") }
        defaults.set(presetWidths, forKey: Self.storageKey + ".widths")
        if let data = try? JSONEncoder().encode(layout) { defaults.set(data, forKey: Self.storageKey) }
    }
    private func update(_ body: (inout ModuleLayout) -> Void, persist: Bool = true) {
        let before = layout
        body(&layout)
        for id in ModuleID.allCases {
            let wasOpen = !before.hidden.contains(id) && !before.collapsed.contains(id)
            let isOpen = !layout.hidden.contains(id) && !layout.collapsed.contains(id)
            if wasOpen != isOpen {
                LocalEvents.shared.record(isOpen ? "module.open" : "module.close", surface: id.rawValue, target: id.rawValue)
                if isOpen && id == .map { LocalEvents.shared.record("map.open", surface: "map") }
            }
            if before.location(id)?.column != layout.location(id)?.column || before.location(id)?.index != layout.location(id)?.index {
                LocalEvents.shared.record("module.move", surface: id.rawValue, target: id.rawValue, props: ["column": layout.location(id)?.column ?? -1, "index": layout.location(id)?.index ?? -1])
            }
        }
        if persist { self.persist() }
        changed?()
    }
    func apply(_ preset: ModulePreset) {
        cancelMove()
        expanded = nil
        persist()
        selectedPreset = preset
        update {
            $0 = .preset(preset)
            if let widths = presetWidths[preset.rawValue] {
                var candidate = $0; candidate.widths = widths
                if candidate.isValid { $0 = candidate }
            }
        }
        presetApplied.send()
    }
    func reset() {
        cancelMove()
        selectedPreset = .default
        presetWidths[ModulePreset.default.rawValue] = ModuleLayout.preset(.default).widths
        expanded = nil
        update { $0 = .preset(.default) }
        presetApplied.send()
    }
    func applySaved(_ name: String) {
        cancelMove()
        guard let saved = savedPresets[name] else { return }
        persist(); selectedPreset = nil
        expanded = nil; update { $0 = saved }
        presetApplied.send()
    }
    func savePreset(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !ModulePreset.allCases.contains(where: { $0.rawValue == name }) else { return }
        savedPresets[name] = layout
        if let data = try? JSONEncoder().encode(savedPresets) { defaults.set(data, forKey: Self.storageKey + ".presets") }
        changed?()
    }
    @discardableResult func beginMove(_ id: ModuleID) -> Bool {
        guard expanded == nil, !layout.hidden.contains(id), moving == nil else { return false }
        moveOrigin = layout; moving = id; focused = id
        return true
    }
    func previewMove(to slot: ModuleSlot) {
        guard let moving else { return }
        // Derive each preview from the pickup arrangement. Desktop and narrow orders
        // can differ, so returning to the pickup slot must restore both exactly.
        let next = (moveOrigin ?? layout).inserting(moving, at: slot)
        guard next != layout else { return }
        update({ $0 = next }, persist: false)
    }
    func moveByKeyboard(_ direction: ModuleMoveDirection) {
        guard let moving, let slot = layout.slot(for: moving, direction: direction) else { return }
        previewMove(to: slot)
    }
    func cancelMove() {
        guard let origin = moveOrigin else { return }
        moving = nil; moveOrigin = nil
        update({ $0 = origin }, persist: false)
    }
    func finishMove(undoManager: UndoManager?) {
        guard let origin = moveOrigin else { return }
        moving = nil; moveOrigin = nil
        guard origin != layout else { return }
        registerRestore(origin, undoManager: undoManager)
        persist()
    }
    private func registerRestore(_ value: ModuleLayout, undoManager: UndoManager?) {
        undoManager?.registerUndo(withTarget: self) { [weak undoManager] target in
            target.cancelMove()
            let previous = target.layout
            target.update {
                $0.columns = value.columns
                if let order = value.narrow?.order { $0.narrow?.order = order }
            }
            target.registerRestore(previous, undoManager: undoManager)
        }
        undoManager?.setActionName("Move module")
    }
    func hide(_ id: ModuleID) {
        cancelMove()
        if expanded == id { expanded = nil }
        update { $0.hidden.insert(id) }
    }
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
                guard (0..<3).contains(column), before != source,
                      before == nil || value.columns[column].contains(before!) else { return }
                value.columns[from.column].remove(at: from.index)
                let index = before.flatMap { value.columns[column].firstIndex(of: $0) } ?? value.columns[column].endIndex
                value.columns[column].insert(source, at: index)
            }
            value.hidden.remove(source)
        }
    }
    /// During native divider tracking only frames change. Disk IO occurs on mouse-up.
    func resizeColumns(_ boundary: Int, delta: Double, initial: [Double], minimumFraction: Double = 0.1) {
        guard (0..<2).contains(boundary), initial.count == 3 else { return }
        let sum = initial[boundary] + initial[boundary + 1]
        let minimum = min(max(0.1, minimumFraction), sum / 2)
        let first = min(sum - minimum, max(minimum, initial[boundary] + delta))
        update({ $0.widths[boundary] = first; $0.widths[boundary + 1] = sum - first }, persist: false)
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
        result.columns = [narrow.order, [], []]
        result.widths = [1, 0, 0]
        result.collapsed = narrow.collapsed
        return result
    }
    static func contentHeight(layout: ModuleLayout, width: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard isNarrow(layout: layout, width: width), let narrow = layout.narrow else { return viewportHeight }
        let ids = narrow.order.filter { !layout.hidden.contains($0) }
        let rows = ids.reduce(CGFloat.zero) { $0 + (narrow.collapsed.contains($1) ? headerHeight : CGFloat(narrow.minimumHeights[$1] ?? 240)) }
        return max(viewportHeight, rows + CGFloat(max(0, ids.count - 1)) * gutter + 16)
    }
    static func frames(layout: ModuleLayout, size: CGSize) -> (columns: [CGRect], modules: [ModuleID: CGRect]) {
        let narrow = isNarrow(layout: layout, width: size.width)
        let layout = presentation(layout: layout, width: size.width)
        let inset: CGFloat = 8
        let available = max(0, size.width - inset * 2 - (narrow ? 0 : Self.gutter * 2))
        let height = max(0, contentHeight(layout: layout, width: size.width, viewportHeight: size.height) - inset * 2)
        var x = inset
        var columns: [CGRect] = []
        var frames: [ModuleID: CGRect] = [:]
        for column in 0..<3 {
            let rect = CGRect(x: x, y: inset, width: available * layout.widths[column], height: height)
            columns.append(rect); x = rect.maxX + Self.gutter
            let ids = layout.columns[column].filter { !layout.hidden.contains($0) }
            let open = ids.filter { !layout.collapsed.contains($0) }
            let fixed = CGFloat(ids.count - open.count) * Self.headerHeight + CGFloat(max(0, ids.count - 1)) * Self.gutter
            let minimums = open.reduce(0.0) { $0 + (narrow ? layout.narrow?.minimumHeights[$1] ?? 240 : 0) }
            let budget = max(0, height - fixed - minimums)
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

struct ModuleSlot: Equatable {
    var column: Int
    /// Index after removing the moving module; hidden modules keep their relative order.
    var index: Int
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
    func slot(for id: ModuleID, at point: CGPoint, size: CGSize) -> ModuleSlot? {
        let geometry = ModuleGeometry.frames(layout: self, size: size)
        guard let column = geometry.columns.firstIndex(where: { $0.insetBy(dx: 4, dy: 0).contains(point) }) else { return nil }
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
            return ModuleSlot(column: 2, index: columns[2].filter { $0 != id }.count)
        }
        let remaining = columns[column].filter { $0 != id }
        if let own = geometry.modules[id], own.contains(point), let origin = location(id), origin.column == column {
            return ModuleSlot(column: column, index: origin.index)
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
