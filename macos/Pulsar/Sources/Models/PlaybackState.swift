import Foundation

@Observable
@MainActor
final class PlaybackState {
    struct SpokenLine: Identifiable {
        var id = UUID().uuidString
        var timestamp: Date = .distantPast
        let category: String
        let text: String
        var sessionRef: String? = nil
        var sessionTitle: String? = nil
        var status: String? = nil
    }

    static func resolvedCategory(_ category: String?) -> String { DroneRegistry.resolvedCategory(category) }

    var stage = CastStageState()
    var audibleCategory: String?
    var recentLines: [SpokenLine] = []
    /// False until the spoken history has been read once; an empty list before then is not "no lines".
    var historyLoaded = false
    private var receivedSpeechIDs = Set<String>()
    private let spokenHistoryURL: URL
    private let timeline: AnimationTimeline

    init(spokenHistoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pulsar/speech.jsonl"),
         timeline: AnimationTimeline? = nil) {
        self.spokenHistoryURL = spokenHistoryURL
        self.timeline = timeline ?? .live
    }

    func loadSpokenHistory() async {
        guard !UISnapshotMode.enabled else { historyLoaded = true; return }
        await loadSpokenHistory(from: spokenHistoryURL)
    }

    /// Re-read on every reveal of the bar. Merge by playback ID so SSE during IO is retained.
    func loadSpokenHistory(from url: URL) async {
        let history = await Task.detached(priority: .utility) { SpokenHistory.read(from: url) }.value
        var merged = recentLines
        for line in history {
            if let index = merged.firstIndex(where: { $0.id == line.id }) {
                merged[index].timestamp = line.timestamp
                if let status = line.status { merged[index].status = status }
                continue
            }
            merged.append(SpokenLine(id: line.id, timestamp: line.timestamp, category: line.category, text: line.text, sessionRef: line.sessionRef, sessionTitle: line.sessionTitle, status: line.status))
        }
        // Stable ordering preserves legacy log order when old records have no timestamp.
        recentLines = Array(merged.enumerated().sorted {
            if $0.element.timestamp != $1.element.timestamp { return $0.element.timestamp > $1.element.timestamp }
            return $0.offset < $1.offset
        }.prefix(50).map(\.element))
        historyLoaded = true
    }
    func recordMeetingLine(id: String, text: String, category: String?, session: String?, sessionRef: String?) {
        recentLines.removeAll { $0.id == id }
        recentLines.insert(SpokenLine(id: id, timestamp: Date(), category: Self.resolvedCategory(category), text: text,
            sessionRef: sessionRef, sessionTitle: session, status: "muted (meeting)"), at: 0)
        recentLines = Array(recentLines.prefix(50))
    }
    var isPlaying = false
    var speechAnimationActive: Bool { isPlaying && audibleCategory != nil && !globalPaused }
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
    var visemes: [SpeechViseme] = []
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
    private var cancelElapsedTicks: (() -> Void)?

    func updateFromVoiceActive(_ data: VoiceActiveEvent) {
        guard data.test != true, data.muted != true else { return }
        // A delayed audio start may follow the presentation fallback as a clock event.
        // Keep the transcript's time aligned with the timestamp written by playback.
        if let id = data.id, let timestamp = data.timestamp,
           let index = recentLines.firstIndex(where: { $0.id == id }) {
            recentLines[index].timestamp = SpokenHistory.timestamp(timestamp)
        }
        if (data.type == "clock" || data.type == "ended"), data.id != currentId { return }
        if data.audioStartedAt != nil {
            audibleCategory = Self.resolvedCategory(data.agent ?? currentAgentCategory)
            stage.playbackStarted(category: audibleCategory, id: data.id, at: timeline.now())
        }
        if data.type == "clock" {
            guard data.id == currentId else { return }
            elapsed = data.offset ?? elapsed
            if let audioStart = data.audioStartedAt { elapsed = max(elapsed, timeline.now().timeIntervalSince1970 - audioStart) }
            offset = elapsed
            playbackStartedAt = timeline.now()
            return
        }
        stopTimer()
        if data.type == "idle" || data.type == "ended" {
            // Retain the completed text for transcript history. The stage holds its last speaker.
            stage.idle(at: timeline.now())
            audibleCategory = nil
            isPlaying = false
            currentId = nil
            currentType = "idle"
            duration = nil
            totalDuration = nil
            offset = 0
            elapsed = 0
            envelope = []; visemes = []
        } else {
            if let text = data.text, !text.isEmpty,
               !isPlaying || data.id != currentId || text != currentText || Self.resolvedCategory(data.agent) != currentAgentCategory {
                let category = Self.resolvedCategory(data.agent)
                let id = data.id ?? UUID().uuidString
                if receivedSpeechIDs.insert(id).inserted && !recentLines.contains(where: { $0.id == id }) {
                    recentLines.insert(SpokenLine(id: id, timestamp: SpokenHistory.timestamp(data.timestamp), category: category, text: text, sessionRef: data.sessionRef, sessionTitle: data.session), at: 0)
                    recentLines = Array(recentLines.prefix(50))
                    receivedSpeechIDs = Set(recentLines.map(\.id))
                }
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
            if let audioStart = data.audioStartedAt {
                elapsed = max(elapsed, timeline.now().timeIntervalSince1970 - audioStart)
                offset = elapsed
                if ProcessInfo.processInfo.environment["PULSAR_PERF_LOG"] == "1" {
                    NSLog("[PulsarPerf] text_audio_start_gap_ms=%.2f id=%@ clock=player", (timeline.now().timeIntervalSince1970 - audioStart) * 1000, data.id ?? "")
                }
            }
            envelope = data.envelope ?? []; visemes = data.visemes ?? []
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
        playbackStartedAt = timeline.now()
        cancelElapsedTicks = timeline.schedule(1.0 / 30.0) { [weak self] in
            self?.tickElapsed()
        }
    }

    private func stopTimer() {
        cancelElapsedTicks?()
        cancelElapsedTicks = nil
        playbackStartedAt = nil
    }

    private func tickElapsed() {
        guard let startedAt = playbackStartedAt, !globalPaused else { return }
        let total = totalDuration ?? duration ?? 0
        elapsed = min(offset + timeline.now().timeIntervalSince(startedAt), total)
        // Bound a lost end event without running an idle animation clock forever.
        if total > 0, offset + timeline.now().timeIntervalSince(startedAt) > total + 0.5 {
            stage.idle(at: timeline.now()); audibleCategory = nil; isPlaying = false; stopTimer()
        }
    }

    func updateFromPauseState(_ data: PauseStateEvent) {
        if globalPaused != data.globalPaused { globalPaused = data.globalPaused }
        if channelPaused != data.channelPaused { channelPaused = data.channelPaused }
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
    var visemes: [SpeechViseme]? = nil
    let chunkMs: Int?
    let queued: Int?
    let channel: String?
    let priority: Bool?
    let agent: String?
    let session: String?
    let sessionRef: String?
    var timestamp: String? = nil
    var audioStartedAt: Double? = nil
    var test: Bool? = nil
    var muted: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id, voice, type, text, duration
        case totalDuration = "total_duration"
        case offset, segments, envelope, visemes
        case chunkMs = "chunk_ms"
        case queued, channel, priority, agent, session
        case sessionRef = "session_ref"
        case audioStartedAt = "audio_started_at"
        case timestamp = "ts"
        case test, muted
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
