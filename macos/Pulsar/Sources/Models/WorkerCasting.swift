import Foundation

/// Which of the nine workers an agent is. Pulsar is the Orchestrator's seat and is never an answer.
/// A pure function of what is known about the agent: no ids, no hashes, no order of arrival.
/// Rules, first that decides wins:
/// 1. The person its brief names.
/// 2. The role whose work the description is, then the prompt and agent type with it.
/// 3. The same, with the first tools it used.
/// 4. The fixed order in `generalists`, among whoever scored best.
enum WorkerCasting {
    struct Evidence: Hashable, Sendable {
        var description: String?
        var prompt: String?
        var type: String?
        var tools = Set<String>()
    }
    struct Choice: Equatable, Sendable { var category: String; var clear: Bool }

    /// Broadest remit first. Every worker is in it once.
    static let generalists = ["atlas", "nova", "voyager", "sentinel", "echo", "vector", "nebula", "iris", "meridian"]
    static let promptLimit = 4000, toolLimit = 8

    /// The work each role does: how it starts (verbs), then what it leaves behind. Word beginnings;
    /// `=` means the whole word. Nouns that name a place or a project are left out on purpose.
    private static let verbs: [String: [String]] = [
        "voyager": ["pull", "fetch", "scan", "research", "crawl", "scrape", "inventor", "=find", "locat", "search", "extract", "=read", "survey", "explor", "investigat", "analys", "analyz", "sweep", "gather", "collect", "=count", "measur", "classif"],
        "sentinel": ["verif", "review", "audit", "test", "=check", "checks", "checking", "checker", "=qa", "confirm", "validat", "prove", "proof", "inspect", "critiqu", "adjudicat", "triag", "lint"],
        "nova": ["build", "fix", "implement", "port", "refactor", "wire", "=make", "=add", "remov", "patch", "compil", "=code", "debug", "replac", "show", "creat"],
        "nebula": ["design", "redesign", "restyl", "reskin", "illustrat", "draw", "generat", "animat"],
        "echo": ["writ", "rewrit", "draft", "document", "proofread", "summar", "reword"],
        "iris": ["nurtur", "segment", "retain", "onboard", "welcom", "launch"],
        "atlas": ["sync", "resync", "archiv", "merg", "mirror", "deploy", "upload", "=push", "install", "migrat", "backup", "rebas", "publish", "clean", "provision", "restart", "vendor"],
        "vector": ["scop", "prioriti", "rescor", "=score", "=rank", "=plan", "estimat"],
        "meridian": ["licens", "licenc", "comply"],
    ]
    private static let work: [String: [String]] = [
        "voyager": ["=data", "stats", "figure", "metric", "analytic", "dataset", "=sql", "query", "baseline", "cohort"],
        "sentinel": ["security", "vulnerab", "regress", "=risk", "=bug", "bugs", "fairness"],
        "nova": ["code", "swift", "linter", "parser", "validator", "=api", "function", "=tool", "toggle", "=tab", "button", "tooltip", "compiler", "=lane", "cut-off", "feature", "endpoint", "backend", "pull request"],
        "nebula": ["image", "visual", "icon", "logo", "layout", "=look", "design", "illustration", "artwork", "poster", "colour", "palette", "typograph", "mockup", "=ui", "=ux"],
        "echo": ["copy", "=doc", "docs", "changelog", "release notes", "readme", "prose", "=blog", "wording", "guide", "headline"],
        "iris": ["nurtur", "lifecycle", "email", "=sms", "canvas", "braze", "hubspot", "retention", "onboarding", "welcome", "journey", "growth", "=seo", "=crm", "winback", "win-back", "activation", "segment", "newsletter", "campaign", "subscriber", "deliverab"],
        "atlas": ["infra", "=ci", "pipeline", "server", "runner", "=repo", "release branch", "=disk", "backup", "=sessions", "config", "environment"],
        "vector": ["roadmap", "requirement", "=prd", "=spec", "=scope", "priorit", "backlog", "=rice", "tradeoff", "trade-off"],
        "meridian": ["legal", "=law", "privacy", "consent", "licence", "license", "complian", "=terms", "gdpr", "regulat", "trademark", "copyright", "indemnif"],
    ]
    /// What is looked at decides who looks: a design review is design work.
    private static let lenses: [(String, String)] = [
        ("design", "nebula"), ("visual", "nebula"), ("ui", "nebula"), ("ux", "nebula"), ("copy", "echo"), ("docs", "echo"), ("legal", "meridian"), ("privacy", "meridian"),
        ("compliance", "meridian"), ("lifecycle", "iris"), ("growth", "iris"), ("scope", "vector"), ("data", "voyager"), ("analytics", "voyager"), ("infra", "atlas"),
    ]
    /// "Email copy" is writing and lifecycle work at once: the verb decides. A writing verb already
    /// scores for Echo; build or audit next to a lifecycle channel is Iris's.
    private static let channels = ["email", "=sms", "canvas", "braze", "hubspot", "segment", "journey", "nurtur"]
    private static let channelVerbs = ["build", "audit"]
    /// Agent types that say nothing about the work. They score for nobody.
    static let genericTypes: Set<String> = ["general-purpose", "general", "generalist", "claude", "plan", "task"]
    private static let toolWork: [(String, String)] = [
        ("Edit", "nova"), ("MultiEdit", "nova"), ("NotebookEdit", "nova"), ("WebSearch", "voyager"), ("WebFetch", "voyager"), ("Grep", "voyager"), ("Glob", "voyager"),
    ]

    static func choose(_ evidence: Evidence) -> Choice {
        if let named = named(in: evidence) { return Choice(category: named, clear: true) }
        var scores = score(evidence.description ?? "")
        if let best = winner(scores) { return Choice(category: best, clear: true) }
        add(typeScore(evidence.type), to: &scores)
        add(score(opening(evidence.prompt ?? "")), to: &scores)
        if let best = winner(scores) { return Choice(category: best, clear: true) }
        for (tool, role) in toolWork where evidence.tools.contains(tool) { scores[role, default: 0] += 2 }
        if let best = winner(scores) { return Choice(category: best, clear: true) }
        return Choice(category: fallback(scores), clear: false)
    }

    /// No clear winner and no name in the brief: the first worker in `generalists` among whoever
    /// scored best. With no evidence at all that is Atlas, and `clear` is false so callers know it is a guess.
    static func fallback(_ scores: [String: Int]) -> String {
        let most = scores.values.max() ?? 0
        return generalists.first { scores[$0] ?? 0 == most } ?? generalists[0]
    }

    /// The worker a brief names ("You are Iris", "--agent iris", or a capitalised name), if any.
    static func namedDrone(in text: String) -> String? { named(in: Evidence(description: text)) }

    /// For a row nothing more is known about. Drawing asks often, so answers are kept.
    static func category(of text: String) -> String {
        if let hit = answers.object(forKey: text as NSString) { return hit as String }
        let value = choose(Evidence(description: text)).category
        answers.setObject(value as NSString, forKey: text as NSString)
        return value
    }
    private static let answers: NSCache<NSString, NSString> = { let cache = NSCache<NSString, NSString>(); cache.countLimit = 512; return cache }()

    private static let names = DroneRegistry.drones.filter { $0.category != "pulsar" }.reduce(into: [String: String]()) {
        $0[$1.category] = $1.category; $0[$1.personaName.lowercased()] = $1.category
    }
    private static let brief: NSRegularExpression = {
        let any = names.keys.sorted().map(NSRegularExpression.escapedPattern).joined(separator: "|")
        return try! NSRegularExpression(pattern: #"(?i)(?:\byou are (?:the )?|--agent[ =])(\#(any))\b"#)
    }()
    private static let label: NSRegularExpression = {
        let any = names.keys.sorted().map { NSRegularExpression.escapedPattern(for: $0.capitalized) }.joined(separator: "|")
        return try! NSRegularExpression(pattern: #"\b(\#(any))\b"#)
    }()
    private static func named(in evidence: Evidence) -> String? {
        for (pattern, text) in [(brief, evidence.description), (brief, evidence.prompt), (label, evidence.description)] {
            guard let text = text.map({ String($0.prefix(promptLimit)) }),
                  let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range(at: 1), in: text) else { continue }
            if let name = names[text[range].lowercased()] { return name }
        }
        return nil
    }
    /// The task itself, past any preamble.
    private static func opening(_ prompt: String) -> String {
        let text = prompt.prefix(promptLimit)
        let start = text.range(of: "TASK")?.upperBound ?? text.startIndex
        return String(text[start...].prefix(400))
    }
    private static func typeScore(_ type: String?) -> [String: Int] {
        guard let type = type?.lowercased(), !type.isEmpty, !genericTypes.contains(type) else { return [:] }
        let parts = Set(type.split(whereSeparator: { !$0.isLetter }).map(String.init) + [type])
        return DroneRegistry.drones.reduce(into: [:]) { if $1.category != "pulsar", !parts.isDisjoint(with: $1.agentTypes) { $0[$1.category] = 4 } }
    }
    private static func add(_ more: [String: Int], to scores: inout [String: Int]) { for (role, points) in more { scores[role, default: 0] += points } }
    private static func winner(_ scores: [String: Int]) -> String? {
        let ranked = scores.values.sorted(by: >)
        guard let most = ranked.first, most >= 2, most - (ranked.dropFirst().first ?? 0) >= 1 else { return nil }
        return scores.first { $0.value == most }?.key
    }
    private static func score(_ text: String) -> [String: Int] {
        let lower = text.lowercased()
        let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty else { return [:] }
        func matches(_ word: String, _ cue: String) -> Bool { cue.hasPrefix("=") ? word == cue.dropFirst() : word.hasPrefix(cue) }
        var scores: [String: Int] = [:], opened = false
        for (index, word) in words.enumerated() {
            for role in generalists where verbs[role]!.contains(where: { matches(word, $0) }) {
                // The verb it opens with says most about the work.
                scores[role, default: 0] += index == 0 ? 4 : index < 3 && !opened ? 3 : 2
                if index == 0 { opened = true }
            }
            for role in generalists where work[role]!.contains(where: { cue in !cue.contains(" ") && !cue.contains("-") && matches(word, cue) }) { scores[role, default: 0] += 2 }
        }
        if words.contains(where: { word in channels.contains { matches(word, $0) } }),
           words.contains(where: { word in channelVerbs.contains { matches(word, $0) } }),
           !words.contains(where: { word in verbs["echo"]!.contains { matches(word, $0) } }) { scores["iris", default: 0] += 4 }
        for role in generalists { for cue in work[role]! where (cue.contains(" ") || cue.contains("-")) && lower.contains(cue) { scores[role, default: 0] += 2 } }
        for (lens, role) in lenses {
            for (i, word) in words.enumerated() where word == lens && i + 1 < words.count && ["review", "check", "sign", "pass", "audit"].contains(words[i + 1]) { scores[role, default: 0] += 4 }
        }
        return scores
    }
}
