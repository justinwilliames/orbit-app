import Foundation

/// Keeps mission membership separate from the changing transcript status. Rebuild
/// dependencies on source/topology changes; normal appends reconcile only the
/// missions that own a changed session, using only their linked session rows.
struct MissionReconciler {
    private var source: MissionBoard?
    private var excluded = Set<String>()
    private var rows: [String: LiveSession] = [:]
    private var members: [String: [String]] = [:]
    private var dependents: [String: Set<String>] = [:]
    private var result = MissionBoard()
    private var lastNow = Date.distantPast
    private(set) var reconciledMissions = 0

    private func alias(_ id: String) -> String { id.hasPrefix("local_") ? String(id.dropFirst(6)) : id }
    private func topologyMatches(_ lhs: LiveSession, _ rhs: LiveSession) -> Bool {
        lhs.id == rhs.id && lhs.cliSessionId == rhs.cliSessionId && lhs.parentId == rhs.parentId
            && lhs.mission == rhs.mission && lhs.title == rhs.title && lhs.isExcluded == rhs.isExcluded
    }

    mutating func reconcile(_ nextSource: MissionBoard, live: LiveSessionsSnapshot,
                            excludedIDs: Set<String> = [], now: Date = Date()) -> MissionBoard {
        let nextRows = Dictionary(live.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sameSource = source.map {
            $0.missions == nextSource.missions && $0.settings == nextSource.settings
                && $0.source == nextSource.source && $0.error == nextSource.error && $0.updatedAt == nextSource.updatedAt
        } == true
        var changed = Set<String>()
        var structural = !sameSource || excluded != excludedIDs || rows.count != nextRows.count
        for (id, row) in nextRows {
            guard let old = rows[id] else { structural = true; continue }
            if !topologyMatches(old, row) { structural = true }
            // Liveness is time-dependent even when no new transcript bytes arrive.
            if old != row || old.isLive(at: lastNow) != row.isLive(at: now) { changed.insert(id) }
            if let mission = row.mission {
                if old.isLive(at: lastNow) != row.isLive(at: now) { structural = true }
                if old != row && !nextSource.missions.contains(where: { $0.id == mission || $0.history.contains { $0.id == mission } }) { structural = true }
            }
        }
        if structural {
            result = MissionEngine.reconcile(nextSource, live: live, excludedIDs: excludedIDs, now: now)
            reconciledMissions += result.missions.count
            members = [:]; dependents = [:]
            let seats = Set(excludedIDs.map(alias))
            // Include inactive linked rows too, so their later activation/account
            // updates invalidate the right mission without a source refresh.
            for mission in result.missions {
                let refs = Set(mission.sessionIDs.map(alias))
                let titles = Set(mission.history.compactMap(\.ownerTitle).map { MissionParser.clean($0).lowercased() })
                let asks = Set(mission.history.map(\.id)).union([mission.id])
                var direct = Set<String>()
                for row in nextRows.values {
                    let ids = [row.id, row.cliSessionId].compactMap { $0 }.map(alias)
                    let matches = ids.contains { refs.contains($0) }
                        || titles.contains(MissionParser.clean(row.title).lowercased())
                        || row.mission.map { asks.contains($0) } == true
                    if matches { direct.insert(row.id) }
                }
                var linked = direct
                for row in nextRows.values {
                    var parent = row.parentId, visited: Set<String> = [row.id]
                    while let id = parent, visited.insert(id).inserted, let owner = nextRows[id] {
                        if [row.id, row.cliSessionId].compactMap({ $0 }).map(alias).contains(where: seats.contains) { break }
                        if direct.contains(id) { linked.insert(row.id); break }
                        parent = owner.parentId
                    }
                }
                members[mission.id] = linked.sorted()
                for id in linked { dependents[id, default: []].insert(mission.id) }
            }
        } else {
            var affected = Set(changed.flatMap { dependents[$0] ?? [] })
            // Parked deadlines can pass without a session update.
            for mission in result.missions where mission.column == .prioritised {
                if now.timeIntervalSince(mission.latest.updatedAt) >= nextSource.settings.parkedDays * 86400 {
                    affected.insert(mission.id)
                }
            }
            if !affected.isEmpty {
                var replacements: [String: Mission] = [:]
                for mission in result.missions where affected.contains(mission.id) {
                    // Use the original history when available. The full reconciler
                    // remains authoritative for filtering, waiting and column rules.
                    let original = nextSource.missions.first { $0.id == mission.id } ?? mission
                    let input = MissionBoard(missions: [original], settings: nextSource.settings)
                    let linked = (members[mission.id] ?? []).compactMap { nextRows[$0] }
                    let updated = MissionEngine.reconcile(input, live: LiveSessionsSnapshot(sessions: linked),
                        excludedIDs: excludedIDs, now: now)
                    if let value = updated.missions.first(where: { $0.id == mission.id }) { replacements[mission.id] = value }
                    reconciledMissions += 1
                }
                var needsSort = false
                result.missions = result.missions.compactMap { old in
                    guard affected.contains(old.id) else { return old }
                    guard let next = replacements[old.id] else { needsSort = true; return nil }
                    if next.column != old.column { needsSort = true }
                    return next
                }
                if needsSort { result.missions.sort(by: MissionEngine.ordered) }
            }
            result.now = now
        }
        source = nextSource; excluded = excludedIDs; rows = nextRows; lastNow = now
        return result
    }
}
