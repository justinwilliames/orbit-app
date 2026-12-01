import Foundation

@Observable
@MainActor
final class PlaybackState {
    struct SpokenLine: Identifiable {
        let id = UUID()
        let category: String
        let text: String
    }

    static func resolvedCategory(_ category: String?) -> String { DroneRegistry.resolvedCategory(category) }

    var recentLines: [SpokenLine] = []
    var isPlaying = false
    var currentVoice: String?
    var currentText: String?
    var currentId: String?
    var currentType: String = "idle"
    var duration: Double?
    var totalDuration: Double?
    var offset: Double = 0
    var elapsed: Double = 0
    private(set) var wordOffsets: [Double] = []
    private var wordEnds: [String.Index] = []

    var revealedText: String {
        guard let text = currentText else { return "" }
        guard isPlaying, !wordOffsets.isEmpty else { return text }
        let count = wordOffsets.prefix { $0 <= elapsed }.count
        guard count > 0 else { return "" }
        if count == wordEnds.count { return text }
        return String(text[..<wordEnds[count - 1]])
    }
    var envelope: [Float] = []
    var chunkMs: Int = 50
    var queuedCount: Int = 0
    var channel: String?
    /// Drone category attributed to the currently-speaking line (e.g. "voyager").
    /// nil = the main Pulsar head is speaking.
    var currentAgentCategory: String?
    /// Human-readable name of the Claude Code session the current line is spoken
    /// from, and the id that reopens it. Both survive the idle event for the same
    /// reason `currentAgentCategory` does — the speaker (and its attribution) has
    /// to stay rendered through the linger/fade. Replaced by the next line.
    var sessionName: String?
    var sessionRef: String?

    var globalPaused = false
    var channelPaused: [String] = []

    private var playbackStartedAt: Date?
    private var elapsedTimer: Timer?

    func updateFromVoiceActive(_ data: VoiceActiveEvent) {
        stopTimer()
        if data.type == "idle" {
            // Audio finished. Keep currentVoice + currentText AND
            // currentAgentCategory set so the floating panel keeps rendering the
            // SPEAKER — the exact participant who spoke — big + centred with its
            // own caption through the linger/fade. Clearing the category here was
            // the "flips back to Pulsar after a drone speaks" bug: currentVoice
            // lingered but the drone identity was wiped, so the centre fell back
            // to Pulsar (nil category = Pulsar). The category is replaced when the
            // NEXT line arrives (else branch) or cleared when the panel hides.
            isPlaying = false
            currentId = nil
            currentType = "idle"
            duration = nil
            totalDuration = nil
            offset = 0
            elapsed = 0
            envelope = []
        } else {
            if let text = data.text, !text.isEmpty,
               !isPlaying || data.id != currentId || text != currentText || data.agent != currentAgentCategory {
                let category = Self.resolvedCategory(data.agent)
                recentLines.insert(SpokenLine(category: category, text: text), at: 0)
                recentLines = Array(recentLines.prefix(5))
            }
            isPlaying = true
            currentVoice = data.voice
            currentText = data.text
            let text = data.text ?? ""
            wordEnds = SpeechReveal.wordEnds(in: text)
            wordOffsets = SpeechReveal.offsets(
                words: text.split(whereSeparator: \.isWhitespace).map(String.init),
                duration: data.totalDuration ?? data.duration ?? 0)
            currentId = data.id
            currentType = data.type ?? "speak"
            duration = data.duration
            totalDuration = data.totalDuration
            offset = data.offset ?? 0
            elapsed = data.offset ?? 0
            envelope = data.envelope ?? []
            chunkMs = data.chunkMs ?? 50
            channel = data.channel
            currentAgentCategory = Self.resolvedCategory(data.agent)
            sessionName = data.session
            sessionRef = data.sessionRef
            startTimer()
        }
        queuedCount = data.queued ?? 0
    }

    private func startTimer() {
        playbackStartedAt = Date()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickElapsed()
            }
        }
    }

    private func stopTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        playbackStartedAt = nil
    }

    private func tickElapsed() {
        guard let startedAt = playbackStartedAt, !globalPaused else { return }
        let total = totalDuration ?? duration ?? 0
        elapsed = min(offset + Date().timeIntervalSince(startedAt), total)
    }

    func updateFromPauseState(_ data: PauseStateEvent) {
        globalPaused = data.globalPaused
        channelPaused = data.channelPaused
    }
}

struct VoiceActiveEvent: Codable {
    let id: String?
    let voice: String?
    let type: String?
    let text: String?
    let duration: Double?
    let totalDuration: Double?
    let offset: Double?
    let segments: [DialogueSegment]?
    let envelope: [Float]?
    let chunkMs: Int?
    let queued: Int?
    let channel: String?
    let priority: Bool?
    let agent: String?
    let session: String?
    let sessionRef: String?

    enum CodingKeys: String, CodingKey {
        case id, voice, type, text, duration
        case totalDuration = "total_duration"
        case offset, segments, envelope
        case chunkMs = "chunk_ms"
        case queued, channel, priority, agent, session
        case sessionRef = "session_ref"
    }
}

struct DialogueSegment: Codable {
    let voice: String
    let text: String
    let chars: Int
    let start: Double?
    let end: Double?
}

/// The set of currently in-flight sub-agent drones, pushed over SSE whenever a
/// sub-agent starts or stops. Maps agentId → drone category.
struct DronesInFlightEvent: Codable {
    let drones: [String: String]
}

struct PauseStateEvent: Codable {
    let globalPaused: Bool
    let channelPaused: [String]

    enum CodingKeys: String, CodingKey {
        case globalPaused = "global_paused"
        case channelPaused = "channel_paused"
    }
}

struct QueueStatusResponse: Codable {
    let playing: Bool
    let queued: Int
    let total: Int
    let items: [QueueItem]
    let paused: Bool
    let channelPaused: [String]
    let recentHistory: [HistoryEntry]?

    enum CodingKeys: String, CodingKey {
        case playing, queued, total, items, paused
        case channelPaused = "channel_paused"
        case recentHistory = "recent_history"
    }
}

struct HistoryResponse: Codable {
    let entries: [HistoryEntry]
    let total: Int

    enum CodingKeys: String, CodingKey {
        case entries
        case total
    }

    init(from decoder: Decoder) throws {
        if let entries = try? decoder.singleValueContainer().decode([HistoryEntry].self) {
            self.entries = entries
            self.total = entries.count
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.entries = try container.decode([HistoryEntry].self, forKey: .entries)
        self.total = try container.decodeIfPresent(Int.self, forKey: .total) ?? entries.count
    }
}
