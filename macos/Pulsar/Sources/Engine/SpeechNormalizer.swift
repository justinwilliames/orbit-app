import Foundation
import Misaki

/// Pure text conversion. All IO lives in PronunciationLexicon; callers can supply
/// an in-memory lexicon and either accent without loading a model or Metal.
struct SpeechNormalizer {
    struct Entry: Codable, Equatable {
        let word: String
        let replacement: String
        var caseSensitive: Bool = false
        init(word: String, replacement: String, caseSensitive: Bool = false) {
            self.word = word; self.replacement = replacement; self.caseSensitive = caseSensitive
        }
        enum CodingKeys: String, CodingKey { case word, replacement, caseSensitive }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            word = try c.decode(String.self, forKey: .word)
            replacement = try c.decode(String.self, forKey: .replacement)
            caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
        }
    }
    let entries: [Entry]
    let g2p: G2P

    static func language(for voice: String) -> String { voice.hasPrefix("b") ? "en-gb" : "en-us" }

    /// The vendored lexicon is dictionary-only. Check its public lookup first,
    /// then the actual text path (which also knows inflections and punctuation).
    func wouldDrop(_ word: String) -> Bool {
        if g2p.lexicon.isKnown(word, tag: nil) { return false }
        let result = g2p(word)
        return result.phonemes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            result.tokens.contains { $0.text.contains(where: \.isLetter) && ($0.phonemes ?? "").isEmpty }
    }

    private static let letterPhones = ["A", "bi", "si", "di", "i", "ɛf", "ʤi", "Aʧ", "I", "ʤA", "kA", "ɛl", "ɛm", "ɛn", "O", "pi", "kju", "ɑɹ", "ɛs", "ti", "ju", "vi", "dʌbəlju", "ɛks", "wI", "zi"]
    func spell(_ word: String) -> String {
        let latin = (word.applyingTransform(.toLatin, reverse: false) ?? word)
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
        let spelled = latin.lowercased().compactMap { char -> String? in
            guard let scalar = char.asciiValue, scalar >= 97, scalar <= 122 else { return nil }
            var phones = Self.letterPhones[Int(scalar - 97)]
            if g2p.british && char == "z" { phones = "zɛd" }
            if g2p.british && char == "r" { phones = "ɑ" }
            return "[\(char)](/\(phones)/)"
        }.joined(separator: " ")
        return spelled.isEmpty ? "unknown word" : spelled
    }
    private func safe(_ text: String, spelledLetters: Bool = false) -> String {
        let pattern = #"\[[^\]]+\]\(/[^)]+/\)|\p{L}+(?:['’]\p{L}+)?|[^\p{L}]+"#
        return matches(pattern, text).map { part in
            if part.hasPrefix("[") { return part }
            guard part.contains(where: \.isLetter) else { return part }
            if spelledLetters && part.count == 1 && part.allSatisfy(\.isUppercase) { return spell(part) }
            if !wouldDrop(part) { return part }
            let lower = part.lowercased()
            return !wouldDrop(lower) ? lower : spell(lower)
        }.joined()
    }
    private func number(_ token: String, ordinal: Bool = false) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = ordinal ? .ordinal : .spellOut
        // Foundation's ordinal style emits 1st; spellOut + an ordinal suffix rule
        // below keeps the output words usable by dictionary-only G2P.
        let value = token.replacingOccurrences(of: ",", with: "")
        guard let n = Double(value) else { return spell(token) }
        if ordinal {
            formatter.numberStyle = .spellOut
            let cardinal = formatter.string(from: NSNumber(value: n)) ?? value
            let special = ["one":"first", "two":"second", "three":"third", "five":"fifth", "eight":"eighth", "nine":"ninth", "twelve":"twelfth"]
            let parts = cardinal.replacingOccurrences(of: "-", with: " ").split(separator: " ").map(String.init)
            guard let last = parts.last else { return cardinal }
            let tail = special[last] ?? (last.hasSuffix("y") ? String(last.dropLast()) + "ieth" : last + "th")
            return (parts.dropLast() + [tail]).joined(separator: " ")
        }
        return formatter.string(from: NSNumber(value: n)) ?? value
    }
    func normalize(_ text: String) -> String {
        let pattern = #"\[[^\]]+\]\(/[^)]+/\)|\b(?i:commit)\s+[0-9a-fA-F]{7,}\b|\b[0-9a-fA-F]{7,}\b|\b[vV]\d+(?:\.\d+)+|\b\d{1,2}:\d{2}(?:\s?[aApP][mM])?|\b\d+(?:st|nd|rd|th)\b|\b\d+(?:,\d{3})*(?:\.\d+)?%?|\p{L}+(?:['’]\p{L}+)?|[&/→]|."#
        return matches(pattern, text).map { token -> String in
            if token.hasPrefix("[") { return token }
            if token.range(of: #"(?i)^commit\s+[0-9a-f]{7,}$"#, options: .regularExpression) != nil { return "a commit" }
            if token.range(of: #"^[0-9a-fA-F]{7,}$"#, options: .regularExpression) != nil { return "a commit" }
            if token.range(of: #"^[vV]\d"#, options: .regularExpression) != nil {
                return safe("version " + token.dropFirst().split(separator: ".").map { number(String($0)) }.joined(separator: " point "))
            }
            if token.first?.isNumber == true {
                if token.contains(":") {
                    let lower = token.lowercased().replacingOccurrences(of: " ", with: "")
                    let suffix = lower.hasSuffix("pm") ? " p m" : lower.hasSuffix("am") ? " a m" : ""
                    let parts = lower.replacingOccurrences(of: "am", with: "").replacingOccurrences(of: "pm", with: "").split(separator: ":")
                    let minute = String(parts[1])
                    let spoken = number(String(parts[0])) + " " + (minute == "00" ? "o clock" : (minute.hasPrefix("0") ? "oh " : "") + number(minute))
                    return safe(spoken) + (suffix.isEmpty ? "" : " " + spell(suffix))
                }
                let ordinal = token.range(of: #"(st|nd|rd|th)$"#, options: .regularExpression) != nil
                let digits = ordinal ? String(token.dropLast(2)) : token.replacingOccurrences(of: "%", with: "")
                return safe(number(digits, ordinal: ordinal) + (token.hasSuffix("%") ? " percent" : ""))
            }
            if token == "&" { return " and " }
            if token == "/" { return " slash " }
            if token == "→" { return " to " }
            guard token.contains(where: \.isLetter) else { return token }
            let possessive = token.hasSuffix("'s") || token.hasSuffix("’s")
            let word = possessive ? String(token.dropLast(2)) : token
            let entry = entries.first { $0.caseSensitive ? $0.word == word : $0.word.caseInsensitiveCompare(word) == .orderedSame }
            let spoken: String
            if let entry { spoken = safe(entry.replacement, spelledLetters: true) }
            else if (2...5).contains(word.count) && word.allSatisfy(\.isUppercase) { spoken = spell(word) }
            else { spoken = safe(word) }
            return spoken + (possessive ? " [s](/z/)" : "")
        }.joined()
    }
    private func matches(_ pattern: String, _ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }
}

enum PronunciationLexicon {
    static var bundledURL: URL { PulsarResources.url(forResource: "pronunciations.default", withExtension: "json")! }
    static func load(at url: URL = PulsarConfig.shared.storageRoot.appendingPathComponent("pronunciations.json")) throws -> [SpeechNormalizer.Entry] {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contentsOf: bundledURL).write(to: url, options: .withoutOverwriting)
        }
        return try JSONDecoder().decode([SpeechNormalizer.Entry].self, from: Data(contentsOf: url))
    }
}

/// Two cached text processors, independent of the single MLX model. Access is
/// serialized by KokoroVoiceClient's synthesis queue.
enum SpeechG2P {
    private static let american = Result { try G2P(british: false, unk: "") }
    private static let british = Result { try G2P(british: true, unk: "") }
    static func processor(for voice: String) throws -> G2P {
        try (voice.hasPrefix("b") ? british : american).get()
    }
}
