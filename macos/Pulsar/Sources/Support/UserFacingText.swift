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
    static func recovery(_ evidence: String) -> String { "Orchestrator is checking this session" }
    static func health(_ evidence: String) -> String { "The Mac is working harder than usual" }
}

