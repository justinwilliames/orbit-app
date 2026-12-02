import AppKit
import Combine

/// Stable identifiers are also the on-disk schema and the private drag payload.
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

struct ModuleLayout: Codable, Equatable {
    var version = 1
    var columns: [[ModuleID]]
    var widths: [Double]
    var weights: [ModuleID: Double] = [:]
    var collapsed: Set<ModuleID> = []
    var hidden: Set<ModuleID> = []

    static func preset(_ preset: ModulePreset) -> Self {
        switch preset {
        case .default:
            // When Usage ships, append it below System Health on the right, collapsed.
            return Self(columns: [[.cast, .missions], [.chat], [.map, .systemHealth, .slack]], widths: [0.24, 0.48, 0.28], hidden: [.slack])
        case .comms:
            return Self(columns: [[.cast, .missions], [.chat], [.slack, .map, .systemHealth]], widths: [0.24, 0.48, 0.28], hidden: [.missions, .map, .systemHealth])
        case .mapFocus:
            return Self(columns: [[.missions, .cast], [.map], [.chat, .slack, .systemHealth]], widths: [0.22, 0.54, 0.24], collapsed: [.cast], hidden: [.systemHealth])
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
        weights.values.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 1000 }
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
    private let defaults: UserDefaults
    private(set) var selectedPreset: ModulePreset?
    private var presetWidths: [String: [Double]] = [:]
    var changed: (() -> Void)?
    /// The retained native workspace acknowledges that the revealed module has usable pixels.
    var revealPresentation: ((ModuleID) -> Bool)?

    init(defaults: UserDefaults = UISnapshotMode.defaults) {
        self.defaults = defaults
        selectedPreset = defaults.string(forKey: Self.storageKey + ".selected").flatMap(ModulePreset.init(rawValue:))
        presetWidths = defaults.dictionary(forKey: Self.storageKey + ".widths") as? [String: [Double]] ?? [:]
        let restored = defaults.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode(ModuleLayout.self, from: $0).addingHealthIfNeeded }
        let presets = defaults.data(forKey: Self.storageKey + ".presets").flatMap { try? JSONDecoder().decode([String: ModuleLayout].self, from: $0) } ?? [:]
        let selection = defaults.string(forKey: Self.storageKey + ".selected")
        let retired = ModuleLayout(columns: [[.map, .chat], [.missions], [.cast, .slack, .systemHealth]], widths: [0.42, 0.34, 0.24], collapsed: [.cast], hidden: [.systemHealth])
        let removed = (selection != nil && selectedPreset == nil) || (selection == nil && restored == retired && !presets.values.contains(where: { $0.addingHealthIfNeeded == retired }))
        layout = !removed && restored?.isValid == true ? restored! : .preset(.default)
        if removed { selectedPreset = .default }
        if restored == nil { selectedPreset = .default }
        savedPresets = presets.mapValues(\.addingHealthIfNeeded).filter { $0.value.isValid }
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
    }
    func reset() {
        selectedPreset = .default
        presetWidths[ModulePreset.default.rawValue] = ModuleLayout.preset(.default).widths
        expanded = nil
        update { $0 = .preset(.default) }
    }
    func applySaved(_ name: String) {
        guard let saved = savedPresets[name] else { return }
        persist(); selectedPreset = nil
        expanded = nil; update { $0 = saved }
    }
    func savePreset(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !ModulePreset.allCases.contains(where: { $0.rawValue == name }) else { return }
        savedPresets[name] = layout
        if let data = try? JSONEncoder().encode(savedPresets) { defaults.set(data, forKey: Self.storageKey + ".presets") }
        changed?()
    }
    func hide(_ id: ModuleID) {
        if expanded == id { expanded = nil }
        update { $0.hidden.insert(id) }
    }
    func restore(_ id: ModuleID) { update { $0.hidden.remove(id) } }
    func toggleCollapse(_ id: ModuleID) {
        if expanded == id { expanded = nil }
        update { if !$0.collapsed.insert(id).inserted { $0.collapsed.remove(id) } }
    }
    func expand(_ id: ModuleID?) {
        if let id { focused = id }
        expanded = expanded == id ? nil : id
        changed?()
    }
    @discardableResult func reveal(_ id: ModuleID) -> Bool {
        expanded = nil; focused = id
        update {
            if $0.location(id) == nil { $0.columns[$0.columns.count - 1].append(id) }
            $0.hidden.remove(id); $0.collapsed.remove(id)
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
