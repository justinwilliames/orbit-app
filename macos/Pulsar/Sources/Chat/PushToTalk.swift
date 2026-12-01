import Combine
import Foundation

@MainActor
protocol PushToTalkRecognizing: AnyObject {
    func start() async throws
    func finish() async throws -> String
    func cancel()
}

/// All side effects are injected; tests never open a microphone, account or speaker.
@MainActor
final class PushToTalk: ObservableObject {
    enum State: Equatable { case idle, preparing, listening, finishing }
    @Published private(set) var state: State = .idle
    @Published private(set) var notice: String?
    var isListening: Bool { state == .listening }
    private let recognizer: any PushToTalkRecognizing
    private let route: (String, @escaping (String) -> Void) async -> String?
    private let enqueue: (String) -> Void
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var held = false
    private var replied = Set<UUID>()

    init(recognizer: any PushToTalkRecognizing,
         route: @escaping (String, @escaping (String) -> Void) async -> String?,
         enqueue: @escaping (String) -> Void) {
        self.recognizer = recognizer; self.route = route; self.enqueue = enqueue
    }
    func press() {
        guard state == .idle else { return }
        held = true; generation = UUID(); let token = generation
        state = .preparing; notice = "Uses your microphone to turn speech into text on this Mac. Audio is never saved."
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.recognizer.start()
                guard self.generation == token, self.held, !Task.isCancelled else {
                    self.recognizer.cancel(); if self.generation == token { self.state = .idle }; return
                }
                self.state = .listening; self.notice = nil
            } catch {
                guard self.generation == token else { return }
                self.recognizer.cancel(); self.state = .idle
                self.notice = error.localizedDescription
            }
        }
    }
    func release() {
        guard held else { return }; held = false
        if state == .preparing {
            // Wait for the permission/start operation to unwind before another capture.
            task?.cancel(); recognizer.cancel(); return
        }
        guard state == .listening else { return }
        state = .finishing; let token = generation
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await self.recognizer.finish().trimmingCharacters(in: .whitespacesAndNewlines)
                guard token == self.generation, !Task.isCancelled else { return }
                guard !text.isEmpty else { self.state = .idle; self.notice = "No speech recognised."; return }
                self.notice = await self.route(text) { [weak self] reply in
                    guard let self, !self.replied.contains(token) else { return }
                    self.replied.insert(token)
                    let summary = Self.summary(reply)
                    if !summary.isEmpty { self.enqueue(summary) }
                }
                self.state = .idle
            } catch { self.recognizer.cancel(); self.state = .idle; self.notice = error.localizedDescription }
        }
    }
    func cancel() {
        held = false; generation = UUID(); task?.cancel(); recognizer.cancel(); state = .idle
    }
    /// An extractive summary: first prose sentence, one line, at most 200 Characters.
    static func summary(_ reply: String) -> String {
        let prose = reply.components(separatedBy: "```").enumerated().filter { $0.offset.isMultiple(of: 2) }
            .map(\.element).joined(separator: " ")
        let plain = prose.replacingOccurrences(of: "[#*_`>]+", with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !plain.isEmpty else { return "The reply is ready in chat." }
        let sentence = plain.range(of: "[.!?](?:\\s|$)", options: .regularExpression).map { String(plain[...$0.lowerBound]) } ?? plain
        if sentence.count <= 200 { return sentence }
        let prefix = String(sentence.prefix(199))
        return (prefix.lastIndex(of: " ").map { String(prefix[..<$0]) } ?? prefix) + "…"
    }
}
