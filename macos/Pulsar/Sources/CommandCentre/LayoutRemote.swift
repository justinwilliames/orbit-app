import Foundation

/// Layout changes asked for from outside the window: the Orchestrator seat's MCP tools and
/// the `pulsar-layout` script, through `GET /layout` and `POST /layout` on the local daemon.
///
/// A request is a list of actions applied in order to a copy of the layout. Nothing changes
/// on screen unless every action is valid, so a refused request leaves the layout as it was.
///
/// Positions are objects so the grid can slot in later: today `{"column": 2, "index": 0}`
/// or `{"newColumnAt": 0}`; a grid build can accept `{"grid": {...}}` without changing the
/// other shapes. A grid position is refused for now with a clear error.
enum LayoutRemote {
    struct Failure: Error, Equatable {
        var message: String
        /// The action that failed, counted from 0, when one did.
        var action: Int?
    }

    /// Height shares outside this range leave a module too small to read.
    static let heightShare = 0.1...0.9
    static let columnWidth = 0.1...0.8

    // MARK: Module names

    /// A module by its id, its shown title or a common name, any case.
    static func module(_ raw: Any?) -> ModuleID? {
        guard let raw = raw as? String else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        if let id = ModuleID.allCases.first(where: { $0.rawValue.lowercased() == name.replacingOccurrences(of: " ", with: "") || $0.title.lowercased() == name }) {
            return id
        }
        let aliases: [String: ModuleID] = [
            "orchestrator": .chat, "pulsar chat": .chat, "chat": .chat,
            "map": .map, "live map": .map,
            "agents": .cast, "cast": .cast, "team": .cast,
            "health": .systemHealth, "system health": .systemHealth,
            "slack": .slack, "missions": .missions, "mission": .missions,
        ]
        return aliases[name]
    }

    // MARK: Snapshot

    /// Every column and module as the window would draw them at full width.
    static func snapshot(_ layout: ModuleLayout, view: (key: String?, name: String, kind: String, edited: Bool),
                         builtIn: [String], saved: [String]) -> [String: Any] {
        let active = layout.activeColumns, shown = layout.activeWidths
        func shownWidth(_ column: Int) -> Double { active.firstIndex(of: column).map { round(shown[$0]) } ?? 0 }
        let columns: [[String: Any]] = layout.columns.enumerated().map { index, ids in
            ["index": index, "width": round(layout.widths[index]), "shownWidth": shownWidth(index), "modules": ids.map(\.rawValue)]
        }
        let modules: [[String: Any]] = ModuleID.toggleOrder.map { id in
            var row: [String: Any] = ["id": id.rawValue, "title": id.title,
                                      "shown": !layout.hidden.contains(id), "collapsed": layout.collapsed.contains(id)]
            if let place = layout.location(id) {
                row["position"] = ["column": place.column, "index": place.index]
                row["width"] = round(layout.widths[place.column])
                row["shownWidth"] = shownWidth(place.column)
            }
            row["height"] = heightShare(of: id, in: layout).map(round) ?? NSNull()
            row["grid"] = layout.grid?[.module(id)].map(gridObject) ?? NSNull()
            let spans = ModuleGridLimits.table[.module(id)]!
            row["limits"] = ["width": ["min": columnWidth.lowerBound, "max": columnWidth.upperBound],
                             "height": ["min": heightShare.lowerBound, "max": heightShare.upperBound],
                             "gridSpan": ["minColumns": spans.minColumns, "maxColumns": spans.maxColumns,
                                          "minRows": spans.minRows, "maxRows": spans.maxRows]]
            return row
        }
        return [
            "view": ["key": view.key ?? NSNull(), "name": view.name, "kind": view.kind, "edited": view.edited],
            "views": ["builtIn": builtIn, "saved": saved],
            "columns": columns,
            "modules": modules,
            "limits": ["columns": ["min": ModuleLayout.baseColumns, "max": ModuleLayout.maximumColumns],
                       "columnWidth": ["min": columnWidth.lowerBound, "max": columnWidth.upperBound],
                       "heightShare": ["min": heightShare.lowerBound, "max": heightShare.upperBound]],
            "placement": "columns",
        ]
    }
    private static func round(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
    private static func gridObject(_ rect: GridRect) -> [String: Int] {
        ["column": rect.column, "row": rect.row, "columnSpan": rect.columnSpan, "rowSpan": rect.rowSpan]
    }
    /// The module's share of its column's open height, or nil when it has no height to share.
    static func heightShare(of id: ModuleID, in layout: ModuleLayout) -> Double? {
        guard let place = layout.location(id), !layout.hidden.contains(id), !layout.collapsed.contains(id) else { return nil }
        let open = layout.columns[place.column].filter { !layout.hidden.contains($0) && !layout.collapsed.contains($0) }
        let total = open.reduce(0.0) { $0 + (layout.weights[$1] ?? 1) }
        return (layout.weights[id] ?? 1) / max(Double.leastNonzeroMagnitude, total)
    }

    // MARK: Plan

    /// What a request asks for, checked before anything is applied.
    struct Plan: Equatable {
        /// A built-in or saved view to switch to first, by its stored key.
        var view: String?
        /// Edits applied on top of the view, or of the current layout.
        var edits: [Edit] = []
        /// A name to save the result under, last.
        var saveAs: String?
        var reset = false
    }
    enum Edit: Equatable {
        case move(ModuleID, column: Int, index: Int?)
        case moveToNewColumn(ModuleID, boundary: Int)
        case width(ModuleID, Double)
        case widthBy(ModuleID, Double)
        case height(ModuleID, Double)
        case show(ModuleID), hide(ModuleID), collapse(ModuleID), expand(ModuleID)
    }

    /// Reads the request body: `{"actions": [...]}` or one action object.
    static func plan(_ body: Any, viewKey: (String) -> String?, canSave: (String) -> Bool) throws -> Plan {
        let actions: [Any]
        if let object = body as? [String: Any], let list = object["actions"] as? [Any] { actions = list }
        else if let object = body as? [String: Any], object["op"] != nil { actions = [object] }
        else { throw Failure(message: "Send {\"actions\": [...]} or one action object with an \"op\".") }
        guard !actions.isEmpty else { throw Failure(message: "No actions to apply.") }
        guard actions.count <= 20 else { throw Failure(message: "At most 20 actions in one request.") }
        var plan = Plan()
        for (index, raw) in actions.enumerated() {
            func fail(_ message: String) -> Failure { Failure(message: message, action: index) }
            guard let action = raw as? [String: Any], let op = action["op"] as? String else { throw fail("Each action needs an \"op\".") }
            func target() throws -> ModuleID {
                guard let id = module(action["module"]) else {
                    throw fail("Unknown module \(String(describing: action["module"] ?? "(none)")). Modules: \(ModuleID.toggleOrder.map(\.rawValue).joined(separator: ", ")).")
                }
                return id
            }
            func number(_ key: String) throws -> Double {
                guard let value = action[key] as? NSNumber, value.doubleValue.isFinite else { throw fail("\"\(key)\" must be a number.") }
                return value.doubleValue
            }
            switch op.lowercased() {
            case "preset", "view", "apply_view":
                guard plan.view == nil, !plan.reset else { throw fail("Only one view switch per request.") }
                guard plan.edits.isEmpty, plan.saveAs == nil else { throw fail("Switch view first, before other actions.") }
                guard let name = action["name"] as? String, let key = viewKey(name) else {
                    throw fail("Unknown view \(String(describing: action["name"] ?? "(none)")). Use one of the names in layout_get's views.")
                }
                plan.view = key
            case "reset":
                guard plan.view == nil, !plan.reset, plan.edits.isEmpty, plan.saveAs == nil else { throw fail("Reset must be the first and only view switch.") }
                plan.reset = true
            case "save_view", "save":
                guard plan.saveAs == nil else { throw fail("Only one save per request.") }
                guard let name = (action["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { throw fail("save_view needs a \"name\".") }
                guard canSave(name) else { throw fail("Can't save as \"\(name)\": it is empty, over 60 characters, or a built-in view's name.") }
                plan.saveAs = name
            default:
                guard plan.saveAs == nil else { throw fail("save_view must be the last action.") }
                let id = try target()
                switch op.lowercased() {
                case "move":
                    guard let to = action["to"] as? [String: Any] else { throw fail("move needs \"to\": {\"column\": n} or {\"newColumnAt\": n}.") }
                    if to["grid"] != nil { throw fail("Grid positions are not available in this build; use {\"column\": n}.") }
                    if let boundary = to["newColumnAt"] as? Int { plan.edits.append(.moveToNewColumn(id, boundary: boundary)) }
                    else if let column = to["column"] as? Int { plan.edits.append(.move(id, column: column, index: to["index"] as? Int)) }
                    else { throw fail("\"to\" needs an integer \"column\" or \"newColumnAt\".") }
                case "resize":
                    var any = false
                    if action["width"] != nil { plan.edits.append(.width(id, try number("width"))); any = true }
                    if action["widthBy"] != nil { plan.edits.append(.widthBy(id, try number("widthBy"))); any = true }
                    if action["height"] != nil { plan.edits.append(.height(id, try number("height"))); any = true }
                    guard any else { throw fail("resize needs \"width\", \"widthBy\" or \"height\" (fractions, e.g. 0.5).") }
                case "show": plan.edits.append(.show(id))
                case "hide": plan.edits.append(.hide(id))
                case "collapse": plan.edits.append(.collapse(id))
                case "expand", "uncollapse": plan.edits.append(.expand(id))
                default:
                    throw fail("Unknown op \"\(op)\". Ops: move, resize, show, hide, collapse, expand, preset, reset, save_view.")
                }
            }
        }
        return plan
    }

    // MARK: Edits

    /// Applies edits to a copy. Throws, naming the action, when any edit is impossible.
    static func applying(_ edits: [Edit], to start: ModuleLayout, offset: Int = 0) throws -> ModuleLayout {
        var layout = start
        for (index, edit) in edits.enumerated() {
            func fail(_ message: String) -> Failure { Failure(message: message, action: index + offset) }
            switch edit {
            case .move(let id, let column, let slot):
                guard layout.columns.indices.contains(column) else {
                    throw fail("Column \(column) does not exist: columns are 0 to \(layout.columns.count - 1), left to right. Use {\"newColumnAt\": n} for a new one.")
                }
                let remaining = layout.columns[column].filter { $0 != id }.count
                let at = slot ?? remaining
                guard (0...remaining).contains(at) else { throw fail("Index \(at) is outside column \(column) (0 to \(remaining)).") }
                layout = layout.inserting(id, at: ModuleSlot(column: column, index: at))
                layout = layout.withoutEmptyExtraColumns
            case .moveToNewColumn(let id, let boundary):
                guard layout.canOpenColumn(for: id, at: boundary) else {
                    throw fail(layout.columns.count >= ModuleLayout.maximumColumns
                        ? "No room for a new column: the layout already has the maximum \(ModuleLayout.maximumColumns)."
                        : "\(id.title) can't open a new column at \(boundary): it is already alone there, or 0 to \(layout.columns.count) is the range.")
                }
                layout = layout.inserting(id, newColumnAt: boundary)
            case .width(let id, let value):
                layout = try width(of: id, to: value, in: layout, fail: fail)
            case .widthBy(let id, let delta):
                guard let column = layout.location(id)?.column else { throw fail("\(id.title) has no column.") }
                layout = try width(of: id, to: layout.widths[column] + delta, in: layout, fail: fail)
            case .height(let id, let share):
                layout = try height(of: id, to: share, in: layout, fail: fail)
            case .show(let id):
                layout.hidden.remove(id)
            case .hide(let id):
                layout.hidden.insert(id)
            case .collapse(let id):
                guard !layout.hidden.contains(id) else { throw fail("\(id.title) is hidden; show it before collapsing it.") }
                layout.collapsed.insert(id)
            case .expand(let id):
                layout.hidden.remove(id); layout.collapsed.remove(id); layout.narrow?.collapsed.remove(id)
            }
        }
        guard ModuleID.allCases.contains(where: { !layout.hidden.contains($0) }) else {
            throw Failure(message: "That would hide every module; keep at least one shown.")
        }
        guard layout.isValid else { throw Failure(message: "The result is not a valid layout; nothing was changed.") }
        return layout
    }

    /// Sets the width of a module's column. The other columns share the rest in proportion,
    /// each kept between the column limits; a width that leaves them no room is refused.
    static func width(of id: ModuleID, to value: Double, in layout: ModuleLayout, fail: (String) -> Failure) throws -> ModuleLayout {
        guard let column = layout.location(id)?.column else { throw fail("\(id.title) has no column.") }
        guard value >= columnWidth.lowerBound - 1e-9, value <= columnWidth.upperBound + 1e-9 else {
            throw fail("Width \(fmt(value)) for \(id.title) is outside \(fmt(columnWidth.lowerBound)) to \(fmt(columnWidth.upperBound)) of the window.")
        }
        let others = layout.columns.indices.filter { $0 != column }
        let rest = 1 - value
        let least = columnWidth.lowerBound * Double(others.count), most = columnWidth.upperBound * Double(others.count)
        guard rest >= least - 1e-9, rest <= most + 1e-9 else {
            throw fail("Width \(fmt(value)) for \(id.title) leaves \(fmt(rest)) for \(others.count) other columns, which need \(fmt(least)) to \(fmt(most)).")
        }
        var next = layout
        next.widths[column] = value
        // Share the rest in proportion, then pin any column past a limit and share again.
        var free = others, budget = rest
        while !free.isEmpty {
            let total = free.reduce(0.0) { $0 + layout.widths[$1] }
            let shares = free.map { total > 0 ? budget * layout.widths[$0] / total : budget / Double(free.count) }
            let over = zip(free, shares).filter { !columnWidth.contains($0.1) }
            if over.isEmpty {
                for (other, share) in zip(free, shares) { next.widths[other] = share }
                break
            }
            for (other, share) in over {
                let pinned = min(max(share, columnWidth.lowerBound), columnWidth.upperBound)
                next.widths[other] = pinned; budget -= pinned
                free.removeAll { $0 == other }
            }
        }
        // Widths dragged while a column was empty would override these.
        next.filled = nil
        guard next.widths.allSatisfy({ $0 >= columnWidth.lowerBound - 1e-6 && $0 <= columnWidth.upperBound + 1e-6 }),
              abs(next.widths.reduce(0, +) - 1) < 0.0005 else {
            throw fail("Width \(fmt(value)) for \(id.title) can't be fitted with every other column between \(fmt(columnWidth.lowerBound)) and \(fmt(columnWidth.upperBound)).")
        }
        return next
    }

    /// Sets a module's share of its column's open height; the other open modules there share the rest.
    static func height(of id: ModuleID, to share: Double, in layout: ModuleLayout, fail: (String) -> Failure) throws -> ModuleLayout {
        guard heightShare.contains(share) else {
            throw fail("Height \(fmt(share)) for \(id.title) is outside \(fmt(heightShare.lowerBound)) to \(fmt(heightShare.upperBound)) of its column.")
        }
        guard let column = layout.location(id)?.column, !layout.hidden.contains(id), !layout.collapsed.contains(id) else {
            throw fail("\(id.title) is hidden or collapsed; show or expand it first.")
        }
        let open = layout.columns[column].filter { !layout.hidden.contains($0) && !layout.collapsed.contains($0) }
        guard open.count > 1 else { throw fail("\(id.title) is the only open module in its column, so it already has the full height.") }
        let total = open.reduce(0.0) { $0 + (layout.weights[$1] ?? 1) }
        let othersTotal = total - (layout.weights[id] ?? 1)
        var next = layout
        next.weights[id] = total * share
        for other in open where other != id {
            let weight = layout.weights[other] ?? 1
            next.weights[other] = total * (1 - share) * (othersTotal > 0 ? weight / othersTotal : 1 / Double(open.count - 1))
        }
        return next
    }

    private static func fmt(_ value: Double) -> String { String(format: "%.2f", value) }
}

// MARK: Store

extension ModuleLayoutStore {
    /// The snapshot `GET /layout` returns.
    func remoteSnapshot() -> [String: Any] {
        let kind = currentViewKey == nil ? "custom" : (savedViews.contains { $0.name == currentViewKey } ? "saved" : "built-in")
        return LayoutRemote.snapshot(layout, view: (currentViewKey, currentViewName, kind, isEdited),
                                     builtIn: ModulePreset.allCases.map(\.title), saved: savedViews.map(\.name))
    }
    /// A view's stored key from its key, its shown title or a saved name, any case.
    func viewKey(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let preset = ModulePreset.named(name) { return preset.rawValue }
        return savedViews.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.name
    }

    /// Applies a request from `POST /layout`. All or nothing: a refused request changes nothing.
    func applyRemote(_ body: Any) -> (status: Int, body: [String: Any]) {
        do {
            let plan = try LayoutRemote.plan(body, viewKey: viewKey(_:), canSave: { name in
                // Overwriting a saved view of the same name is allowed; built-in names are not.
                self.canName(name) || self.savedViews.contains { $0.name == name }
            })
            // Check the edits against the layout the view switch will produce, before switching.
            let base: ModuleLayout
            if plan.reset { base = .preset(.default) }
            else if let key = plan.view { base = viewLayout(key) ?? layout }
            else { base = layout }
            let offset = (plan.view != nil || plan.reset) ? 1 : 0
            let edited = try LayoutRemote.applying(plan.edits, to: base, offset: offset)
            if plan.reset { reset(cause: "orchestrator") }
            else if let key = plan.view { applyView(key, cause: "orchestrator") }
            if !plan.edits.isEmpty {
                // Re-run on the layout the switch actually produced (it may carry remembered widths).
                let next = (try? LayoutRemote.applying(plan.edits, to: layout, offset: offset)) ?? edited
                replaceLayout(next)
            }
            if let name = plan.saveAs { savePreset(name) }
            return (200, ["ok": true, "layout": remoteSnapshot()])
        } catch let failure as LayoutRemote.Failure {
            var body: [String: Any] = ["ok": false, "error": failure.message]
            if let action = failure.action { body["action"] = action }
            return (422, body)
        } catch {
            return (400, ["ok": false, "error": "Invalid request."])
        }
    }
}
