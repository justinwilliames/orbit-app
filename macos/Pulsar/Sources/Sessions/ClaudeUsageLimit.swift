import Foundation

/// Detection only. Recovery belongs to the reset scheduler, never account selection.
enum ClaudeUsageLimit {
    static func isLimit(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["rate_limit_error", "rate_limit_exceeded", "usage limit", "rate limit reached",
                "you've hit your limit", "you have hit your limit"].contains { lower.contains($0) }
    }
    static func isLimit(_ object: [String: Any]) -> Bool {
        if object["type"] as? String == "rate_limit_event" {
            return (object["rate_limit_info"] as? [String: Any])?["status"] as? String == "rejected"
        }
        if let error = object["error"] as? String, error == "rate_limit" || isLimit(error) { return true }
        if let error = object["error"] as? [String: Any], isLimit(error["type"] as? String ?? "") { return true }
        guard object["is_error"] as? Bool == true || object["type"] as? String == "error" else { return false }
        let bytes = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return isLimit(String(decoding: bytes, as: UTF8.self))
    }
}
