import Foundation

/// Remove whole emoji graphemes, including joined families, flags and variation selectors.
/// Interior punctuation and words are preserved; identities never depend on this display rule.
enum SessionTitle {
    /// The seat's old session title. Seats made before 8 Dec 2026 keep it in Claude; Pulsar shows them as "Pulsar".
    static let legacySeatTitle = "Orchestrator"
    static let seatTitle = "Pulsar"
    static func plain(_ title: String) -> String {
        let value = stripped(title)
        return value == legacySeatTitle ? seatTitle : value
    }
    private static func stripped(_ title: String) -> String {
        // ASCII has no emoji graphemes. Most transcript and desktop titles take this path.
        if title.utf8.allSatisfy({ $0 < 128 }) { return title.trimmingCharacters(in: .whitespacesAndNewlines) }
        var value = title.filter { character in
            !character.unicodeScalars.contains {
                $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127)
                    || $0.value == 0xFE0F || $0.value == 0x20E3
            }
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.first?.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127) }) == true {
            while let first = value.first, first.isWhitespace || "·:|-–—".contains(first) { value.removeFirst() }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static let identifier = try! NSRegularExpression(pattern: #"^(?:local_)?(?:[0-9a-fA-F]{8,}|[0-9a-fA-F]{8}-[0-9a-fA-F-]{27,})$"#)
    static func isMeaningful(_ title: String) -> Bool {
        let value = plain(title)
        guard !value.isEmpty, !["cli session", "claude", "untitled", "session"].contains(value.lowercased()) else { return false }
        return identifier.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
    }
    static func promptSummary(_ prompt: String) -> String {
        var words: [String] = []
        for word in plain(prompt).split(whereSeparator: \.isWhitespace).prefix(6) {
            let next = words + [String(word)]
            guard next.joined(separator: " ").count <= 80 else { break }
            words = next
        }
        let summary = words.joined(separator: " ")
        return isMeaningful(summary) ? summary : "Work in progress"
    }
    static func display(_ title: String, prompt: String = "") -> String {
        isMeaningful(title) ? plain(title) : promptSummary(prompt)
    }
}
