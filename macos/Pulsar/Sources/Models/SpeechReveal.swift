import Foundation

/// Word start offsets, estimated from the measured clip duration when alignment
/// data is unavailable. A word owns time proportional to its character count.
enum SpeechReveal {
    static func offsets(words: [String], duration: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return words.map { _ in 0 } }
        let weights = words.map { Double(max(1, $0.count)) }
        let total = weights.reduce(0, +)
        var consumed = 0.0
        return weights.map { weight in
            defer { consumed += weight }
            return duration * consumed / total
        }
    }

    /// Keep original punctuation and whitespace, including newlines.
    static func wordEnds(in text: String) -> [String.Index] {
        var ends: [String.Index] = []
        var inWord = false
        for index in text.indices {
            if text[index].isWhitespace {
                if inWord { ends.append(index) }
                inWord = false
            } else {
                inWord = true
            }
        }
        if inWord { ends.append(text.endIndex) }
        return ends
    }
}
