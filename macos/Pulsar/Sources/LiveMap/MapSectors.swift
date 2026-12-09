import Foundation

/// Which mission each branch of the live map belongs to, so the map can give each mission its own
/// arc of the circle (Justin, 10 Dec 2026: "group by mission").
///
/// In order of trust:
/// 1. The row's own mission: `LiveSession.mission`, set from the launch record or the work log
///    (`LiveMapGraph.rows` copies it down to every agent under a tagged session).
/// 2. A mission whose title shares words with the branch's task: two or more significant words,
///    or every significant word of a one-word title.
/// 3. A mission a descendant of the branch carries, by the same two rules.
/// 4. Otherwise the task's first significant word ("Build renewal canvas" goes to "renewal").
///    Two or more branches must share it for it to name an arc; a lone one goes to "Other work".
enum MapSectors {
    static let otherKey = "other"
    static let otherTitle = "Other work"

    /// Words that say what is being done, not what it is about.
    private static let ignored: Set<String> = [
        "a", "an", "the", "and", "or", "of", "to", "for", "in", "on", "at", "by", "with", "from", "into", "via", "vs", "is", "it", "its",
        "this", "that", "these", "those", "then", "as", "be", "all", "any", "each", "every", "new", "old", "my", "our", "your",
        "build", "fix", "wait", "waiting", "check", "run", "list", "review", "write", "add", "make", "update", "find", "read",
        "test", "tests", "audit", "draft", "rebase", "merge", "land", "open", "close", "ship", "get", "set", "start", "finish",
        "plan", "pull", "push", "clean", "cleanup", "rename", "move", "show", "explore", "investigate", "verify", "create",
        "remove", "delete", "load", "port", "sync", "refresh", "rerun", "re-run", "do", "go", "try", "use", "see", "look",
        "agent", "agents", "helper", "helpers", "task", "work", "suite", "uni", "unit", "pr", "prs",
    ]

    /// Lower-case words worth matching on: three letters or more, not in the ignored list.
    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
            .filter { $0.count >= 3 && !ignored.contains($0) }
    }

    /// Only the small words: a mission title's own words all count ("Test cleanup").
    private static let small: Set<String> = ["a", "an", "the", "and", "or", "of", "to", "for", "in", "on", "at", "by", "with", "from", "into", "via", "vs"]
    static func titleWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
            .filter { $0.count >= 2 && !small.contains($0) }
    }

    /// The mission whose title best matches the text, if any matches well enough: two shared words,
    /// or the title's first word when that word is about something (not a verb such as "test").
    static func match(_ text: String, missions: [String: String]) -> String? {
        let mine = Set(titleWords(text))
        guard !mine.isEmpty else { return nil }
        var best: (id: String, score: Int)?
        for (id, title) in missions.sorted(by: { $0.key < $1.key }) {
            let ordered = titleWords(title), theirs = Set(ordered)
            guard let lead = ordered.first else { continue }
            let shared = mine.intersection(theirs).count
            let good = shared >= 2 || (shared == 1 && (theirs.count == 1 || (mine.contains(lead) && !ignored.contains(lead))))
            if good, shared > (best?.score ?? 0) { best = (id, shared) }
        }
        return best?.id
    }

    /// The text a branch is about: the agent's brief or the session's title.
    static func task(_ row: LiveSession) -> String {
        row.isAgent ? (row.taskBrief ?? row.title) : row.title
    }

    /// Sectors for the jobs as `StackedMapLayout.jobs` built them, in drawing order: anything that
    /// waits on the person first, then larger arcs before smaller, then by title.
    /// `missions` maps mission id to title; `urgent` holds row ids that wait on the person.
    static func make(_ jobs: [StackedMapLayout.Job], rows: [LiveSession], missions: [String: String],
                     urgent: Set<String> = []) -> [StackedMapLayout.Sector] {
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Top-level branches and everyone under each.
        var top: [(id: String, family: [String])] = []
        for job in jobs {
            func below(_ id: String) -> [String] { (job.nested[id] ?? []).flatMap { [$0] + below($0) } }
            if job.headless { top += job.agents.map { ($0, [$0] + below($0)) } }
            else { top.append((job.id, [job.id] + job.agents.flatMap { [$0] + below($0) })) }
        }
        func mission(_ id: String) -> String? {
            guard let row = byID[id] else { return nil }
            if let tagged = row.mission, missions[tagged] != nil { return tagged }
            return match(task(row), missions: missions)
        }
        var keyOf: [String: (key: String, title: String)] = [:]
        var loose: [String: [String]] = [:]
        var looseTitle: [String: String] = [:]
        for branch in top {
            if let found = mission(branch.id) ?? branch.family.dropFirst().lazy.compactMap(mission).first {
                keyOf[branch.id] = ("mission:" + found, missions[found] ?? found)
            } else if let word = byID[branch.id].flatMap({ words(task($0)).first }) {
                loose[word, default: []].append(branch.id); looseTitle[word] = word
            } else {
                keyOf[branch.id] = (otherKey, otherTitle)
            }
        }
        for (word, ids) in loose {
            for id in ids { keyOf[id] = ids.count >= 2 ? ("word:" + word, looseTitle[word] ?? word) : (otherKey, otherTitle) }
        }
        var order: [String] = [], members: [String: [String]] = [:], titles: [String: String] = [:]
        for branch in top {
            guard let entry = keyOf[branch.id] else { continue }
            if members[entry.key] == nil { order.append(entry.key) }
            members[entry.key, default: []].append(branch.id); titles[entry.key] = entry.title
        }
        let familyOf = Dictionary(top.map { ($0.id, $0.family) }, uniquingKeysWith: { first, _ in first })
        func waits(_ id: String) -> Bool { (familyOf[id] ?? [id]).contains { urgent.contains($0) } }
        var sectors = order.map { key -> StackedMapLayout.Sector in
            // Inside an arc, whoever waits on the person comes first; otherwise the jobs' own order.
            let ids = members[key] ?? []
            let sorted = ids.filter(waits) + ids.filter { !waits($0) }
            return StackedMapLayout.Sector(key: key, title: titles[key] ?? key, members: sorted, urgent: sorted.contains(where: waits))
        }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        sectors.sort { a, b in
            if a.urgent != b.urgent { return a.urgent }
            if (a.key == otherKey) != (b.key == otherKey) { return b.key == otherKey }
            if a.members.count != b.members.count { return a.members.count > b.members.count }
            return (rank[a.key] ?? 0) < (rank[b.key] ?? 0)
        }
        // One arc of everything says nothing: draw no label for it.
        if sectors.count == 1 && sectors[0].key == otherKey { sectors[0].title = "" }
        return sectors
    }
}

/// The small word beside a node that is not working: what it waits on, as a second channel to
/// the fade (10 Dec 2026: "faded reads as disabled"). Read from the presence reason the map
/// already shows, so the badge and the words never disagree.
enum MapWaitBadge: String, Equatable {
    case you = "needs you", ci = "CI", tests = "tests", build = "build", command = "command", agents = "agents", reply = "your turn", done = "done"

    static func of(_ row: LiveSession, waitingOnYou: Bool, working: Bool) -> MapWaitBadge? {
        if waitingOnYou || row.hasOpenQuestion { return .you }
        if working { return nil }
        let reason = (row.presenceReason ?? row.waitingOn ?? "").lowercased()
        if reason.hasPrefix("waiting on you") { return .you }
        if reason.contains("ci") && reason.hasPrefix("waiting on ci") { return .ci }
        if reason.hasPrefix("waiting on tests") { return .tests }
        if reason.hasPrefix("waiting on a build") { return .build }
        if reason.hasPrefix("waiting on a command") { return .command }
        if reason.hasPrefix("waiting for your next message") { return .reply }
        if reason.hasPrefix("finished") { return .done }
        if reason.hasPrefix("waiting on") { return .agents }
        return nil
    }
}
