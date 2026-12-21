import Foundation
import AVFoundation

// MARK: - SSE Broadcaster

/// Phase 4 will inject a real SSE broadcaster; Phase 2 logs only.
/// The payload is pre-serialised to a JSON string so the protocol is Sendable-clean.
protocol SSEBroadcasterProtocol: Sendable {
    func broadcast(event: String, json: String) async
}

struct NoOpBroadcaster: SSEBroadcasterProtocol {
    func broadcast(event: String, json: String) async {
        NSLog("[SSE-stub] \(event): \(json.prefix(80))")
    }
}

// MARK: - Payload helpers (nonisolated — no actor state captured)

/// Read PCM samples and compute a per-chunk RMS envelope, normalised to the
/// 95th percentile. Mirrors the daemon's old Python implementation so the
/// LipSyncEngine receives the same shape of data it always did. Returns an
/// empty array on any failure — caller's guards handle that.
func extractEnvelope(url: URL, chunkMs: Int) -> [Float] {
    guard let file = try? AVAudioFile(forReading: url) else { return [] }
    let processingFormat = file.processingFormat
    let sampleRate = processingFormat.sampleRate
    guard sampleRate > 0 else { return [] }

    let samplesPerChunk = AVAudioFrameCount(sampleRate * Double(chunkMs) / 1000.0)
    guard samplesPerChunk > 0 else { return [] }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
    do {
        try file.read(into: buffer)
    } catch {
        return []
    }

    let frameLength = Int(buffer.frameLength)
    let channelCount = Int(processingFormat.channelCount)
    guard frameLength > 0, channelCount > 0,
          let channelData = buffer.floatChannelData else { return [] }

    var envelope: [Float] = []
    envelope.reserveCapacity(frameLength / Int(samplesPerChunk) + 1)

    var i = 0
    while i < frameLength {
        let end = min(i + Int(samplesPerChunk), frameLength)
        var sumSq: Float = 0
        var n: Int = 0
        for c in 0..<channelCount {
            let ptr = channelData[c]
            for j in i..<end {
                let v = ptr[j]
                sumSq += v * v
                n += 1
            }
        }
        if n > 0 {
            envelope.append((sumSq / Float(n)).squareRoot())
        }
        i += Int(samplesPerChunk)
    }

    guard !envelope.isEmpty else { return [] }
    let sorted = envelope.sorted()
    let p95Index = min(Int(Double(sorted.count) * 0.95), sorted.count - 1)
    let p95 = max(sorted[p95Index], 0.001)
    return envelope.map { min($0 / p95, 1.0) }
}

/// How long we wait for an `afinfo` probe before giving up on it. A duration is
/// a nice-to-have (the envelope already carries the effective end), so a wedged
/// probe must never hold a line hostage.
private let audioDurationTimeoutSeconds: Double = 5.0

/// Read a file's audio duration via `afinfo` WITHOUT blocking the caller.
///
/// DO NOT MAKE THIS SYNCHRONOUS AGAIN. The original was a plain
/// `proc.waitUntilExit()` called actor-isolated from `playEntry`, so EVERY line
/// parked the AudioQueueActor's executor for the length of an `afinfo` spawn —
/// `/speak`, `/queue`, `muteNow` and the drone sweep all queued behind a
/// subprocess. That is the same blocking-syscall-on-a-cooperative-thread
/// pathology documented at the `afplay` call site below as the root cause of the
/// old "stops after 2 lines" stall, reintroduced in miniature (Sentinel C1 #4).
///
/// The wait mirrors that call site: resume a continuation from the process's
/// `terminationHandler` (fired by Foundation on its own thread), never from a
/// blocking wait, and read the pipe once the child is gone. `afinfo` prints a
/// dozen short lines — orders of magnitude under the 64 KB pipe buffer — so it
/// cannot deadlock waiting for us to drain it; the watchdog covers the
/// pathological case regardless. File-scope (not an actor method) so the
/// isolation is unambiguous: this touches no actor state, like `extractEnvelope`.
private func audioDuration(url: URL) async -> Double? {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/afinfo")
    proc.arguments = [url.path]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError  = Pipe()

    let box = ContinuationBox()
    var watchdog: Task<Void, Never>?
    do {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            box.cont = cont
            proc.terminationHandler = { _ in box.resume() }
            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                box.resume(throwing: error)
                return
            }
            // Watchdog: terminating a hung probe resumes us through the same
            // handler, so the caller can never park here indefinitely. Cancelled
            // the moment the probe exits normally — an uncancelled timer would
            // otherwise hold this Process alive for 5s past every single line.
            watchdog = Task {
                try? await SafeSleep.sleep(nanoseconds: UInt64(audioDurationTimeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if proc.isRunning { proc.terminate() }
            }
        }
    } catch {
        watchdog?.cancel()
        return nil
    }
    watchdog?.cancel()

    let output = String(
        data: pipe.fileHandleForReading.readDataToEndOfFile(),
        encoding: .utf8
    ) ?? ""
    // afinfo prints e.g. "estimated duration: 1.234 sec"
    for line in output.components(separatedBy: "\n") {
        let lower = line.lowercased()
        if lower.contains("duration") {
            let tokens = line.components(separatedBy: " ")
            for token in tokens {
                if let d = Double(token), d > 0 { return d }
            }
        }
    }
    return nil
}

private func jsonString(_ dict: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: dict),
          let s = String(data: data, encoding: .utf8) else { return "{}" }
    return s
}

// MARK: - Data types

struct AudioEntry: Sendable {
    let id: String
    let text: String
    let voiceId: String
    let voiceLabel: String
    let createdAt: Date
    let channel: String?
    let priority: Bool
    let fullText: String
    let isReplay: Bool
    var audioURL: URL?
    var fetchFailed: Bool = false
    /// Which engine produced the audio. Always "native" now — ElevenLabs removed.
    var engine: String = "native"
    /// Drone category this line is attributed to (e.g. "voyager"). nil/"pulsar"
    /// = the main Pulsar head speaks; a drone category makes that drone the
    /// active speaker for the line's duration.
    var agentCategory: String?
    /// Human-readable name of the Claude Code session this line was spoken from
    /// (say.sh resolves it). nil when the caller couldn't resolve one.
    var sessionName: String?
    /// The id that reopens that session — `claude://resume?session=<ref>`. Kept
    /// separate from the display name because the name is renameable and the ref
    /// is what actually addresses the session.
    var sessionRef: String?
    /// When this entry entered the queue. Drives the staleness purge so a line
    /// that has waited too long behind a backed-up queue is dropped rather than
    /// blocking newer lines. Set at enqueue time.
    var enqueuedAt: Date = Date()
}

struct HistoryItem: Sendable {
    let id: String
    let voice: String
    let text: String
    let channel: String?
    let timestamp: Date
    let duration: Double?
    let failed: Bool
    /// Drone category that spoke the line (nil = Pulsar). Makes talk-share
    /// measurable from /history — before this, voice was a hardcoded label and
    /// speaker attribution was impossible (2026-07-06 voice audit §2).
    let agent: String?
    /// Session the line was spoken from — display name and reopen-ref. Carried
    /// through history so a replayed line still knows where it came from.
    let session: String?
    let sessionRef: String?
    var status: String? = nil
}

struct QueueStatusSnapshot: Encodable, Sendable {
    let playing: Bool
    let queued: Int
    let total: Int
    let items: [QueueStatusSnapshotItem]
    let paused: Bool
    let channelPaused: [String]
    let recentHistory: [QueueStatusHistorySnapshot]

    enum CodingKeys: String, CodingKey {
        case playing
        case queued
        case total
        case items
        case paused
        case channelPaused = "channel_paused"
        case recentHistory = "recent_history"
    }
}

struct QueueStatusSnapshotItem: Encodable, Sendable {
    let position: Int
    let status: String
    let id: String
    let voice: String
    let text: String
    let channel: String?
    let priority: Bool
    /// Drone category for the line (nil = Pulsar), so a pending thumbnail renders
    /// the right face. `voice` is a hardcoded "Pulsar" label and can't carry it.
    let agent: String?
    /// Session name the queued line will speak from (nil = unattributed).
    let session: String?
}

struct QueueStatusHistorySnapshot: Encodable, Sendable {
    let id: String
    let voice: String
    let text: String
    let channel: String?
    let timestamp: Double
    let duration: Double?
    let type: String
    let failed: Bool
    /// Session name the line was spoken from (nil = unattributed).
    let session: String?
    var status: String? = nil
}

/// Single-resume guard for a process-wait continuation. `Process.termination-
/// Handler` fires on a Foundation-owned thread (off the actor), and the cutoff
/// path may also try to finish, so the resume must be exactly-once and thread-
/// safe. A plain lock makes it so without blocking any cooperative-pool thread.
private final class ContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    var cont: CheckedContinuation<Void, Error>?

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed, let c = cont else { return }
        resumed = true
        cont = nil
        c.resume()
    }

    func resume(throwing error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed, let c = cont else { return }
        resumed = true
        cont = nil
        c.resume(throwing: error)
    }
}

// MARK: - Live-audio process registry (teardown-safe)

/// Synchronous teardown seam for playback owned by the queue actor.
final class LiveAudioPlayers: @unchecked Sendable {
    static let shared = LiveAudioPlayers()
    private let lock = NSLock()
    private var players: [ClockedAudioPlayer] = []
    func register(_ player: ClockedAudioPlayer) { lock.withLock { players.append(player) } }
    func unregister(_ player: ClockedAudioPlayer) { lock.withLock { players.removeAll { $0 === player } } }
    func setVolume(_ value: Double) { lock.withLock { players }.forEach { $0.setVolume(value) } }
    func terminateAll() {
        let audio = lock.withLock { let copy = players; players.removeAll(); return copy }
        audio.forEach { $0.stop() }
    }
}

// MARK: - AudioQueueActor

/// Serial audio playback queue. One utterance plays at a time on a player clock.
///
/// Entries with a cache-hit arrive with `audioURL` already set; cache-miss
/// entries arrive with `audioURL = nil`. The HTTP handler races a background
/// fetch and calls `markReady` / `markFailed` when it resolves, waking the
/// worker via a per-entry `CheckedContinuation`.
actor AudioQueueActor {

    var broadcaster: any SSEBroadcasterProtocol = NoOpBroadcaster()

    private(set) var history: [HistoryItem] = []
    private let maxHistory = 200

    private var queue: [AudioEntry] = []
    private var workerRunning = false

    /// Last moment playback made observable progress (a line started or
    /// finished). The stale-waiter purge is gated on this going quiet for a
    /// full staleness window — busy-and-draining never purges, wedged does.
    private var lastDrainProgressAt = Date()
    private var currentPlayer: ClockedAudioPlayer?
    private var playbackGeneration = 0
    private var currentEntry: AudioEntry?
    private var meetingRecorded = Set<String>()
    private let meetingTranscript: @Sendable (AudioEntry) -> Void
    init(meetingTranscript: @escaping @Sendable (AudioEntry) -> Void = { entry in
        DaemonAuth.appendSpeechRecord(text: entry.fullText.isEmpty ? entry.text : entry.fullText,
            rawCategory: entry.agentCategory, resolvedCategory: DroneRegistry.resolvedCategory(entry.agentCategory),
            coerced: false, voice: VoiceEngine.voice(forAgent: entry.agentCategory), id: entry.id, status: "muted (meeting)")
    }) { self.meetingTranscript = meetingTranscript }

    // Keyed by entry ID. Populated for nil-audioURL entries on enqueue;
    // resumed by markReady/markFailed.
    private var readyContinuations: [String: CheckedContinuation<Void, Never>] = [:]

    // Resolved URLs for entries whose fetch completed (possibly BEFORE the
    // worker dequeues/waits on them). The worker reads here both at dequeue
    // (pre-resolved pickup) and after its continuation resumes.
    private var resolvedURLs: [String: URL] = [:]

    // Ids whose fetch FAILED before/while the worker handles them. Mirrors
    // resolvedURLs for the failure case so a markFailed that fires before the
    // worker waits isn't a lost wakeup (worker would otherwise park 30s).
    private var failedIds: Set<String> = []

    /// Delete a synth temp AIFF for `id` (if any) and drop its resolved/failed
    /// bookkeeping, so an entry removed via ANY path — played, timed out, or
    /// swept as a stale waiter — never leaks its `say`-produced temp file to disk.
    /// The detached synth task writes into NSTemporaryDirectory and only ever
    /// registers the URL via `markReady`; without this, a URL that lands (or has
    /// already landed) in `resolvedURLs` for a dropped entry is never unlinked.
    /// Only removes files under NSTemporaryDirectory — a phrase-cache/history mp3
    /// that reached the queue via a resolved URL is never touched.
    private func discardResolved(id: String) {
        if let url = resolvedURLs.removeValue(forKey: id) {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).standardized.path
            if url.standardized.path.hasPrefix(tmpDir) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        failedIds.remove(id)
    }

    // MARK: - In-flight sub-agent drones

    /// One in-flight sub-agent: its drone category + the last time we heard from
    /// it (start, or any `--agent` line it spoke). `lastSeen` powers the staleness
    /// sweep so a dropped SubagentStop hook can't leave a ghost drone orbiting
    /// forever.
    private struct InFlightDrone {
        var category: String
        var lastSeen: Date
        /// The Claude Code session that spawned this sub-agent, if the hook
        /// supplied it. Used to session-scope claim-on-speak promotion so a
        /// `--agent` line from session A can't claim session B's generic drone.
        /// nil when the hook didn't carry a session_id — promotion then falls
        /// back to the old cross-session behaviour (best-effort).
        var sessionId: String?
        var sessionRef: String? = nil
    }

    /// Currently in-flight sub-agents, keyed by agentId. Populated by
    /// /subagent/start, refreshed by every tagged speak line, cleared by
    /// /subagent/stop or the staleness sweep.
    ///
    /// Mutations DON'T persist synchronously — a batch mutation (the sweep or
    /// deferred-removal flush touches many keys in a loop) would otherwise fire
    /// one blocking disk write per key. Instead each mutation marks the store
    /// dirty and schedules a single coalesced write; see `schedulePersist()`.
    private var inFlight: [String: InFlightDrone] = [:] {
        didSet { schedulePersist() }
    }

    /// Agent ids whose /subagent/stop arrived WHILE that drone was the active
    /// speaker (its line still playing/queued). Removal is deferred until the
    /// speech finishes so the user never sees a drone vanish mid-sentence; the
    /// worker fires `flushDeferredRemovals` when the queue drains, and the
    /// staleness sweep is the backstop if a flush is somehow missed.
    private var pendingRemoval: Set<String> = []

    // MARK: - In-flight persistence

    /// Codable mirror of an InFlightDrone for the on-disk store.
    private struct PersistedDrone: Codable {
        var category: String
        var lastSeen: Double  // timeIntervalSince1970 — the REAL lastSeen, never refreshed on load
        var sessionId: String?  // optional — absent in stores written by older builds
        var sessionRef: String? = nil
    }

    /// Test seam: when set, the in-flight store lives here instead of the real
    /// repo-cache `drones.json`. Lets a test suite persist/restore against a temp
    /// dir without ever touching the live daemon's store. nil in production — the
    /// app never sets it, so behaviour is byte-identical to before.
    var dronesStoreOverrideURL: URL?

    /// Durable store for the in-flight set, so a daemon relaunch/reload doesn't
    /// wipe the swarm (and orphan sub-agents from OTHER sessions whose later
    /// SubagentStop would no-op on a fresh daemon). Repo-cache-relative, matching
    /// the phrase/history stores — no sandbox container to reason about.
    private var dronesStoreURL: URL {
        dronesStoreOverrideURL
            ?? PulsarConfig.shared.cacheDir.appendingPathComponent("drones.json")
    }

    /// True while a coalesced persist is already scheduled, so a burst of
    /// mutations (the sweep / deferred-flush loop touches many keys) collapses
    /// to ONE write instead of one-per-key.
    private var persistScheduled = false

    /// Mark the store dirty and schedule a single coalesced write off the hot
    /// path. The actor hop means any run of synchronous mutations that happen
    /// before the scheduled task is next serviced share one write of the FINAL
    /// state — the per-key sweep/flush loops no longer each hit the disk.
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        Task { [weak self] in await self?.persistInFlight() }
    }

    /// Best-effort atomic write of `inFlight` to disk. The map is tiny, so the
    /// encode+write is cheap; any failure is swallowed so a bad write can never
    /// crash or block the actor. `.atomic` writes to a temp file and renames, so
    /// a crash mid-write can't leave a half-written `drones.json` that would fail
    /// to decode on the next restore. Clears the coalescing flag so the NEXT
    /// mutation schedules a fresh write of whatever state exists then.
    private func persistInFlight() {
        persistScheduled = false
        let snapshot = inFlight.mapValues {
            PersistedDrone(
                category: $0.category,
                lastSeen: $0.lastSeen.timeIntervalSince1970,
                sessionId: $0.sessionId, sessionRef: $0.sessionRef)
        }
        let url = dronesStoreURL
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Restore the in-flight set from disk. Preserves the REAL `lastSeen` for
    /// each drone (NOT refreshed to now) so the 1s sweeper immediately evicts any
    /// drone that has aged past `droneStaleAfter` while the app was closed — the
    /// self-healing property the restart path depends on. Best-effort: a missing
    /// or corrupt store leaves `inFlight` empty. The assignment schedules one
    /// coalesced write of the just-restored state — cheap, and it re-normalises
    /// the file to atomic form.
    func restoreInFlight() {
        guard let data = try? Data(contentsOf: dronesStoreURL),
              let snapshot = try? JSONDecoder().decode([String: PersistedDrone].self, from: data)
        else { return }
        // Normalise on the way IN. This path assigns `inFlight` directly, so it
        // bypasses both the /subagent/start degrade and `addInFlightDrone`'s own
        // guard — a store written by an older build (or hand-edited) could
        // otherwise restore a "pulsar" entry and put a second centre back in the
        // orbit on every launch, surviving restarts.
        inFlight = snapshot.mapValues {
            InFlightDrone(
                category: Self.normalisedCategory($0.category),
                lastSeen: Date(timeIntervalSince1970: $0.lastSeen),
                sessionId: $0.sessionId, sessionRef: $0.sessionRef)
        }
        NSLog("[AudioQueue] ♻️ restored \(inFlight.count) in-flight drone(s) from disk")
    }

    /// An in-flight drone is evicted if nothing has refreshed it within this
    /// window. This is ONLY a backstop for a lost SubagentStop hook — the normal
    /// removal path is /subagent/stop, which fires reliably on completion.
    ///
    /// `lastSeen` is now refreshed ONLY by /subagent/start (spawn) and by an
    /// id-scoped `touchInFlightDrone` — NOT by speech. A speaking `--agent <cat>`
    /// line carries only a category, not a per-agent id, so the old category-wide
    /// refresh kept a GHOST (a drone whose Stop was lost) immortal for as long as
    /// any live sibling of the same category kept speaking. With that refresh
    /// removed, the backstop no longer needs to cover a silent long-runner via
    /// speech, so the backstop only needs to outlast a real sub-agent's lifetime.
    /// 30 min: a genuinely dropped Stop self-heals within the half hour, while a
    /// long-running sub-agent keeps its drone (and its portrait on the board —
    /// the operator watches those) for the full duration instead of vanishing at
    /// 10 min. Also keeps the parent session reading "working" via hasDrones for
    /// the whole run rather than false-healing to paused mid-work.
    static let droneStaleAfter: TimeInterval = 1800

    /// Record a newly-spawned sub-agent as in-flight under its drone category.
    ///
    /// Re-registration safety: an id that re-registers (a duplicate
    /// SubagentStart, or a start racing a not-yet-flushed stop) clears any
    /// PENDING removal for it — otherwise the next `flushDeferredRemovals`
    /// would evict a drone that is demonstrably alive again.
    ///
    /// Label preservation: a double-start for an EXISTING id must not clobber a
    /// category the drone earned by speaking (`promoteInFlightDrone`). We only
    /// overwrite the category when the incoming one is more specific — i.e. the
    /// existing category is still generic (atlas/unknown). A generic incoming
    /// category never demotes a promoted label. `lastSeen` is always refreshed
    /// (the drone is genuinely live right now).
    ///
    /// Twin guard: an uncategorisable agent must land on a category that OWNS
    /// its own portrait, because the swarm renders one head per category and a
    /// category without art has to borrow someone else's — which puts two
    /// pixel-identical faces on the panel the moment the lender is also in
    /// flight. That is exactly what "unknown" did: it borrowed Pulsar's frames
    /// (two Pulsars), was repointed at Atlas's, and then twinned Atlas instead
    /// (screenshot-confirmed 2026-08-21, live set `{3× atlas, 1× unknown}`
    /// rendering as Pulsar + two identical Atlases).
    ///
    /// So the generic bucket IS Atlas — the generalist, which is what an
    /// untyped agent is, and which the HTTP layer already degrades every
    /// unrecognised category to. One identity, one face, no twin possible.
    /// "pulsar" normalises here too (a sub-agent must never render a second
    /// centre), as does "unknown" itself — the hook still emits it (see
    /// scripts/subagent-start.sh) and old persisted stores still hold it, and
    /// both funnel through here. Atlas stays claimable by
    /// `promoteInFlightDrone` if the agent later speaks under a real drone tag.
    static func normalisedCategory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
        return (trimmed.isEmpty || trimmed == "pulsar" || trimmed == "unknown") ? "atlas" : trimmed
    }

    func addInFlightDrone(id: String, category: String, sessionId: String? = nil, sessionRef: String? = nil) {
        pendingRemoval.remove(id)
        let category = Self.normalisedCategory(category)
        if let existing = inFlight[id] {
            let existingIsGeneric = existing.category == "atlas" || existing.category == "unknown"
            let category = existingIsGeneric ? category : existing.category
            // Keep a session_id once known — a re-register that omits it (older
            // hook, dropped field) must not blank an id we can still scope by.
            let session = sessionId ?? existing.sessionId
            inFlight[id] = InFlightDrone(category: category, lastSeen: Date(), sessionId: session, sessionRef: sessionRef ?? existing.sessionRef)
        } else {
            inFlight[id] = InFlightDrone(category: category, lastSeen: Date(), sessionId: sessionId, sessionRef: sessionRef)
        }
    }

    /// Remove a finished sub-agent from the in-flight set — UNLESS that drone is
    /// the current active speaker (its `--agent` line is still playing or queued),
    /// in which case removal is DEFERRED until the speech finishes so the user
    /// never sees a drone disappear mid-sentence. Returns true if the drone was
    /// removed now (caller re-broadcasts); false if the removal was deferred
    /// (broadcast happens later, when `flushDeferredRemovals` fires).
    ///
    /// Targeted, not a blanket linger: only a drone whose category matches a
    /// playing/queued line is held back. A deferred removal can't leak — it fires
    /// when the queue drains (worker → `flushDeferredRemovals`), and the staleness
    /// sweep is a hard backstop (a pending id ages out on its real `lastSeen`).
    @discardableResult
    func removeInFlightDrone(id: String, sessionRef: String? = nil) -> Bool {
        if let sessionRef, inFlight[id] != nil { inFlight[id]?.sessionRef = sessionRef }
        guard inFlight[id] != nil else {
            pendingRemoval.remove(id)
            return false
        }
        if isDroneSpeaking(id: id) {
            pendingRemoval.insert(id)
            NSLog("[AudioQueue] ⏸ deferred removal of drone \(id) — its line is still speaking")
            return false
        }
        inFlight.removeValue(forKey: id)
        pendingRemoval.remove(id)
        return true
    }

    /// True if the drone `id`'s category is the currently-playing line's category
    /// OR matches any still-queued line — i.e. its speech is live or imminent, so
    /// removing it now would cut the drone off mid-sentence.
    private func isDroneSpeaking(id: String) -> Bool {
        guard let category = inFlight[id]?.category else { return false }
        if currentEntry?.agentCategory == category { return true }
        return queue.contains { $0.agentCategory == category }
    }

    /// Fire any deferred drone removals whose speech has now ended. Called by the
    /// worker when the queue drains. Returns the post-flush snapshot ONLY when
    /// something was actually removed (so the caller can re-broadcast); nil when
    /// nothing was pending or nothing became flushable.
    func flushDeferredRemovals() -> [String: String]? {
        guard !pendingRemoval.isEmpty else { return nil }
        var removedAny = false
        for id in pendingRemoval {  // Set is a value type — iterating a stable copy while mutating is safe
            // Only flush ids that are no longer speaking — a fresh line for the
            // same category may have arrived after the stop, so re-check.
            if inFlight[id] == nil {
                pendingRemoval.remove(id)
                continue
            }
            if !isDroneSpeaking(id: id) {
                inFlight.removeValue(forKey: id)
                pendingRemoval.remove(id)
                removedAny = true
                NSLog("[AudioQueue] ▶︎ flushed deferred removal of drone \(id) — speech ended")
            }
        }
        return removedAny ? inFlight.mapValues(\.category) : nil
    }

    /// Refresh an in-flight drone's `lastSeen` by agentId — so an actively
    /// narrating drone is never swept. No-op if the id isn't tracked (start is
    /// the only spawn path; a tagged line never resurrects a drone).
    func touchInFlightDrone(id: String) {
        guard inFlight[id] != nil else { return }
        inFlight[id]?.lastSeen = Date()
    }

    /// Claim-on-speak promotion. A sub-agent can only reveal its true drone
    /// category by SPEAKING (`say.sh --agent X`) — the SubagentStart hook carries
    /// only `agent_type`, so every generic worker registers as `atlas`/`unknown`.
    /// When such a line arrives, promote ONE generic in-flight drone's PRESENCE to
    /// category X so the orbiting swarm shows the real character, not a wall of
    /// identical atlases.
    ///
    /// Returns true when presence is consistent with X afterwards — either a drone
    /// of category X already existed (no dupe made) or one was promoted — so the
    /// caller knows whether to re-broadcast. Returns false when nothing changed
    /// (empty/"pulsar" category, or no generic drone available to claim).
    ///
    /// At most ONE promotion per call (the "claim"); prefers the most-recently-
    /// registered generic drone (largest `lastSeen`), matching the intuition that
    /// the newest just-spawned worker is the one now speaking.
    func promoteInFlightDrone(toCategory category: String, sessionId: String? = nil) -> Bool {
        let trimmed = category.trimmingCharacters(in: .whitespaces).lowercased()
        // The centre (Pulsar) and an empty tag are never orbit drones — nothing
        // to promote.
        guard !trimmed.isEmpty, trimmed != "pulsar" else { return false }

        // Already correctly labelled somewhere in the swarm → presence consistent,
        // no dupe, nothing mutated → return false so the caller skips the broadcast.
        if inFlight.contains(where: { $0.value.category == trimmed }) {
            return false
        }

        // Session-scoped claim: a `--agent X` line runs INSIDE one sub-agent, so
        // the drone it's claiming should be a generic one from the SAME session.
        // Prefer that; only fall back to a cross-session generic when the session
        // is unknown or has no generic drone left. This stops session A's line
        // from stealing session B's atlas. Within a candidate set, still take the
        // most-recently-registered (largest lastSeen) — the newest just-spawned
        // worker is the likeliest speaker.
        func newestGeneric(_ pred: (InFlightDrone) -> Bool) -> String? {
            inFlight
                .filter { ($0.value.category == "atlas" || $0.value.category == "unknown") && pred($0.value) }
                .max(by: { $0.value.lastSeen < $1.value.lastSeen })?
                .key
        }

        let id: String?
        if let sessionId, !sessionId.isEmpty {
            // Same-session first; cross-session (incl. session-less drones) only
            // if the speaking session has no generic of its own.
            id = newestGeneric { $0.sessionId == sessionId } ?? newestGeneric { _ in true }
        } else {
            id = newestGeneric { _ in true }
        }
        guard let id else { return false }

        inFlight[id]?.category = trimmed
        NSLog("[AudioQueue] 🎭 promoted drone \(id) → \(trimmed) (claim-on-speak\(sessionId.map { ", session \($0.prefix(8))" } ?? ""))")
        return true
    }

    // NOTE: the old `touchInFlightDrones(category:)` — a category-wide `lastSeen`
    // refresh driven by every `/speak --agent <cat>` line — was REMOVED. It made
    // a ghost drone (one whose SubagentStop was lost) immortal: any live sibling
    // of the same category speaking kept refreshing the ghost too, so it never
    // aged out. A speaking line carries only a category, not a per-agent id, so
    // there is no reliable way to id-scope it. Drone liveness now rests solely on
    // a reliable SubagentStop plus the shorter `droneStaleAfter` backstop sweep.

    /// Snapshot of the current in-flight drones (agentId → category).
    func inFlightDronesSnapshot() -> [String: String] {
        inFlight.mapValues(\.category)
    }

    /// One in-flight drone with its owning session, for session-grouped views.
    struct InFlightDroneInfo: Sendable {
        let agentId: String
        let category: String
        let sessionId: String?
        let sessionRef: String?
    }

    /// Detailed snapshot carrying each drone's session id — used by the session
    /// grouping payload to nest drones under their parent session. The lossy
    /// `inFlightDronesSnapshot()` above is preserved for callers that only need
    /// agentId→category.
    func inFlightDronesDetailedSnapshot() -> [InFlightDroneInfo] {
        inFlight.map { InFlightDroneInfo(agentId: $0.key, category: $0.value.category, sessionId: $0.value.sessionId, sessionRef: $0.value.sessionRef) }
    }

    // MARK: - Test seams (in-flight)
    //
    // These exist ONLY to let the test suite drive the drone lifecycle without
    // spinning up the real audio worker (which spawns `afplay`/`say`). They are
    // never called by the app. Kept `internal` so `@testable import` reaches them.

    /// Force a "currently speaking" category so `isDroneSpeaking` reports live —
    /// the same signal a playing `--agent <cat>` line gives, without playback.
    func _test_setSpeakingCategory(_ category: String?) {
        currentEntry = category.map {
            AudioEntry(
                id: "test-current", text: "", voiceId: "", voiceLabel: "",
                createdAt: Date(), channel: nil, priority: false, fullText: "",
                isReplay: false, agentCategory: $0)
        }
    }

    /// Enqueue a bare marker entry carrying only an agentCategory, so a
    /// still-queued same-category line keeps a drone "speaking" for deferral tests.
    func _test_appendQueuedCategory(_ category: String) {
        queue.append(AudioEntry(
            id: "test-queued-\(category)-\(queue.count)", text: "", voiceId: "",
            voiceLabel: "", createdAt: Date(), channel: nil, priority: false,
            fullText: "", isReplay: false, agentCategory: category))
    }

    /// The lastSeen for an id, for asserting restore/round-trip fidelity.
    func _test_lastSeen(id: String) -> Date? { inFlight[id]?.lastSeen }

    /// Current waiting-queue depth, for asserting `muteNow` drops queued lines.
    func _test_queueDepth() -> Int { queue.count }

    /// Waiting-queue ids in order, for asserting the priority-lane ordering.
    func _test_queueIds() -> [String] { queue.map(\.id) }

    /// Age the drain-progress marker so purge tests can simulate a QUIET/WEDGED
    /// queue (no line started or finished for `seconds`). Without this the purge
    /// is gated off — a busy, draining queue never expires its waiters.
    func _test_ageDrainProgress(seconds: TimeInterval) {
        lastDrainProgressAt = Date().addingTimeInterval(-seconds)
    }

    /// Seconds since playback last made progress. Lets a test assert that
    /// `resumeAfterUnmute` re-stamps the marker — the guard that stops a long
    /// mute's own purge from deleting the lines the resume just re-armed.
    func _test_drainProgressAge() -> TimeInterval {
        Date().timeIntervalSince(lastDrainProgressAt)
    }

    /// Test seam: the exact enqueue insertion + purge path WITHOUT starting the
    /// playback worker (ordering asserts must not race a consuming worker).
    /// Preserves the entry's `enqueuedAt` so purge-ceiling tests can age entries.
    func _test_enqueue(_ entry: AudioEntry) {
        purgeStaleWaiters()
        insert(entry)
    }

    /// Whether an id is currently marked pending-removal (deferred).
    func _test_isPending(id: String) -> Bool { pendingRemoval.contains(id) }

    /// Test seam: drive `playEntry`'s entry-mute gate on an ALREADY-DEQUEUED
    /// line — the case a mute during the fetch wait produces. Muted, the gate
    /// re-inserts and returns before any process is spawned; the guard makes an
    /// accidental unmuted call an inert no-op rather than a live `say`.
    func _test_playEntryWhileMuted(_ entry: AudioEntry) async {
        guard PulsarConfig.shared.isMuted else { return }
        await playEntry(entry)
    }

    /// Point the drone persistence store at a test-owned URL (actor-isolated set).
    func setDronesStoreOverride(_ url: URL?) { dronesStoreOverrideURL = url }

    /// Synchronously flush the in-flight set to disk, bypassing the coalesced
    /// `schedulePersist` timing so a test can restore immediately afterwards
    /// without racing the scheduled write. Writes the exact same format.
    func flushPersistForTests() { persistInFlight() }

    /// Evict any in-flight drone not seen within `droneStaleAfter`. Returns the
    /// post-sweep snapshot ONLY when something was evicted (so the caller can
    /// re-broadcast); nil when nothing changed (no needless broadcast).
    func sweepStaleDrones(now: Date = Date()) -> [String: String]? {
        let stale = inFlight.filter { now.timeIntervalSince($0.value.lastSeen) > Self.droneStaleAfter }
        guard !stale.isEmpty else { return nil }
        // Idempotent removal: only broadcast when a drone was ACTUALLY present
        // and removed this call. The 1Hz sweep and the worker's
        // flushDeferredRemovals can target overlapping ids; if a flush already
        // removed one, `removeValue` returns nil here and we must NOT re-broadcast
        // an identical set (the double broadcast is what flickers the fade).
        var removedAny = false
        for id in stale.keys {
            if inFlight.removeValue(forKey: id) != nil {
                removedAny = true
                NSLog("[AudioQueue] 🫥 swept stale drone \(id) (no Stop within \(Int(Self.droneStaleAfter))s)")
            }
            pendingRemoval.remove(id)  // backstop: a pending id that ages out is cleared here too
        }
        return removedAny ? inFlight.mapValues(\.category) : nil
    }

    // MARK: - Public API

    /// Maximum number of entries allowed to wait behind the currently-playing
    /// one. A burst of lines (e.g. a roll call of sub-agents) should all queue
    /// and play in order, so this is generous — only a genuinely huge backlog
    /// is refused.
    static let maxWaitingDepth = 50

    /// A WAITING entry older than this (never the currently-playing one) is a
    /// never-said straggler — purged so a backed-up queue self-clears and new
    /// lines always get in.
    static let staleWaiterSeconds: TimeInterval = 60

    /// A PRIORITY waiter gets a longer leash before the purge takes it — the
    /// orchestrator's spawn/collect beats and genuine user-blockers should
    /// survive a drone-chatter backlog (a 60s tail-drop is right for drones,
    /// wrong for the conductor) — but NOT immunity, so a wedged queue still
    /// self-clears. (2026-07-06 voice audit §4.)
    static let priorityStaleWaiterSeconds: TimeInterval = 180

    /// Add an entry to the queue. Returns queue depth after insertion, or
    /// nil if the queue was full and the entry was dropped.
    ///
    /// A `priority` entry JUMPS the queue: it inserts after the last queued
    /// priority entry (stable order within the priority class) rather than
    /// appending — making the long-documented `--priority` flag actually true.
    /// Never touches `currentEntry`; a playing line is never pre-empted.
    func enqueue(_ entry: AudioEntry) -> Int? {
        if PulsarConfig.shared.isMeetingMuted {
            Task { await recordMeetingMuted(entry) }
            return nil
        }
        // Self-clear before the cap check: drop any waiting entries that have
        // sat unplayed too long, so a stuck/backed-up queue never permanently
        // blocks future lines.
        purgeStaleWaiters()

        if queue.count >= Self.maxWaitingDepth {
            NSLog("[AudioQueue] ✋ dropped '\(entry.text.prefix(60))' — busy (waiting=\(queue.count))")
            return nil
        }
        var stamped = entry
        stamped.enqueuedAt = Date()
        insert(stamped)
        if !workerRunning {
            workerRunning = true
            Task { await runWorker() }
        }
        return queue.count
    }

    /// Insertion core shared by `enqueue` and the test seam — ONE code path for
    /// the priority-lane ordering. Priority inserts after the last queued
    /// priority entry (stable within the class); normal appends.
    private func insert(_ stamped: AudioEntry) {
        if stamped.priority {
            let insertAt = queue.lastIndex(where: { $0.priority }).map { $0 + 1 } ?? 0
            queue.insert(stamped, at: insertAt)
        } else {
            queue.append(stamped)
        }
    }

    /// Drop WAITING entries whose `enqueuedAt` is older than their staleness
    /// ceiling (60s normal, 180s priority). Only touches `queue` (waiters) —
    /// never `currentEntry` (the line actually playing). Returns the number
    /// purged. Every victim is logged BY NAME (id + agent + text prefix) — a
    /// bare count made drops undiagnosable (2026-07-06 voice audit §4).
    @discardableResult
    private func purgeStaleWaiters(now: Date = Date()) -> Int {
        // BUSY ≠ WEDGED (2026-07-30, the roll-call bug): a queue that is actively
        // playing and completing lines is healthy — its waiters are in line, not
        // stragglers, and purging them by wall-clock age silently ate the tail of
        // any multi-drone burst longer than ~60s of speech (a nine-voice sound-off
        // lost everything after line five). Staleness may only fire when playback
        // has stopped MAKING PROGRESS: no line has started or finished for a full
        // staleness window. A wedged queue (hung synthesis, stuck completion)
        // still self-clears exactly as before — that is the case the purge exists
        // for — but a busy one now drains every line it accepted.
        if now.timeIntervalSince(lastDrainProgressAt) <= Self.staleWaiterSeconds {
            return 0
        }
        var dropped: [AudioEntry] = []
        queue.removeAll { entry in
            let ceiling = entry.priority
                ? Self.priorityStaleWaiterSeconds : Self.staleWaiterSeconds
            let stale = now.timeIntervalSince(entry.enqueuedAt) > ceiling
            if stale { dropped.append(entry) }
            return stale
        }
        let purged = dropped.count
        if purged > 0 {
            // Drop each straggler's resolved/failed bookkeeping and unlink any
            // synth temp AIFF it already produced, so a purged waiter never
            // leaks its `say` output to disk. A late markReady for one of these
            // ids self-cleans there too (the id is no longer a live waiter).
            for entry in dropped {
                readyContinuations.removeValue(forKey: entry.id)
                discardResolved(id: entry.id)
                NSLog("[AudioQueue] 🧹 purged stale waiter \(entry.id.prefix(8)) agent=\(entry.agentCategory ?? "pulsar")\(entry.priority ? " PRIORITY" : "") '\(entry.text.prefix(60))'")
            }
            NSLog("[AudioQueue] 🧹 purged \(purged) stale waiter(s)")
        }
        return purged
    }

    /// Called by the background TTS fetch task when audio is ready.
    func markReady(id: String, url: URL) {
        // The synth task can land AFTER the worker already dropped this entry
        // (timed out, or swept as a stale waiter). If the id is no longer a
        // live waiter and isn't the currently-playing entry, its temp AIFF is
        // an orphan — unlink it now instead of storing it in resolvedURLs where
        // nothing would ever delete it. This is the disk-leak-per-line fix.
        let isLiveWaiter = readyContinuations[id] != nil || queue.contains(where: { $0.id == id })
        let isPlaying = currentEntry?.id == id
        guard isLiveWaiter || isPlaying else {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).standardized.path
            if url.standardized.path.hasPrefix(tmpDir) {
                try? FileManager.default.removeItem(at: url)
            }
            NSLog("[AudioQueue] 🧹 markReady \(id) for a dropped entry — orphan AIFF unlinked")
            return
        }
        resolvedURLs[id] = url
        let waiting = readyContinuations[id] != nil
        readyContinuations[id]?.resume()
        readyContinuations.removeValue(forKey: id)
        NSLog("[AudioQueue] ✅ markReady \(id) (worker \(waiting ? "WAS waiting — resumed" : "not yet waiting — stored"))")
    }

    /// Called by the background TTS fetch task on failure.
    func markFailed(id: String) {
        let waiting = readyContinuations[id] != nil
        failedIds.insert(id)
        readyContinuations[id]?.resume()
        readyContinuations.removeValue(forKey: id)
        NSLog("[AudioQueue] ❌ markFailed \(id) (worker \(waiting ? "WAS waiting — resumed" : "not yet waiting — flagged"))")
    }

    func stopCurrent() {
        currentPlayer?.stop()
        playbackGeneration += 1
    }

    /// Stop speaking NOW and discard everything waiting.
    ///
    /// Distinct from mute, which is a PAUSE — muted lines are held and play on
    /// unmute. This is the "shut up" control, and it had no route at all: /stop,
    /// /skip, /flush, /clear and /cancel were all 404, so once a long line or a
    /// backlog was in flight there was no way to interrupt it short of killing the
    /// app. Returns how many were dropped so the caller can say what happened.
    @discardableResult
    func stopAndClear() -> Int {
        let dropped = queue.count
        queue.removeAll()
        currentPlayer?.stop()
        playbackGeneration += 1
        for (id, cont) in readyContinuations {
            cont.resume()
            readyContinuations.removeValue(forKey: id)
        }
        NSLog("[AudioQueue] ⏹ stop — current line killed, \(dropped) queued line(s) dropped")
        return dropped
    }

    /// Stop the player synchronously. The generation invalidates pending start
    /// work; queued lines remain held until unmute.
    func muteNow() {
        currentPlayer?.stop()
        playbackGeneration += 1
        // MUTE IS PAUSE, NOT DESTRUCTION (2026-07-30): queued lines are HELD,
        // not dropped — the worker pauses on its next iteration and
        // resumeAfterUnmute() re-arms it. This is what makes the daemon safe to
        // share between parallel Claude sessions: one session's brief
        // mute/unmute dance no longer vaporises another session's queued run
        // (the second roll-call killer, after the stale-purge tail-drop). A
        // LONG mute still self-clears: no drain progress while paused, so once
        // quiet exceeds the staleness window the progress-gated purge takes the
        // aged waiters on the next enqueue — unmute after lunch does not replay
        // a stale backlog.
        if !queue.isEmpty {
            NSLog("[AudioQueue] 🔇 muteNow — killed current playback; \(queue.count) queued line(s) HELD for unmute")
        } else {
            NSLog("[AudioQueue] 🔇 muteNow — killed current playback")
        }
    }

    /// Consume meeting-muted lines into text history. Never synthesize or replay them later.
    func recordMeetingMuted(_ entry: AudioEntry) async {
        guard meetingRecorded.insert(entry.id).inserted else { return }
        var item = recordHistory(entry: entry, duration: nil, failed: false)
        item.status = "muted (meeting)"
        if let index = history.lastIndex(where: { $0.id == entry.id }) { history[index].status = item.status }
        meetingTranscript(entry)
        if meetingRecorded.count > maxHistory * 2 { meetingRecorded = Set(history.map(\.id)) }
        var payload = historyPayload(for: item, type: "speak"); payload["status"] = item.status
        await broadcaster.broadcast(event: "history_update", json: jsonString(payload))
    }
    func muteForMeeting() async {
        guard PulsarConfig.shared.isMeetingMuted else { return }
        let player = currentPlayer
        player?.fadeOut()
        let pending = queue; queue.removeAll()
        if let currentEntry { await recordMeetingMuted(currentEntry) }
        for entry in pending { discardResolved(id: entry.id); await recordMeetingMuted(entry) }
        // Wake an in-flight synthesis wait so it can retire without holding the worker.
        for (id, continuation) in readyContinuations { readyContinuations.removeValue(forKey: id); continuation.resume() }
        if player != nil { try? await SafeSleep.sleep(.milliseconds(150)) }
        player?.stop()
        // Invalidate work that was probing or waiting before the meeting arrived.
        playbackGeneration += 1
    }

    /// Re-arm the worker after an unmute if lines were held through the mute.
    func resumeAfterUnmute() {
        guard !queue.isEmpty, !workerRunning else { return }
        // Re-stamp drain progress BEFORE re-arming. A pause makes no progress by
        // definition, so a mute longer than the staleness window would otherwise
        // leave the progress gate wide open and the worker's first-iteration purge
        // would delete the very lines this function exists to resume (found by
        // adversarial review the same day the hold was added: "resuming 9 held
        // line(s)" immediately followed by 9 purges). Unmuting IS the resumption
        // of progress — the clock starts here.
        lastDrainProgressAt = Date()
        NSLog("[AudioQueue] 🔊 unmute — resuming \(queue.count) held line(s)")
        workerRunning = true
        Task { await self.runWorker() }
    }

    func setBroadcaster(_ broadcaster: any SSEBroadcasterProtocol) {
        self.broadcaster = broadcaster
    }

    func historyItems(limit: Int, offset: Int = 0, channel: String? = nil) -> [HistoryItem] {
        let filtered = channel.map { name in
            history.filter { $0.channel == name }
        } ?? history
        let reversed = Array(filtered.reversed())
        guard offset < reversed.count else { return [] }
        let end = min(offset + limit, reversed.count)
        return Array(reversed[offset..<end])
    }

    func statusSnapshot(limit: Int = 20, channel: String? = nil) -> QueueStatusSnapshot {
        var items: [QueueStatusSnapshotItem] = []

        if let currentEntry, channel == nil || currentEntry.channel == channel {
            items.append(QueueStatusSnapshotItem(
                position: 0,
                status: "playing",
                id: currentEntry.id,
                voice: currentEntry.voiceLabel,
                text: currentEntry.text,
                channel: currentEntry.channel,
                priority: currentEntry.priority,
                agent: currentEntry.agentCategory,
                session: currentEntry.sessionName
            ))
        }

        for (index, entry) in queue.enumerated() {
            if channel != nil, entry.channel != channel {
                continue
            }
            let isReady = entry.audioURL != nil || resolvedURLs[entry.id] != nil
            items.append(QueueStatusSnapshotItem(
                position: index + 1,
                status: isReady ? "queued" : "pending",
                id: entry.id,
                voice: entry.voiceLabel,
                text: entry.text,
                channel: entry.channel,
                priority: entry.priority,
                agent: entry.agentCategory,
                session: entry.sessionName
            ))
        }

        let recentHistory = historyItems(limit: limit, channel: channel).map {
            QueueStatusHistorySnapshot(
                id: $0.id,
                voice: $0.voice,
                text: $0.text,
                channel: $0.channel,
                timestamp: $0.timestamp.timeIntervalSince1970,
                duration: $0.duration,
                type: "speak",
                failed: $0.failed,
                session: $0.session,
                status: $0.status
            )
        }

        return QueueStatusSnapshot(
            playing: currentEntry != nil,
            queued: queue.count,
            total: items.count,
            items: items,
            // A muted daemon is PAUSED, not idle and not wedged: the worker has
            // parked and its waiters are held for unmute. Hardcoding false made
            // `playing:false, queued:9, paused:false` — indistinguishable from a
            // wedge, so no client (or hook) could tell "busy" from "paused"
            // (Sentinel C1 #6). `channel_paused` stays empty: there is no
            // per-channel pause, and inventing one would be a lie of a
            // different shape.
            paused: PulsarConfig.shared.isMuted,
            channelPaused: [],
            recentHistory: recentHistory
        )
    }

    // MARK: - Worker

    /// Maximum time the worker will wait for a background fetch before giving
    /// up on an entry and moving on. Without this, a hung URLSession call
    /// wedges the entire queue — and because `/speak` spawns a fetch eagerly,
    /// every subsequent enqueue burns ElevenLabs quota for audio nobody hears.
    static let fetchWaitTimeoutSeconds: UInt64 = 30

    /// Breath between consecutive lines so a roll call sounds like a conversation
    /// with pauses, not a run-on. Applied BETWEEN lines only — never before the
    /// first, never when nothing follows.
    static let interLineGapSeconds: Double = 1.0

    private func runWorker() async {
        NSLog("[AudioQueue] 🔁 runWorker START (queue=\(queue.count))")
        var firstLine = true
        while !queue.isEmpty {
            // PAUSE while muted — do not drain-and-drop. Held lines survive a
            // transient mute; resumeAfterUnmute() (or any new enqueue) re-arms.
            if PulsarConfig.shared.isMuted {
                NSLog("[AudioQueue] ⏸ worker pausing — muted, \(queue.count) line(s) held")
                workerRunning = false
                return
            }

            // Sweep stale waiters each iteration so a straggler can't sit forever
            // when nothing new is being enqueued to trigger the enqueue-time purge.
            purgeStaleWaiters()
            guard !queue.isEmpty else { break }

            // A clear ~1s breath BETWEEN lines (not before the first).
            if !firstLine {
                try? await SafeSleep.sleep(nanoseconds: UInt64(Self.interLineGapSeconds * 1_000_000_000))
            }
            firstLine = false

            var entry = queue.removeFirst()
            currentEntry = entry
            let entryGeneration = playbackGeneration

            // Resolution may have raced ahead of us — pick up a URL (or a failure)
            // that landed BEFORE we dequeued this entry. This is the common case
            // in a burst: every later entry resolves while line 1 plays, long
            // before the worker reaches it.
            if entry.audioURL == nil, !entry.fetchFailed {
                if let pre = resolvedURLs.removeValue(forKey: entry.id) {
                    entry.audioURL = pre
                } else if failedIds.remove(entry.id) != nil {
                    entry.fetchFailed = true
                }
            }

            let source: String
            if entry.audioURL != nil {
                source = entry.fetchFailed ? "fetchFailed" : "pre-resolved/cached"
            } else {
                source = "nil — awaiting fetch"
            }
            NSLog("[AudioQueue] ⬇️ dequeue \(entry.id) '\(entry.text.prefix(40))' audioURL=\(source) remaining=\(queue.count)")
            lastDrainProgressAt = Date()

            // Wait for the fetch ONLY if the URL still isn't available and the
            // fetch hasn't already failed. Race-free: the pre-resolved/pre-failed
            // pickup above and this registration run in the SAME synchronous
            // actor region (no await between them), so a markReady/markFailed
            // can't slip in unseen between the check and the wait.
            if entry.audioURL == nil && !entry.fetchFailed {
                let entryId = entry.id
                NSLog("[AudioQueue] ⏳ \(entryId) not yet resolved — waiting for fetch")
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    readyContinuations[entryId] = cont
                    // Watchdog: if no markReady/markFailed arrives in
                    // `fetchWaitTimeoutSeconds`, resume the continuation
                    // ourselves and skip this entry.
                    Task { [weak self] in
                        try? await SafeSleep.sleep(nanoseconds: Self.fetchWaitTimeoutSeconds * 1_000_000_000)
                        await self?.timeoutEntry(id: entryId)
                    }
                }
                // Continuation resumed (markReady, markFailed, or watchdog) —
                // read whichever outcome landed.
                if let url = resolvedURLs.removeValue(forKey: entry.id) {
                    entry.audioURL = url
                } else {
                    failedIds.remove(entry.id)
                    entry.fetchFailed = true
                }
                NSLog("[AudioQueue] ▶️resume \(entryId) → \(entry.audioURL != nil ? "have URL, playing" : "no URL, native fallback")")
            }

            if entryGeneration == playbackGeneration { await playEntry(entry) }
            currentEntry = nil

            // After EACH line finishes, fire any deferred drone removals whose
            // speech has now ended. Tying this to per-line completion (not just a
            // fully-empty queue) matters in a live session: Pulsar speaks every
            // turn, so the queue may never truly empty — a deferred drone whose
            // own category has no further queued line must still be released here,
            // or continuous other traffic would starve it until the 600s sweep.
            // `flushDeferredRemovals` re-checks isDroneSpeaking per pending id, so
            // a drone with a still-queued same-category line correctly stays.
            if let trimmed = flushDeferredRemovals() {
                let json = (try? JSONSerialization.data(withJSONObject: ["drones": trimmed]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? "{\"drones\":{}}"
                await broadcaster.broadcast(event: "drones_in_flight", json: json)
            }

            NSLog("[AudioQueue] ⏹ done \(entry.id); \(queue.count) waiting")
            lastDrainProgressAt = Date()
        }
        currentEntry = nil
        // Clear the running flag LAST, then re-check: an enqueue that raced in
        // after the `while` test saw workerRunning==true and did NOT spawn a new
        // worker, so its entry would sit unplayed forever. Re-arm if so. (This is
        // the lost-worker race that stalls a burst with entries still queued.)
        workerRunning = false
        if !queue.isEmpty {
            NSLog("[AudioQueue] ♻️ runWorker re-arming — \(queue.count) enqueued during shutdown")
            workerRunning = true
            await runWorker()
            return
        }
        NSLog("[AudioQueue] 🔚 runWorker END (queue empty)")
    }

    /// Watchdog: if a fetch never reports back, free the worker.
    /// Idempotent — safe if markReady/markFailed already cleared the entry.
    func timeoutEntry(id: String) {
        guard let cont = readyContinuations.removeValue(forKey: id) else { return }
        NSLog("[AudioQueue] ⏱ fetch timeout for \(id) after \(Self.fetchWaitTimeoutSeconds)s — skipping")
        // The worker resumes into its no-URL fallback and drops this entry; if a
        // synth URL had already raced into resolvedURLs it would otherwise leak,
        // so unlink it here. A synth that lands LATER self-cleans in markReady
        // (the id is no longer a live waiter once the worker moves past it).
        cont.resume()
        // Note: the resumed worker consumes resolvedURLs[id] itself when a URL is
        // present (it plays that entry). discardResolved only fires if the URL is
        // still unclaimed after the worker's synchronous post-resume read — which
        // can't interleave here (this runs before resume returns to the worker).
    }

    // MARK: - Playback


    /// Mute-gate for a line that is already OUT of the queue: hold it instead of
    /// destroying it. Returns true when the entry was held and the caller must
    /// stop.
    ///
    /// A line reaches `playEntry` having been dequeued — commonly after sitting
    /// in the up-to-30s fetch wait. The old gate DROPPED it (unlinked its AIFF,
    /// no history, no trace), which contradicts the mute-is-pause contract
    /// `muteNow` promises for every OTHER queued line: an unlucky line whose
    /// mute landed inside its own fetch window died while its neighbours were
    /// held (Sentinel C1 #5). Re-inserting at the HEAD is the pause: it was next
    /// to play, so it plays first on unmute, with its resolved audio intact (no
    /// second synthesis). The worker's own pause gate parks on the next
    /// iteration and `resumeAfterUnmute()` re-arms it.
    ///
    /// `enqueuedAt` is deliberately NOT re-stamped — a mute long enough to blow
    /// the staleness window must still self-clear via the progress-gated purge
    /// rather than replay a stale backlog after lunch (see `muteNow`).
    private func holdIfMuted(_ entry: AudioEntry, stage: String) -> Bool {
        if PulsarConfig.shared.isMeetingMuted {
            Task { await recordMeetingMuted(entry) }; return true
        }
        guard PulsarConfig.shared.isMuted else { return false }
        queue.insert(entry, at: 0)
        NSLog("[AudioQueue] ⏸ \(stage) \(entry.id) HELD for unmute — muted, \(queue.count) line(s) waiting")
        return true
    }

    /// The start event of the line playing now. `/events` replays it to a UI that connects
    /// mid-line, so the speaking card and the agent bar still show that line.
    private var currentPresentation: String?
    func currentPresentationSnapshot() -> String? { currentPresentation }

    private func playEntry(_ entry: AudioEntry) async {
        let generation = playbackGeneration
        // Mute-gate: a line can reach here AFTER the user muted (it was already
        // dequeued / mid-resolve when the mute landed, so it never hit the
        // upstream /speak enqueue guard). `muteNow` handles the ONE line that was
        // already sounding through afplay; this guard handles the next-in-line
        // that the paused worker would otherwise advance to — held, not dropped.
        if holdIfMuted(entry, stage: "playEntry") { return }

        guard !entry.fetchFailed, let audioURL = entry.audioURL else {
            // Synthesis failed before a playable clip existed. Present a text-only
            // fallback after the same bounded start grace, without recording speech.
            do { try await SafeSleep.sleep(.milliseconds(300)) } catch { return }
            guard generation == playbackGeneration, !PulsarConfig.shared.isMuted else { return }
            await broadcaster.broadcast(event: "voice_active", json: jsonString([
                "id": entry.id, "voice": entry.voiceLabel, "type": "speak",
                "text": entry.fullText.isEmpty ? entry.text : entry.fullText,
                "agent": entry.agentCategory as Any, "duration": 0,
                "presentation_fallback": true, "queued": queue.count]))
            await broadcastIdleIfQueueEmpty()
            let historyItem = recordHistory(entry: entry, duration: nil, failed: true)
            await broadcaster.broadcast(
                event: "history_update",
                json: jsonString(historyPayload(for: historyItem, type: entry.isReplay ? "replay" : "speak"))
            )
            return
        }

        let fileDuration = await audioDuration(url: audioURL)
        let chunkMs = 16
        let (envelope, visemes) = await Task.detached {
            (extractEnvelope(url: audioURL, chunkMs: chunkMs), SpeechAudioMetadata.read(from: audioURL))
        }.value
        // The two probes above are the only awaits between the entry-mute gate
        // and the player, so they are also the only window in which a mute can
        // land on a line that has already passed that gate. Re-check, and hold —
        // otherwise a mute during the probes plays a line into a muted session.
        guard generation == playbackGeneration else { return }
        if holdIfMuted(entry, stage: "pre-player") { return }
        // Compute where speech actually ends to trim long trailing silence. Falls back to fileDuration
        // when the envelope is unusable.
        let effectiveDuration = effectiveSpeechEnd(envelope: envelope, chunkMs: chunkMs, fallback: fileDuration)
        let startDict: [String: Any] = [
            "id": entry.id,
            "voice": entry.voiceLabel,
            "type": entry.isReplay ? "replay" : "speak",
            // FULL line for the read-along caption. `entry.text` is only a 100-char
            // preview (for the menu bar / history); the caption needs the whole line,
            // otherwise it's silently cut off at ~3 rows regardless of any UI fix.
            "text": entry.fullText.isEmpty ? entry.text : entry.fullText,
            "duration": effectiveDuration as Any,
            "total_duration": fileDuration as Any,
            "envelope": envelope,
            "chunk_ms": chunkMs,
            "visemes": visemes.map { ["start": $0.start, "end": $0.end, "aperture": Double($0.aperture)] },
            "queued": queue.count,
            "channel": entry.channel as Any,
            "priority": entry.priority,
            "agent": entry.agentCategory as Any,
            // WHICH session this line is speaking from, and the ref that reopens
            // it. The agent bar renders the name under the speaker and uses
            // the ref for click-to-open.
            "session": entry.sessionName as Any,
            "session_ref": entry.sessionRef as Any,
        ]

        let scheduledAt = Date().timeIntervalSince1970
        var gate = AudioPresentationGate(scheduledAt: scheduledAt)
        var player: ClockedAudioPlayer?
        do { player = try ClockedAudioPlayer(url: audioURL) }
        catch { NSLog("[AudioQueue] player could not open clip: %@", error.localizedDescription) }
        currentPlayer = player
        if let player { LiveAudioPlayers.shared.register(player) }
        defer { if let player { LiveAudioPlayers.shared.unregister(player) } }
        let accepted = player?.start() == true
        LocalEvents.shared.record("speech.play", surface: EventPresentation.shared.speechSurface, target: entry.id, props: ["ok": accepted])
        var lastClock = scheduledAt
        var failed = !accepted
        var loggedSpeech = false
        while generation == playbackGeneration && !Task.isCancelled {
            let now = Date().timeIntervalSince1970
            let elapsed = player?.elapsed ?? 0
            if let signal = gate.update(now: now, audioElapsed: elapsed) {
                var payload = startDict
                let speechTimestamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: now))
                payload["ts"] = speechTimestamp
                switch signal {
                case .started(let start), .clock(let start):
                    payload["audio_started_at"] = start
                    payload["offset"] = elapsed
                    if case .clock = signal { payload["type"] = "clock" }
                    if ProcessInfo.processInfo.environment["PULSAR_PERF_LOG"] == "1" {
                        NSLog("[PulsarPerf] audio_start_to_event_ms=%.2f id=%@ clock=AVAudioPlayer", (now - start) * 1000, entry.id)
                    }
                case .fallback:
                    payload["presentation_fallback"] = true
                }
                // A UI that connects mid-line gets this line's start, not a clock it would ignore.
                var replay = payload
                replay["type"] = startDict["type"]
                currentPresentation = jsonString(replay)
                await broadcaster.broadcast(event: "voice_active", json: jsonString(payload))
                if gate.observedStart && !loggedSpeech {
                    loggedSpeech = true
                    let category = DroneRegistry.resolvedCategory(entry.agentCategory)
                    DaemonAuth.appendSpeechRecord(text: entry.fullText.isEmpty ? entry.text : entry.fullText,
                        rawCategory: entry.agentCategory, resolvedCategory: category,
                        coerced: entry.agentCategory != nil && entry.agentCategory?.lowercased() != category,
                        voice: VoiceEngine.voice(forAgent: entry.agentCategory), id: entry.id, timestamp: speechTimestamp)
                }
            }
            // Periodic samples anchor both text reveal and lip sync to the player,
            // including device stalls. The UI interpolates only between samples.
            if gate.observedStart && now - lastClock >= 0.05 {
                await broadcaster.broadcast(event: "voice_active", json: jsonString([
                    "id": entry.id, "type": "clock", "offset": elapsed]))
                lastClock = now
            }
            if gate.observedStart && player?.isPlaying != true { break }
            if !gate.observedStart && now - scheduledAt >= 0.3 && !accepted { break }
            if !gate.observedStart && now - scheduledAt >= 1 { failed = true; break }
            if let cutoff = effectiveDuration, let duration = fileDuration,
               duration - cutoff >= 1, elapsed >= cutoff { player?.stop(); break }
            if now - scheduledAt > (fileDuration ?? 60) + 5 { failed = true; player?.stop(); break }
            do { try await SafeSleep.sleep(.milliseconds(5)) } catch { player?.stop(); break }
        }
        player?.stop()
        currentPlayer = nil
        currentPresentation = nil
        // Stop speech motion even when the next queued line is still synthesising.
        // The stage retains the last face; only the playback animation stops.
        await broadcaster.broadcast(event: "voice_active", json: jsonString([
            "id": entry.id, "type": "ended", "queued": queue.count]))

        // Retain a per-history-item copy keyed by entry id BEFORE temp cleanup,
        // so /history/replay works for EVERY played line — not just the
        // cache-eligible canon that lands in the phrase cache. Reaching here
        // means playback succeeded (the failed branch returned above).
        if !meetingRecorded.contains(entry.id) { retainHistoryAudio(id: entry.id, sourceURL: audioURL) }

        // Clean up temp files only — leave phrase-cache files intact.
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).standardized.path
        if audioURL.standardized.path.hasPrefix(tmpDir) {
            try? FileManager.default.removeItem(at: audioURL)
        }

        await broadcastIdleIfQueueEmpty()
        if meetingRecorded.contains(entry.id) { return }
        let historyItem = recordHistory(entry: entry, duration: effectiveDuration, failed: failed)
        await broadcaster.broadcast(
            event: "history_update",
            json: jsonString(historyPayload(for: historyItem, type: entry.isReplay ? "replay" : "speak"))
        )
    }

    /// Broadcast the idle / return-to-Pulsar state ONLY when the roll call is
    /// genuinely over (no more lines queued). Between consecutive queued lines
    /// this is a no-op, so the centre holds the just-finished speaker (its mouth
    /// stilling as the audio ends) and the NEXT line's `voice_active` swaps
    /// straight in — drone → drone, never drone → idle-Pulsar → drone. Pulsar
    /// only returns to centre when the queue is empty.
    private func broadcastIdleIfQueueEmpty() async {
        guard queue.isEmpty else {
            NSLog("[AudioQueue] ↪︎ holding centre — \(queue.count) line(s) still queued (no idle flash)")
            return
        }
        await broadcaster.broadcast(event: "voice_active", json: jsonString(idlePayload(queued: queue.count)))
    }

    /// Walk back from the end of the envelope to find the last chunk loud
    /// enough to be considered speech, then add a small tail so words don't
    /// get clipped. Returns nil only if envelope is empty.
    private func effectiveSpeechEnd(envelope: [Float], chunkMs: Int, fallback: Double?) -> Double? {
        guard !envelope.isEmpty else { return fallback }
        // Bias hard toward NOT clipping: a touch of trailing silence is
        // harmless, a guillotined final word is not. 0.04 was too high —
        // soft word-endings (the trailing "r" of "Sir.", fricatives like
        // "s"/"f"/"th") sit below it, so the cutoff landed mid-word; and
        // 180ms of tail wasn't enough to cover them. Lower bar + longer tail.
        let silenceThreshold: Float = 0.02
        let tailMs = 400
        var lastLoud = -1
        for i in stride(from: envelope.count - 1, through: 0, by: -1) {
            if envelope[i] > silenceThreshold { lastLoud = i; break }
        }
        guard lastLoud >= 0 else { return fallback }
        let endMs = (lastLoud + 1) * chunkMs + tailMs
        let effective = Double(endMs) / 1000.0
        if let fb = fallback { return min(effective, fb) }
        return effective
    }

    // MARK: - Helpers

    private func idlePayload(queued: Int) -> [String: Any] {
        ["id": NSNull(), "voice": NSNull(), "type": "idle",
         "text": NSNull(), "duration": NSNull(), "queued": queued]
    }

    private func historyPayload(for item: HistoryItem, type: String) -> [String: Any] {
        [
            "id": item.id,
            "voice": item.voice,
            "text": item.text,
            "channel": item.channel as Any,
            "timestamp": item.timestamp.timeIntervalSince1970,
            "duration": item.duration as Any,
            "type": type,
            "failed": item.failed,
            "agent": item.agent as Any,
            "session": item.session as Any,
            "session_ref": item.sessionRef as Any,
            "status": item.status as Any,
        ]
    }

    @discardableResult
    private func recordHistory(entry: AudioEntry, duration: Double?, failed: Bool) -> HistoryItem {
        let item = HistoryItem(
            id: entry.id, voice: entry.voiceLabel,
            text: entry.fullText.isEmpty ? entry.text : entry.fullText,
            channel: entry.channel, timestamp: entry.createdAt,
            duration: duration, failed: failed,
            agent: entry.agentCategory,
            session: entry.sessionName, sessionRef: entry.sessionRef
        )
        history.append(item)
        if history.count > maxHistory {
            let overflow = history.count - maxHistory
            // Keep the on-disk replay store in lockstep with in-memory history:
            // drop the retained audio for items that just fell off the end.
            for evicted in history.prefix(overflow) {
                deleteHistoryAudio(id: evicted.id)
            }
            history.removeFirst(overflow)
        }
        return item
    }

    // MARK: - History audio retention (per-item replay store)

    /// Most-recent history item with the given id, or nil. Searches newest-first
    /// so a replayed id (which re-enters history) resolves to its latest entry.
    func findHistory(id: String) -> HistoryItem? {
        history.last(where: { $0.id == id })
    }

    /// Wipe the on-disk replay store. Called once at launch: history lives in
    /// memory and starts empty, so any retained mp3s are orphans from a prior
    /// run and can never be referenced by a replay.
    func purgeHistoryAudioStore() {
        let dir = PulsarConfig.shared.historyAudioDir
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.pathExtension.lowercased() == "mp3" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func retainHistoryAudio(id: String, sourceURL: URL) {
        let dir = PulsarConfig.shared.historyAudioDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(id).mp3")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: dest)
        } catch {
            NSLog("[AudioQueue] retain history audio failed for \(id): \(error)")
        }
        pruneHistoryAudioBySize()
    }

    /// Byte ceiling on the replay store, evicting oldest-first.
    ///
    /// The history ring is capped at 200 ENTRIES, which bounds the count and not
    /// the disk. Kokoro writes raw 24kHz PCM WAV (under an .mp3 name), measured at
    /// 210-476KB per line — so a full ring projects to 42-95MB and grows during
    /// ordinary use with nothing to stop it. The phrase cache next door has had a
    /// 50MB ceiling all along; this store never got one.
    private static let historyBytesMax: Int64 = 25 * 1024 * 1024

    private func pruneHistoryAudioBySize() {
        let dir = PulsarConfig.shared.historyAudioDir
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        var files: [(url: URL, size: Int64, date: Date)] = []
        for n in names where n.hasSuffix(".mp3") {
            let u = dir.appendingPathComponent(n)
            guard let a = try? fm.attributesOfItem(atPath: u.path) else { continue }
            files.append((u,
                          (a[.size] as? NSNumber)?.int64Value ?? 0,
                          (a[.modificationDate] as? Date) ?? .distantPast))
        }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total > Self.historyBytesMax else { return }
        for f in files.sorted(by: { $0.date < $1.date }) {
            try? fm.removeItem(at: f.url)
            total -= f.size
            if total <= Self.historyBytesMax { break }
        }
        NSLog("[AudioQueue] history audio pruned to \(total / 1024 / 1024)MB")
    }

    private func deleteHistoryAudio(id: String) {
        let url = PulsarConfig.shared.historyAudioDir.appendingPathComponent("\(id).mp3")
        try? FileManager.default.removeItem(at: url)
    }
}
