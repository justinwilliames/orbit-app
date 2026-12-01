import Foundation

/// Remove whole emoji graphemes, including joined families, flags and variation selectors.
/// Interior punctuation and words are preserved; identities never depend on this display rule.
enum SessionTitle {
    static func plain(_ title: String) -> String {
        var value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var removed = false
        while let first = value.first {
            let emoji = first.unicodeScalars.contains {
                $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 127)
                    || $0.value == 0xFE0F || $0.value == 0x20E3
            }
            if emoji || (removed && (first.isWhitespace || "·:|-–—".contains(first))) {
                value.removeFirst(); removed = true
            } else { break }
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
