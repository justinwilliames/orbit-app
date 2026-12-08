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
            if !wouldDrop(lower) { return lower }
            return pronounce(part) ?? spell(lower)
        }.joined()
    }

    /// Common initialisms that are always read letter by letter. Other all-caps
    /// words ("IT", "NOT") are spoken when their lowercase form is in the dictionary.
    static let acronyms: Set<String> = [
        "AI", "API", "AWS", "B2B", "B2C", "CI", "CLI", "CPU", "CRM", "CSS", "CSV", "CTA", "DB", "DM", "DMG",
        "DNS", "EDM", "ESP", "ETA", "EU", "FAQ", "GA", "GCP", "GPU", "HTML", "HTTP", "HTTPS", "ID", "IDE",
        "IOS", "IP", "JS", "JSON", "JWT", "KPI", "LLM", "MCP", "MFA", "OKR", "OS", "OTP", "PDF", "PHI", "PII",
        "PNG", "PR", "PRD", "QA", "RAM", "SDK", "SEO", "SLA", "SMS", "SQL", "SRE", "SSE", "SSH", "SSO", "SVG",
        "TS", "TTS", "UI", "URL", "USB", "UTM", "UUID", "UX", "VPN", "XML",
    ]

    /// An all-caps 2-5 letter word is an initialism to spell, or emphasis on a
    /// real word ("DONE", "LIVE", "NOT") to speak.
    func isSpelledAcronym(_ word: String) -> Bool {
        if Self.acronyms.contains(word) { return true }
        if !word.lowercased().contains(where: { "aeiouy".contains($0) }) { return true }
        return wouldDrop(word.lowercased())
    }

    /// Phonemes for a word the dictionary does not hold, built from known parts:
    /// camelCase pieces, inflections of a known stem, a known prefix, a compound
    /// of two known words, then a small letter-to-sound pass. Returns Kokoro
    /// markup, or nil when the word should be spelled (no vowels, too short).
    func pronounce(_ word: String) -> String? {
        let pieces = camelPieces(word)
        if pieces.count > 1 {
            return pieces.map { piece -> String in
                let lower = piece.lowercased()
                if piece.count > 1 && piece.allSatisfy(\.isUppercase) && isSpelledAcronym(piece) { return spell(piece) }
                if !wouldDrop(lower) { return lower }
                return pronounce(lower) ?? spell(lower)
            }.joined(separator: " ")
        }
        let lower = word.lowercased()
        guard lower.allSatisfy({ ("a"..."z").contains($0) }), let phones = phonemes(lower, depth: 2) else { return nil }
        return "[\(lower)](/\(phones)/)"
    }

    private func camelPieces(_ word: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"\p{Lu}+(?=\p{Lu}\p{Ll})|\p{Lu}?\p{Ll}+|\p{Lu}+|\p{L}+"#)
        return regex.matches(in: word, range: NSRange(word.startIndex..., in: word)).compactMap {
            Range($0.range, in: word).map { String(word[$0]) }
        }
    }

    private func known(_ word: String) -> String? {
        guard word.count > 1, !wouldDrop(word) else { return nil }
        let phones = g2p(word).phonemes.trimmingCharacters(in: .whitespacesAndNewlines)
        return phones.isEmpty || phones.contains(" ") ? nil : phones
    }

    private static let prefixes: [(String, String)] = [
        ("under", "ʌndəɹ"), ("multi", "mʌlti"), ("micro", "mIkɹO"), ("super", "supəɹ"), ("inter", "ɪntəɹ"),
        ("over", "Ovəɹ"), ("auto", "ɔtO"), ("pre", "pɹi"), ("dis", "dɪs"), ("non", "nɑn"), ("mis", "mɪs"),
        ("sub", "sʌb"), ("out", "Wt"), ("re", "ɹi"), ("un", "ʌn"), ("de", "di"), ("co", "kO"), ("up", "ʌp"),
    ]

    private func phonemes(_ word: String, depth: Int, guess: Bool = true) -> String? {
        if let phones = known(word) { return phones }
        guard depth > 0, word.count >= 3 else { return nil }
        let lexicon = g2p.lexicon
        let r = g2p.british ? "ə" : "əɹ"
        func stem(_ base: String) -> String? {
            guard base.count >= 2 else { return nil }
            return phonemes(base, depth: depth - 1)
        }
        func undoubled(_ base: String) -> String? {
            guard let last = base.last, base.count >= 3, base.dropLast().last == last else { return nil }
            return String(base.dropLast())
        }
        if word.hasSuffix("ies"), let p = stem(String(word.dropLast(3)) + "y") { return lexicon.pluralSuffix(p) }
        if word.hasSuffix("es"), let p = stem(String(word.dropLast(2))) { return lexicon.pluralSuffix(p) }
        if word.hasSuffix("s"), !word.hasSuffix("ss"), let p = stem(String(word.dropLast())) { return lexicon.pluralSuffix(p) }
        if word.hasSuffix("ed") {
            let base = String(word.dropLast(2))
            for candidate in [base + "e", base, undoubled(base)].compactMap({ $0 }) {
                if let p = stem(candidate) { return lexicon.edSuffix(p) }
            }
        }
        if word.hasSuffix("ing") {
            let base = String(word.dropLast(3))
            for candidate in [base, base + "e", undoubled(base)].compactMap({ $0 }) {
                if let p = stem(candidate), let ing = lexicon.ingSuffix(p) { return ing }
            }
        }
        if word.hasSuffix("er") {
            let base = String(word.dropLast(2))
            for candidate in [base, base + "e", undoubled(base)].compactMap({ $0 }) {
                if let p = stem(candidate) { return p + r }
            }
        }
        if word.hasSuffix("ly"), let p = stem(String(word.dropLast(2))) { return p + "li" }
        for (prefix, phones) in Self.prefixes where word.hasPrefix(prefix) && word.count - prefix.count >= 3 {
            if let p = phonemes(String(word.dropFirst(prefix.count)), depth: depth - 1) { return phones + p }
        }
        if word.count >= 6 {
            for cut in stride(from: word.count - 3, through: 3, by: -1) {
                let left = String(word.prefix(cut)), right = String(word.dropFirst(cut))
                if let l = known(left), let r = phonemes(right, depth: depth - 1, guess: false) { return l + r }
            }
        }
        return guess ? letterToSound(word) : nil
    }

    /// A deliberately small English letter-to-sound pass for words with no
    /// dictionary parts: brand names, jargon, made-up words. Only runs when the
    /// word looks pronounceable; anything else is spelled.
    func letterToSound(_ word: String) -> String? {
        let w = Array(word.lowercased())
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        guard w.count >= 3, w.allSatisfy({ ("a"..."z").contains($0) }), w.contains(where: { "aeiou".contains($0) }) else { return nil }
        var run = 0
        for c in w { run = vowels.contains(c) ? 0 : run + 1; if run >= 4 { return nil } }
        let british = g2p.british
        let graphemes: [(String, String)] = [
            ("tion", "ʃən"), ("sion", "ʒən"), ("ture", "ʧəɹ"), ("tch", "ʧ"), ("sch", "sk"), ("igh", "I"),
            ("ph", "f"), ("sh", "ʃ"), ("ch", "ʧ"), ("th", "θ"), ("ng", "ŋ"), ("ck", "k"), ("qu", "kw"), ("wh", "w"),
            ("ee", "i"), ("ea", "i"), ("oo", "u"), ("ou", "W"), ("ow", "O"), ("ai", "A"), ("ay", "A"), ("oa", "O"),
            ("oi", "Y"), ("oy", "Y"), ("au", "ɔ"), ("aw", "ɔ"), ("ie", "i"), ("ei", "A"), ("ue", "u"), ("ew", "u"),
            ("ar", british ? "ɑː" : "ɑɹ"), ("or", british ? "ɔː" : "ɔɹ"), ("er", british ? "ə" : "əɹ"),
            ("ir", british ? "ɜː" : "ɜɹ"), ("ur", british ? "ɜː" : "ɜɹ"),
        ]
        let single: [Character: String] = [
            "a": "æ", "b": "b", "c": "k", "d": "d", "e": "ɛ", "f": "f", "g": "ɡ", "h": "h", "i": "ɪ", "j": "ʤ",
            "k": "k", "l": "l", "m": "m", "n": "n", "o": "ɑ", "p": "p", "q": "k", "r": "ɹ", "s": "s", "t": "t",
            "u": "ʌ", "v": "v", "w": "w", "x": "ks", "y": "i", "z": "z",
        ]
        let long: [Character: String] = ["a": "A", "e": "i", "i": "I", "o": "O", "u": "u", "y": "I"]
        var out = "", i = 0, stressed = false
        func emit(_ phones: String, vowel: Bool) {
            if vowel && !stressed { out += "ˈ"; stressed = true }
            out += phones
        }
        while i < w.count {
            let rest = String(w[i...])
            if i == 0, rest.hasPrefix("kn") || rest.hasPrefix("wr") { i += 1; continue }
            if i == w.count - 1, w[i] == "e", i >= 2 { break }
            if let match = graphemes.first(where: { rest.hasPrefix($0.0) }) {
                emit(match.1, vowel: match.0.contains(where: { vowels.contains($0) }))
                i += match.0.count; continue
            }
            let c = w[i]
            if i > 0, c == w[i - 1], !vowels.contains(c) { i += 1; continue }
            if vowels.contains(c) && !(c == "y" && i == 0) {
                // Vowel, consonant, final e: the long ("magic e") vowel.
                let magic = i + 2 == w.count - 1 && w[w.count - 1] == "e" && !vowels.contains(w[i + 1])
                if c == "y" { emit(i == w.count - 1 ? "i" : "ɪ", vowel: true) }
                else { emit(magic ? long[c]! : single[c]!, vowel: true) }
            } else if c == "y" {
                emit("j", vowel: false)
            } else if c == "c", i + 1 < w.count, "eiy".contains(w[i + 1]) {
                emit("s", vowel: false)
            } else {
                emit(single[c]!, vowel: false)
            }
            i += 1
        }
        return stressed ? out : nil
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
            else if (2...5).contains(word.count) && word.allSatisfy(\.isUppercase) {
                spoken = isSpelledAcronym(word) ? spell(word) : safe(word.lowercased())
            }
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
        let user = try JSONDecoder().decode([SpeechNormalizer.Entry].self, from: Data(contentsOf: url))
        return merged(user: user, bundled: bundled)
    }

    /// The user's file is only created once, so later bundled defaults would never
    /// reach an existing install. Merge them in at load: user entries come first
    /// (the normaliser takes the first match) and any bundled entry the user already
    /// lists, by word, is left out. The user's file is never rewritten.
    static func merged(user: [SpeechNormalizer.Entry], bundled: [SpeechNormalizer.Entry]) -> [SpeechNormalizer.Entry] {
        let taken = Set(user.map { $0.word.lowercased() })
        return user + bundled.filter { !taken.contains($0.word.lowercased()) }
    }

    static var bundled: [SpeechNormalizer.Entry] {
        (try? JSONDecoder().decode([SpeechNormalizer.Entry].self, from: Data(contentsOf: bundledURL))) ?? []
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
