import AppKit
import Foundation
import SwiftUI

@Observable
@MainActor
final class DashboardViewModel {
    var playback = PlaybackState()
    var tapToTalk = TapToTalkController()
    var castPresence: CastPresence { castPresence(at: Date()) }
    func castPresence(at now: Date) -> CastPresence {
        CastPresence(inFlight: inFlightDrones, playing: playback.isPlaying,
            currentVoice: playback.stage.idleSince.map { now.timeIntervalSince($0) >= 6 } == true ? nil : playback.currentVoice,
            category: playback.currentAgentCategory, queue: queueItems)
    }
    func talk(to category: String) {
        Task { await tapToTalk.tap(category: category, snapshot: LiveSessionStore.shared.snapshot, previous: playback.recentLines) }
    }
    var lipSync = LipSyncEngine()
    var portraitManager = PortraitManager()
    var connectionStatus: ConnectionStatus = .disconnected
    var voices: [Voice] = []
    var queueItems: [QueueItem] = []
    var historyEntries: [HistoryEntry] = []
    var settings: DaemonSettings?
    var cachedPhrases: [CachedPhrase] = []
    var cacheTotalBytes: Int = 0
    var cacheMaxBytes: Int = 0

    /// In-flight sub-agent drones (agentId → drone category). Driven by the
    /// "drones_in_flight" SSE event; shared with session metadata.
    var inFlightDrones: [String: String] = [:]

    /// O(1) lookup: is a given text string present in the phrase cache?
    var cachedTextIndex: [String: CachedPhrase] {
        Dictionary(cachedPhrases.map { ($0.text, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var onDronesChanged: (() -> Void)?

    private var sseClient: SSEClient?
    private let api: DaemonAPI
    /// Tests pass a daemon that is not running, so the live app's pause state never reaches them.
    init(api: DaemonAPI = DaemonAPI()) { self.api = api }
    private var isQueueRefreshInFlight = false
    private var queueRefreshPending = false
    private var queuePollTimer: Timer?

    var uniqueChannels: [String] {
        let channels = Set(
            queueItems.compactMap(\.channel) + historyEntries.compactMap(\.channel)
        )
        return channels.sorted()
    }

    func voiceColor(for name: String) -> Color {
        voices.first(where: { $0.name == name })?.swiftUIColor ?? DesignTokens.accentText
    }

    // MARK: - Connection

    func connect() {
        guard !UISnapshotMode.enabled else { return }
        let port = DaemonAPI.defaultPort
        let url = URL(string: "http://127.0.0.1:\(port)/events")!
        sseClient = SSEClient(url: url) { [weak self] events, status in
            self?.applySSEUpdate(events, status: status)
        }
        sseClient?.connect()
    }

    func disconnect() {
        sseClient?.disconnect()
    }

    // MARK: - SSE Event Handling

    func applySSEUpdate(_ events: [SSEEvent], status: ConnectionStatus? = nil) {
        if let status, connectionStatus != status {
            connectionStatus = status
            if status == .connected { Task { await loadVoices() } }
        }
        var historyChanged = false
        for event in events {
            switch event {
            case .state(let state): applyQueueStatus(state)
            case .voiceActive(let voice): handleVoiceActiveEvent(voice)
            case .pause(let pause): handlePauseStateEvent(pause)
            case .history(let entry, let meeting):
                handleHistoryUpdateEvent(entry, meeting: meeting); historyChanged = true
            case .settings(let updated):
                if settings != updated { settings = updated }
                if AgentPresentation.shared.personasEnabled != (updated.personasEnabled ?? true) {
                    AgentPresentation.shared.personasEnabled = updated.personasEnabled ?? true
                }
                if AgentPresentation.shared.generateLines != (updated.generateLines ?? false) {
                    AgentPresentation.shared.generateLines = updated.generateLines ?? false
                }
            case .drones(let drones):
                if inFlightDrones != drones { inFlightDrones = drones; onDronesChanged?() }
            }
        }
        if historyChanged && !UISnapshotMode.enabled { Task { await loadCachedPhrases() } }
    }

    private func handleVoiceActiveEvent(_ event: VoiceActiveEvent) {
        let previousQueuedCount = playback.queuedCount
        let previousCurrentId = playback.currentId
        playback.updateFromVoiceActive(event)
        if event.test == true || event.muted == true { return }
        if event.type == "clock" {
            guard event.id == playback.currentId else { return }
            if playback.speechAnimationActive && !lipSync.isActive, let voice = playback.currentVoice {
                lipSync.start(voiceName: voice, envelope: playback.envelope, chunkMs: playback.chunkMs, elapsed: playback.elapsed, visemes: playback.visemes)
            } else { lipSync.synchronize(elapsed: playback.elapsed) }
            return
        }

        if playback.speechAnimationActive, let voice = event.voice {
            lipSync.start(
                voiceName: voice,
                envelope: event.envelope ?? [],
                chunkMs: event.chunkMs ?? 50, elapsed: playback.elapsed, visemes: playback.visemes
            )
        } else {
            lipSync.stop()
        }

        // Update queue count
        playback.queuedCount = event.queued ?? 0

        let shouldRefreshQueue = previousQueuedCount != playback.queuedCount ||
            previousCurrentId != playback.currentId ||
            (playback.queuedCount > 0 && queueItems.isEmpty) ||
            (event.type == "idle" && !queueItems.isEmpty)
        if shouldRefreshQueue {
            requestQueueRefresh()
        }


        // Queue polling tracks audio activity specifically (not drone presence).
        let audioActive = playback.isPlaying || playback.queuedCount > 0
        updateQueuePolling(isActive: audioActive)
    }

    private func updateQueuePolling(isActive: Bool) {
        if isActive && queuePollTimer == nil {
            queuePollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestQueueRefresh()
                }
            }
        } else if !isActive {
            queuePollTimer?.invalidate()
            queuePollTimer = nil
        }
    }

    private func applyQueueStatus(_ state: QueueStatusResponse) {
        if queueItems != state.items { queueItems = state.items }
        if playback.queuedCount != state.queued { playback.queuedCount = state.queued }
        if playback.globalPaused != state.paused { playback.globalPaused = state.paused }
        if playback.channelPaused != state.channelPaused { playback.channelPaused = state.channelPaused }
        if let history = state.recentHistory, historyEntries != history {
            historyEntries = history
        }
    }

    private func requestQueueRefresh() {
        if isQueueRefreshInFlight {
            queueRefreshPending = true
            return
        }

        isQueueRefreshInFlight = true
        Task { [weak self] in
            await self?.refreshQueueStatus()
        }
    }

    private func refreshQueueStatus() async {
        defer {
            isQueueRefreshInFlight = false
            if queueRefreshPending {
                queueRefreshPending = false
                requestQueueRefresh()
            }
        }

        guard let state = try? await api.fetchQueueStatus() else { return }
        applyQueueStatus(state)
    }

    private func handlePauseStateEvent(_ event: PauseStateEvent) {
        playback.updateFromPauseState(event)

        if event.globalPaused {
            lipSync.pause()
        } else {
            lipSync.resume()
        }
    }

    private func handleHistoryUpdateEvent(_ entry: HistoryEntry, meeting: SSEEvent.MeetingLine?) {
        guard !historyEntries.contains(where: { $0 == entry }) else { return }
        if let meeting {
            playback.recordMeetingLine(id: meeting.id, text: meeting.text, category: meeting.category,
                session: meeting.session, sessionRef: meeting.sessionRef)
        }
        historyEntries.removeAll { $0.id == entry.id }
        historyEntries.insert(entry, at: 0)
        if historyEntries.count > 200 {
            historyEntries = Array(historyEntries.prefix(200))
        }
    }

    // MARK: - Actions

    func pause() async {
        try? await api.pause()
    }

    func resume() async {
        try? await api.resume()
    }

    func skip() async {
        try? await api.skip()
    }

    func seek(offset: Double) async {
        try? await api.seek(offset: offset)
    }

    func replay(id: String) async {
        try? await api.replay(id: id)
    }

    func clearQueue() async {
        try? await api.clearQueue()
    }

    func pauseChannel(_ channel: String) async {
        try? await api.pause(channel: channel)
    }

    func resumeChannel(_ channel: String) async {
        try? await api.resume(channel: channel)
    }

    func loadMoreHistory() async {
        let offset = historyEntries.count
        guard let response = try? await api.fetchHistory(limit: 50, offset: offset) else { return }
        historyEntries.append(contentsOf: response.entries)
    }

    // MARK: - Phrase Cache

    func loadCachedPhrases() async {
        guard let response = try? await api.fetchCachedPhrases(sort: .recent) else { return }
        cachedPhrases = response.phrases
        cacheTotalBytes = response.totalSizeBytes
        cacheMaxBytes = response.maxBytes
    }

    func playCachedPhrase(key: String) async {
        try? await api.playCachedPhrase(key: key)
        await loadCachedPhrases()
    }

    private func loadVoices() async {
        guard voices.isEmpty else { return }
        if let fetched = try? await api.fetchVoices() {
            voices = fetched
        }
    }

    // MARK: - Settings

    enum SaveResult {
        case success
        case failure(String)
    }

    func loadSettings() async {
        guard !UISnapshotMode.enabled else { return }
        // Keep the last-known settings if a fetch momentarily fails, rather
        // than blanking the UI — a transient daemon hiccup shouldn't wipe state.
        if let fresh = try? await api.fetchSettings() {
            settings = fresh
            AgentPresentation.shared.personasEnabled = fresh.personasEnabled ?? true
            AgentPresentation.shared.generateLines = fresh.generateLines ?? false
        }
    }

    func saveSettings(personasEnabled: Bool? = nil, generateLines: Bool? = nil, voices: String? = nil, muted: Bool? = nil, expletivesEnabled: Bool? = nil, canonEnabled: Bool? = nil, nativeVoice: String? = nil) async -> SaveResult {
        do {
            let response = try await api.saveSettings(personasEnabled: personasEnabled, generateLines: generateLines, voices: voices, muted: muted, expletivesEnabled: expletivesEnabled, canonEnabled: canonEnabled, nativeVoice: nativeVoice)
            if let error = response.error {
                return .failure(error)
            }
            await loadSettings()
            return .success
        } catch {
            return .failure("Network error: \(error.localizedDescription)")
        }
    }

    /// Voice register: false = Polite (clean), true = Potty Mouth (expletives).
    func setExpletivesEnabled(_ on: Bool) async {
        _ = await saveSettings(expletivesEnabled: on)
    }

    var isExpletivesEnabled: Bool {
        settings?.expletivesEnabled ?? false
    }

    /// Message style: cached pings on (frequent, notification-style) vs off
    /// (bespoke-only — richer, fewer).
    func setCanonEnabled(_ on: Bool) async {
        _ = await saveSettings(canonEnabled: on)
    }

    /// Free-mode local voice choice. Empty resets to auto (Daniel Enhanced else
    /// Daniel). Only installed voices are accepted by the daemon.
    func setNativeVoice(_ name: String) async {
        _ = await saveSettings(nativeVoice: name)
    }

    /// Quick mute toggle for the popover header + menu-bar quick action.
    /// Optimistically flips local state, then syncs to the daemon.
    @discardableResult
    func toggleMute() async -> Bool {
        let current = settings?.muted ?? false
        let next = !current
        _ = await saveSettings(voices: !next && settings?.voices == "mute" ? "all" : nil, muted: next)
        return next
    }

    var isMuted: Bool {
        settings?.muted ?? false
    }
}
