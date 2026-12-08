import Foundation

/// Hands-free prompting: while armed, on-device speech recognition listens for
/// "Orbit start". Everything said after it is captured until "Orbit stop" (insert),
/// "Orbit send" (insert, then Return), "Orbit cancel", a pause, or the time cap.
/// Pure state, driven by transcripts and a clock, so tests need no microphone.
struct HandsFreeSession {
    enum Phase: Equatable { case waiting, capturing }
    enum Outcome: Equatable { case none, started, deliver(String, send: Bool), cancelled }

    static let wakeWords: Set<String> = ["orbit", "orbits", "orbit's", "orbital"]
    static let startWords: Set<String> = ["start", "begin", "go", "listen"]
    static let stopWords: Set<String> = ["stop", "end", "done", "finish"]
    static let sendWords: Set<String> = ["send", "submit", "enter"]
    static let cancelWords: Set<String> = ["cancel", "never"]

    /// A pause this long after speech ends the prompt.
    var endpoint: TimeInterval = 2.0
    /// Nothing said this long after "Orbit start" goes back to waiting.
    var emptyTimeout: TimeInterval = 8
    /// The longest a single prompt can run.
    var maxCapture: TimeInterval = 180

    private(set) var phase: Phase = .waiting
    private var carried: [String] = []
    private var segment: [String] = []
    private var segmentOffset = 0
    private var lastText = ""
    private var lastSpeech = Date.distantPast
    private var captureStarted = Date.distantPast

    var captured: String { Self.render(carried + Array(segment.dropFirst(min(segmentOffset, segment.count)))) }

    static func normalise(_ word: Substring) -> String {
        word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// `transcript` is the whole running text of the current recognition task;
    /// `ended` means the task finished and the next transcript starts a new one.
    mutating func ingest(_ transcript: String, ended: Bool, now: Date) -> Outcome {
        let words = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
        let normal = words.map { Self.normalise(Substring($0)) }
        var outcome = Outcome.none
        if transcript != lastText { lastText = transcript; if phase == .capturing { lastSpeech = now } }
        if phase == .waiting, let start = Self.phrase(in: normal, Self.startWords) {
            phase = .capturing; carried = []; segmentOffset = start + 2
            captureStarted = now; lastSpeech = now; outcome = .started
        }
        if phase == .capturing {
            segment = words
            let live = Array(normal.dropFirst(min(segmentOffset, normal.count)))
            if Self.phrase(in: live, Self.cancelWords) != nil { reset(); return .cancelled }
            let stop = Self.phrase(in: live, Self.stopWords), send = Self.phrase(in: live, Self.sendWords)
            if let end = [stop, send].compactMap({ $0 }).min() {
                let text = Self.render(carried + Array(words.dropFirst(segmentOffset).prefix(end)))
                let sends = end == send
                reset()
                return text.isEmpty ? .cancelled : .deliver(text, send: sends)
            }
            if ended {
                carried += words.dropFirst(min(segmentOffset, words.count))
                segment = []; segmentOffset = 0; lastText = ""
            }
        } else if ended { lastText = "" }
        return outcome
    }

    mutating func tick(now: Date, sendsOnPause: Bool) -> Outcome {
        guard phase == .capturing else { return .none }
        let text = captured
        if text.isEmpty {
            if now.timeIntervalSince(captureStarted) >= emptyTimeout { reset(); return .cancelled }
            return .none
        }
        if now.timeIntervalSince(lastSpeech) >= endpoint || now.timeIntervalSince(captureStarted) >= maxCapture {
            reset(); return .deliver(text, send: sendsOnPause)
        }
        return .none
    }

    mutating func reset() {
        phase = .waiting; carried = []; segment = []; segmentOffset = 0; lastText = ""
    }

    /// Index of the wake word in "Orbit <word>", where <word> is in `set`.
    private static func phrase(in words: [String], _ set: Set<String>) -> Int? {
        guard words.count >= 2 else { return nil }
        for i in 0..<(words.count - 1) where wakeWords.contains(words[i]) && set.contains(words[i + 1]) { return i }
        return nil
    }

    static func render(_ words: [String]) -> String {
        var text = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, first.isPunctuation { text.removeFirst(); text = text.trimmingCharacters(in: .whitespaces) }
        while let last = text.last, last == "," { text.removeLast() }
        guard let first = text.first else { return "" }
        return first.uppercased() + text.dropFirst()
    }
}
