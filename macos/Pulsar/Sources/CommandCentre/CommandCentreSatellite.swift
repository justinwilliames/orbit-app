import Foundation

struct CommandCentreSatellite: Identifiable {
    let source: SessionSource
    let parentID: String
    let sessionIDs: Set<String>
    let overflow: Int
    let point: CGPoint
    let route: CommandCentreGeometry.Route
    let hasDrones: Bool
    let titles: [String]
    var id: String { source.id }
    var title: String { overflow > 0 ? plural(overflow, "more sub-session") + ": " + titles.joined(separator: ", ") : source.label }
    var frame: CGRect { CGRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40) }
    var occupiedFrame: CGRect { frame.insetBy(dx: hasDrones ? -15 : -4, dy: hasDrones ? -15 : -4) }

    func position(at time: TimeInterval, reduceMotion: Bool) -> CGPoint {
        guard !reduceMotion else { return point }
        let phase = time * 0.6 + Double(point.x)
        return CGPoint(x: point.x + cos(phase) * 2, y: point.y + sin(phase) * 2)
    }

    private struct Slot {
        let point: CGPoint
        let route: CommandCentreGeometry.Route
        let frame: CGRect
    }
    private struct Task {
        let parent: String
        let group: [SessionSource]
        let overflow: Int
        let hasDrones: Bool
        let slots: [Slot]
    }

    /// A segment/rectangle test also protects the space between sampled points.
    private static func crosses(_ route: CommandCentreGeometry.Route, _ box: CGRect) -> Bool {
        var low: CGFloat = 0, high: CGFloat = 1
        for (origin, delta, minValue, maxValue) in [
            (route.from.x, route.to.x - route.from.x, box.minX, box.maxX),
            (route.from.y, route.to.y - route.from.y, box.minY, box.maxY)
        ] {
            if abs(delta) < 0.0001 {
                if origin < minValue || origin > maxValue { return false }
            } else {
                let a = (minValue - origin) / delta, b = (maxValue - origin) / delta
                low = max(low, min(a, b)); high = min(high, max(a, b))
                if low > high { return false }
            }
        }
        return true
    }

    /// Plan all slots together so an easy parent cannot consume the only slots
    /// available to its neighbour. This work stays outside the animation clock.
    static func layout(targets: [SessionSource], children: [String: [SessionSource]], cards: [CGRect],
                       routes: [CommandCentreGeometry.Route], pathPoints: [CGPoint], keepOuts: [CGRect], bounds: CGRect,
                       droneSessions: Set<String>) -> [Self] {
        let routeSamples = pathPoints + routes.flatMap { route in (0...160).map { route.point(Double($0) / 160) } }
        let droneStrips = cards.map { CGRect(x: $0.midX - 62, y: $0.minY - 32, width: 124, height: 28) }
        var tasks: [Task] = []
        for (index, target) in targets.prefix(cards.count).enumerated() {
            let children = children[target.id] ?? []
            var groups: [[SessionSource]] = children.prefix(4).map { [$0] }
            if children.count > 4 { groups.append(Array(children.dropFirst(4))) }
            var cached: [Bool: [Slot]] = [:]
            for (groupIndex, group) in groups.enumerated() {
                let hasDrones = group.contains { droneSessions.contains($0.id) }
                if cached[hasDrones] == nil {
                    let card = cards[index]
                    let radius: CGFloat = hasDrones ? 35 : 24
                    var slots: [Slot] = []
                    for gap: CGFloat in [24, 36, 48, 64, 80, 104, 128, 152] {
                        for step in 0..<144 {
                            let angle: CGFloat = atan2(card.midY - bounds.midY, card.midX - bounds.midX) + CGFloat(step) * .pi / 72
                            let dx = cos(angle), dy = sin(angle)
                            let edge = min(abs(dx) < 0.001 ? .infinity : card.width / 2 / abs(dx),
                                           abs(dy) < 0.001 ? .infinity : card.height / 2 / abs(dy))
                            let point = CGPoint(x: card.midX + dx * (edge + gap), y: card.midY + dy * (edge + gap))
                            let frame = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
                            guard bounds.contains(frame), !(cards + droneStrips + keepOuts).contains(where: { $0.intersects(frame) }),
                                  !routeSamples.contains(where: { frame.contains($0) }) else { continue }
                            let start = CGPoint(x: min(card.maxX, max(card.minX, point.x)), y: min(card.maxY, max(card.minY, point.y)))
                            let route = CommandCentreGeometry.Route(from: start, to: point)
                            let obstacles = cards.enumerated().filter { $0.offset != index }.map { $0.element.insetBy(dx: -3, dy: -3) } + keepOuts.filter { !$0.intersects(card) }
                            guard !obstacles.contains(where: { crosses(route, $0) }) else { continue }
                            slots.append(Slot(point: point, route: route, frame: frame))
                        }
                    }
                    cached[hasDrones] = slots
                }
                tasks.append(Task(parent: target.id, group: group, overflow: groupIndex == 4 ? group.count : 0,
                                  hasDrones: hasDrones, slots: cached[hasDrones] ?? []))
            }
        }
        var placed: [(task: Int, slot: Int)] = [], best: [(task: Int, slot: Int)] = []
        var visits = 0
        func compatible(_ slot: Slot) -> Bool {
            !placed.contains { entry in
                let other = tasks[entry.task].slots[entry.slot]
                return slot.frame.intersects(other.frame.insetBy(dx: -4, dy: -4))
                    || crosses(slot.route, other.frame) || crosses(other.route, slot.frame)
            }
        }
        func solve(_ remaining: [Int]) -> Bool {
            if placed.count > best.count { best = placed }
            if remaining.isEmpty { return true }
            visits += 1
            guard visits <= 4_000 else { return false }
            // Choose the parent with the least remaining room first. Equivalent
            // sibling slots use an increasing index to avoid duplicate searches.
            var chosen = remaining[0], choices: [Int] = [], score = Double.infinity
            var seen = Set<String>()
            for taskIndex in remaining {
                let task = tasks[taskIndex]
                let key = task.parent + (task.hasDrones ? ":drones" : ":dot")
                guard seen.insert(key).inserted else { continue }
                let previous = placed.filter { tasks[$0.task].parent == task.parent && tasks[$0.task].hasDrones == task.hasDrones }.map(\.slot).max() ?? -1
                let available = task.slots.indices.filter { $0 > previous && compatible(task.slots[$0]) }
                let needed = remaining.filter { tasks[$0].parent == task.parent && tasks[$0].hasDrones == task.hasDrones }.count
                guard available.count >= needed else { return false }
                let candidateScore = Double(available.count) / Double(needed)
                if candidateScore < score { chosen = taskIndex; choices = available; score = candidateScore }
            }
            let rest = remaining.filter { $0 != chosen }
            for slot in choices {
                placed.append((chosen, slot))
                if solve(rest) { return true }
                placed.removeLast()
                if visits > 4_000 { break }
            }
            return false
        }
        _ = solve(Array(tasks.indices))
        return best.map { entry in
            let task = tasks[entry.task], slot = task.slots[entry.slot]
            return Self(source: task.group[0], parentID: task.parent, sessionIDs: Set(task.group.map(\.id)),
                        overflow: task.overflow, point: slot.point, route: slot.route, hasDrones: task.hasDrones,
                        titles: task.group.map(\.label))
        }.sorted { $0.id < $1.id }
    }
}
