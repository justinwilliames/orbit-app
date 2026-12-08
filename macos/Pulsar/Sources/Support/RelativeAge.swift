import Foundation

/// Elapsed ages share units and rounding across the map, sessions and inbox.
/// Keep hours through the first two days so a 38-hour wait remains precise.
enum RelativeAge {
    static func label(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        guard seconds.isFinite else { return "time unknown" }
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 172800 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86400))d ago"
    }
}
