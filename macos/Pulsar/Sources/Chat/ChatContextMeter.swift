import Foundation

/// How full the conversation's context window is, read from the usage Claude Code reports.
/// The CLI shows the same figure in its status line and warns before it compacts.
enum ChatContextMeter {
    /// The share at which the meter turns to the warning colour.
    static let warnAt = 0.8

    /// Tokens the model read for one reply: fresh input plus cache writes and cache reads.
    /// Nil for a reply that reports nothing, such as a slash command's synthetic message.
    static func tokens(_ usage: Any?) -> Int? {
        guard let usage = usage as? [String: Any] else { return nil }
        func int(_ key: String) -> Int { (usage[key] as? NSNumber)?.intValue ?? 0 }
        let total = int("input_tokens") + int("cache_creation_input_tokens") + int("cache_read_input_tokens")
        return total > 0 ? total : nil
    }

    /// The context window from a result's `modelUsage`: the current model's entry when it is
    /// there, otherwise the largest window reported (a helper model can have a smaller one).
    static func window(_ modelUsage: Any?, model: String?) -> Int? {
        guard let entries = modelUsage as? [String: Any] else { return nil }
        func size(_ entry: Any?) -> Int? {
            guard let value = ((entry as? [String: Any])?["contextWindow"] as? NSNumber)?.intValue, value > 0 else { return nil }
            return value
        }
        if let model, let exact = size(entries[model]) { return exact }
        return entries.values.compactMap(size).max()
    }

    /// 950 -> "950", 42_300 -> "42k", 1_260_000 -> "1.3M".
    static func short(_ count: Int) -> String {
        if count >= 1_000_000 {
            let millions = Double(count) / 1_000_000
            return (millions >= 10 ? String(Int(millions.rounded())) : String(format: "%.1f", millions)) + "M"
        }
        if count >= 1_000 { return String(Int((Double(count) / 1_000).rounded())) + "k" }
        return String(count)
    }

    /// The share used, 0 to 1, when both figures are known.
    static func fraction(tokens: Int?, window: Int?) -> Double? {
        guard let tokens, let window, window > 0 else { return nil }
        return min(1, Double(tokens) / Double(window))
    }

    /// The meter's text: "Context 21% · 42k of 200k", or "Context 42k" before the window is known.
    static func line(tokens: Int?, window: Int?) -> String? {
        guard let tokens else { return nil }
        guard let window, let fraction = fraction(tokens: tokens, window: window) else { return "Context " + short(tokens) }
        let percent = max(1, Int((fraction * 100).rounded()))
        return "Context \(percent)% · \(short(tokens)) of \(short(window))"
    }

    /// What VoiceOver and the tooltip say.
    static func explanation(tokens: Int?, window: Int?) -> String {
        let used = line(tokens: tokens, window: window) ?? "Context not reported yet"
        return used + ". Claude Code compacts the conversation on its own near the limit; /compact does it now."
    }

    static func warns(tokens: Int?, window: Int?) -> Bool {
        (fraction(tokens: tokens, window: window) ?? 0) >= warnAt
    }
}
