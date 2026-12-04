import Foundation

/// Presentation boundary only. Original evidence stays in logs and Orchestrator feeds.
enum UserFacingText {
    private static let forbidden = try! NSRegularExpression(pattern: #"(?i)(/Users/|/private/|/tmp/|/var/|~/|\.(md|jsonl?|swift)\b|pending tool|brief area|polling|spinning suspected|tokens?\b|(?:^|\s)/(?:[^\s/]+/)+)"#)
    // Canvas labels repeat between frames. Bound this presentation cache so sanitising
    // evidence never adds regular-expression work to every animation tick.
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>(); cache.countLimit = 512
        return cache
    }()
    static func line(_ evidence: String, fallback: String = "Ask Orchestrator for an update") -> String {
        guard evidence.count <= 140 else { return fallback }
        let key = evidence as NSString
        if let cached = cache.object(forKey: key) { return cached.length == 0 ? fallback : cached as String }
        let text = evidence.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let valid = !text.isEmpty && forbidden.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil
        cache.setObject((valid ? text : "") as NSString, forKey: key)
        return valid ? text : fallback
    }
    /// What is being worked on, in plain words, or nothing. Never code, markdown or a path.
    static func task(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let key = String(raw.prefix(2000)) as NSString
        if let cached = tasks.object(forKey: key) { return cached as String }
        var fenced = false, found = ""
        for line in String(raw.prefix(2000)).split(whereSeparator: \.isNewline).prefix(40) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("```") || text.hasPrefix("~~~") { fenced.toggle(); continue }
            guard !fenced, !matches(code, text), !matches(harness, text) else { continue }
            found = plain(text)
            if !found.isEmpty { break }
        }
        tasks.setObject(found as NSString, forKey: key)
        return found
    }
    private static let tasks: NSCache<NSString, NSString> = { let cache = NSCache<NSString, NSString>(); cache.countLimit = 512; return cache }()
    private static let code = try! NSRegularExpression(pattern: #"^(#!|//|/\*|\$ |<[/!?A-Za-z]|@\w+[ (]|[\[{(]|(public |private |static |final |@\w+ )*(func|let|var|struct|class|enum|import|def|const|function|return|export) +[\w{*"]+ *([(:={<;]|$|from )|\d+[ \t]*(→|\t))|[{};]$|=>|\w\(\w*\)|[!=]=|\w+\([^)]*:|^(git (add|branch|checkout|clone|commit|diff|fetch|log|merge|pull|push|rebase|stash|status|worktree)|(npm|npx|yarn|pnpm) (run|install|i|ci|test|exec))\b(?! (the|a|an|and|to|for)\b)|^[a-z][\w.\-]* (.* )?--?[A-Za-z][\w\-]*( |=|$)|^(if|for|while|guard|switch|else)\b.*\{|[{;] *(return|let|var|const)\b"#)
    /// Lines agents print for their own rules, not about the work.
    private static let harness = try! NSRegularExpression(pattern: #"^(\*\*)?(delegation triage|re-?triage|caveman mode)\b|^\[(intelligent-delegation|session title check|session gaps)|^<system-reminder"#, options: .caseInsensitive)
    private static let marks: [(NSRegularExpression, String)] = [
        (#"^([#>*+\-–•·|=_~\s]+|\d+[.)]\s+|\[[ xX]\]\s*)+"#, ""),   // headings, quotes, lists, rules
        (#"!?\[([^\]]*)\]\([^)]*\)"#, "$1"), (#"<?https?://[^\s>)]+>?"#, ""),
        (#"`([^`]*)`"#, "$1"), (#"\*{1,3}([^*]+)\*{1,3}"#, "$1"), (#"(?<!\w)_([^_]+)_(?!\w)"#, "$1"), (#"[`*]+"#, ""),
        (#"(?<![\w.])(~?/|\.{1,2}/)?(?:[\w.\-]+/)+[\w.\-]*\.?\w*|(?<![\w.])[\w\-]+\.(swift|md|jsonl?|py|sh|html?|css|jsx?|tsx?|ya?ml|txt|png|csv|log|plist)\b"#, "a file"),
        (#"(?<![\w.])~/[\w.\-]+|(?<![\w.])/(tmp|var|usr|etc|opt|bin|home|private|Users|Library|Applications|Volumes)\b[\w./\-]*"#, "a file"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool { pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    private static func plain(_ line: String) -> String {
        // A channel's name is where, not what.
        var text = line.replacingOccurrences(of: #"^#[A-Za-z][\w\-]*:?(\s+|$)"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?<=\s)#(?=[A-Za-z])"#, with: "", options: .regularExpression)
        for (pattern, value) in marks { text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: value) }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " #:"))
        return text.contains(where: \.isLetter) && text != "a file" ? text : ""
    }
    static func recovery(_ evidence: String) -> String { "Orchestrator is checking this session" }
    static func health(_ evidence: String) -> String { "The Mac is working harder than usual" }
}
