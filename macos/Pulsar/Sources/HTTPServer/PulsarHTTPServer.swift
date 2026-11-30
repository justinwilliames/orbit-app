import Foundation
import Hummingbird

/// Local HTTP server hosted inside Pulsar.app. Exposes the same REST surface
/// as the Python daemon so `say.sh`, the Stop hook, and external scripts keep
/// working unchanged now that the daemon is retired.
///
/// Port:
///   7865 — Phase 5: now the sole listener on 7865, Python daemon retired
///
/// Phase progress:
///   Phase 1 ✓  /health
///   Phase 2 ✓  /speak  (local macOS `say` TTS, phrase cache, audio queue)
///   Phase 3    /history, /cache/*, /settings, /usage
///   Phase 4    /events (SSE), /portraits/*
///   Phase 5 ✓  flip to 7865, retire Python daemon
final class PulsarHTTPServer: @unchecked Sendable {

    static let migrationPort: Int = 7865

    private var serverTask: Task<Void, Error>?
    private let port: Int
    let audioQueue = AudioQueueActor()
    let sseBroadcaster = SSEBroadcaster()

    init(port: Int = PulsarHTTPServer.migrationPort) {
        self.port = port
    }

    private var droneSweepTask: Task<Void, Never>?

    func configure() async {
        // One-shot Caldwell→Pulsar / legacy-dir config migration. MUST run before
        // restoreInFlight()/the server arms and before the first /settings POST,
        // so the merge can't race a live write. Sentinel-gated + fully guarded —
        // a failed migration never blocks startup (see PulsarConfig).
        PulsarConfig.shared.migrateLegacyConfigIfNeeded()
        // Establish the shared secret BEFORE the listener is armed, so no
        // request can be evaluated against a half-initialised auth gate, and so
        // the in-app clients (DaemonAPI / SSEClient / PortraitManager) can read
        // it the moment the UI comes up. See DaemonAuth for the threat model.
        DaemonAuth.ensureToken()
        await audioQueue.setBroadcaster(sseBroadcaster)
        // History lives in memory and starts empty, so any retained replay
        // audio on disk is orphaned from a prior run — clear it.
        await audioQueue.purgeHistoryAudioStore()
        // Restore the in-flight drone set persisted by a prior run BEFORE the
        // server accepts requests, so a daemon relaunch/reload doesn't wipe the
        // swarm (and orphan sub-agents from other sessions). Broadcast the
        // restored set so any already-connected overlay re-renders it; the 1s
        // sweeper then immediately evicts any drone that aged past
        // droneStaleAfter while the app was closed (restore keeps the real
        // lastSeen, so a >10min gap self-heals on the first sweep tick).
        await audioQueue.restoreInFlight()
        let restored = await audioQueue.inFlightDronesSnapshot()
        if !restored.isEmpty {
            await Self.broadcastDrones(restored, sseBroadcaster: sseBroadcaster)
        }
        startDroneSweeper()
    }

    /// ~1Hz staleness sweep: evict in-flight drones whose sub-agent never sent a
    /// SubagentStop (a dropped hook would otherwise leave a ghost orbiting
    /// forever). On any eviction, re-broadcast the trimmed set so connected UIs
    /// fade the ghost out. Cheap when nothing is in-flight (empty filter).
    private func startDroneSweeper() {
        guard droneSweepTask == nil else { return }
        let audioQueue = self.audioQueue
        let sseBroadcaster = self.sseBroadcaster
        droneSweepTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if let trimmed = await audioQueue.sweepStaleDrones() {
                    await Self.broadcastDrones(trimmed, sseBroadcaster: sseBroadcaster)
                }
            }
        }
    }

    /// Bring the server fully online: restore persisted state FIRST, then start
    /// accepting requests. Ordering is load-bearing — a `/subagent/stop` that
    /// arrives before `restoreInFlight()` completes would be a no-op, and then
    /// restore would RESURRECT the just-stopped drone. By awaiting `configure()`
    /// before the listener is armed, the restore is always complete before any
    /// route can mutate `inFlight`. This is the single entry point the app
    /// should call.
    func startup() async {
        await configure()
        start()
    }

    func start() {
        guard serverTask == nil else {
            NSLog("[PulsarHTTP] start() called while already running — ignoring")
            return
        }

        let port = self.port
        let audioQueue = self.audioQueue
        let sseBroadcaster = self.sseBroadcaster

        // RESTART THE LISTENER, AND IF IT WILL NOT COME BACK, DIE LOUDLY.
        //
        // This used to run the service once and, on any throw, NSLog and return.
        // The Task ended, the listener was gone, and the PROCESS STAYED ALIVE —
        // menu-bar icon present, UI responsive, and every `say.sh` silently doing
        // nothing because 127.0.0.1:7865 was refusing connections. Reproduced in
        // this state: process alive 3m58s, `lsof -iTCP:7865 -sTCP:LISTEN` empty,
        // `curl /health` returning 000, and SIGTERM ignored — only SIGKILL cleared
        // it. Worse, the LaunchAgent's KeepAlive{SuccessfulExit:false} supervises
        // the PROCESS, not the service, so it saw a healthy process and never
        // restarted anything. Pulsar was mute until a human noticed.
        //
        // So: retry the bind a few times with backoff (covers the transient case —
        // a stale socket during a fast relaunch, a port held for a moment by the
        // instance we just replaced), and if it still will not bind, exit(1). A
        // non-zero exit is exactly what KeepAlive{SuccessfulExit:false} is waiting
        // for, so the supervision that already exists does the job with nothing new
        // to build. Crashing beats lying about being up.
        serverTask = Task.detached(priority: .userInitiated) {
            let maxAttempts = 5
            for attempt in 1...maxAttempts {
                do {
                    try await Self.runServer(port: port,
                                             audioQueue: audioQueue,
                                             sseBroadcaster: sseBroadcaster)
                    // runService() returning without throwing means a deliberate
                    // shutdown (stop() cancels this task), so do not treat it as a
                    // failure and do not restart.
                    NSLog("[PulsarHTTP] server stopped cleanly")
                    return
                } catch is CancellationError {
                    NSLog("[PulsarHTTP] server cancelled — shutting down")
                    return
                } catch {
                    NSLog("[PulsarHTTP] listener failed (attempt \(attempt)/\(maxAttempts)): \(error)")
                    if Task.isCancelled { return }
                    if attempt < maxAttempts {
                        // 0.5s, 1s, 2s, 4s
                        let backoff = UInt64(0.5 * pow(2.0, Double(attempt - 1)) * 1_000_000_000)
                        try? await Task.sleep(nanoseconds: backoff)
                    }
                }
            }
            NSLog("[PulsarHTTP] could not bind 127.0.0.1:\(port) after \(maxAttempts) attempts — "
                  + "exiting so the LaunchAgent restarts us rather than leaving Pulsar mute")
            exit(1)
        }
    }

    /// One run of the HTTP service. Throws if the listener cannot bind or dies.
    private static func runServer(port: Int,
                                  audioQueue: AudioQueueActor,
                                  sseBroadcaster: SSEBroadcaster) async throws {
        do {
                let router = Router()
                // Auth gate FIRST — added before any route so it also covers
                // 404s and any endpoint added later. Host allowlist on every
                // request; X-Pulsar-Token on everything except GET /health.
                router.add(middleware: DaemonAuthMiddleware(port: port))
                Self.registerRoutes(
                    on: router,
                    audioQueue: audioQueue,
                    sseBroadcaster: sseBroadcaster
                )

                let app = Application(
                    router: router,
                    configuration: .init(
                        address: .hostname("127.0.0.1", port: port),
                        serverName: "pulsar-http"
                    )
                )

                NSLog("[PulsarHTTP] starting on 127.0.0.1:\(port)")
                try await app.runService()
        }
    }

    func stop() {
        droneSweepTask?.cancel()
        droneSweepTask = nil
        serverTask?.cancel()
        serverTask = nil
    }

    // MARK: - Routes

    nonisolated private static func registerRoutes(
        on router: Router<BasicRequestContext>,
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) {
        // GET /health — parity with Python daemon
        router.get("/health") { _, _ -> Response in
            return try Self.json(HealthResponse(
                status: "ok",
                version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "swift-2.0",
                git: Bundle.main.object(forInfoDictionaryKey: "PulsarGitCommit") as? String ?? "unknown",
                dirty: (Bundle.main.object(forInfoDictionaryKey: "PulsarGitDirty") as? String) == "true",
                pid: ProcessInfo.processInfo.processIdentifier,
                queue_size: 0,
                source: "swift",
                speechDrops: DaemonAuth.speechDrops,
            ))
        }

        // POST /speak — TTS enqueue with phrase-cache support
        router.post("/speak") { request, _ -> Response in
            return try await Self.handleSpeak(
                request: request, audioQueue: audioQueue, sseBroadcaster: sseBroadcaster)
        }

        // GET /history — recent playback history
        router.get("/history") { request, _ -> Response in
            return try await Self.handleHistory(request: request, audioQueue: audioQueue)
        }

        // POST /history/replay — replay any history item from its retained
        // per-item audio. Works for EVERY entry, not just cached canon.
        router.post("/history/replay") { request, _ -> Response in
            return try await Self.handleHistoryReplay(request: request, audioQueue: audioQueue)
        }

        // GET /events — server-sent events stream
        router.get("/events") { _, _ -> Response in
            return try await Self.handleEvents(
                audioQueue: audioQueue, sseBroadcaster: sseBroadcaster)
        }

        // GET /cache/phrases — cached phrase metadata
        router.get("/cache/phrases") { request, _ -> Response in
            return try Self.handleCachePhrases(request: request)
        }

        // DELETE /cache/phrases/:key — remove one cached phrase
        router.delete("/cache/phrases/:key") { _, context -> Response in
            return try Self.handleCacheDelete(context: context)
        }

        // POST /cache/clear — wipe the phrase cache
        router.post("/cache/clear") { _, _ -> Response in
            return try Self.handleCacheClear()
        }

        // POST /cache/play/:key — enqueue a cached phrase by key
        router.post("/cache/play/:key") { _, context -> Response in
            return try await Self.handleCachePlay(context: context, audioQueue: audioQueue)
        }

        // Compatibility with the legacy daemon client, which POSTs {"key": "..."}.
        router.post("/cache/play") { request, _ -> Response in
            return try await Self.handleCachePlayCompat(request: request, audioQueue: audioQueue)
        }

        // GET /settings — current non-secret config
        router.get("/settings") { _, _ -> Response in
            return try Self.handleSettingsGet()
        }

        // POST /settings — update config (mute, expletives, canon, overlay
        // toggles, native voice). No secrets pass through here: the app is
        // 100% local macOS `say`, so there is no API key to store.
        router.post("/settings") { request, _ -> Response in
            return try await Self.handleSettingsPost(
                request: request, audioQueue: audioQueue, sseBroadcaster: sseBroadcaster)
        }

        // GET /portraits/:name/:frame — serve portrait assets to the app UI
        router.get("/portraits/:name/:frame") { _, context -> Response in
            return try Self.handlePortrait(context: context)
        }

        // POST /canon/pick — play a context-appropriate canon line. Synthesised
        // locally via macOS `say`, so it costs nothing. Returns 204 when no
        // canon matches the requested context.
        router.post("/canon/pick") { request, _ -> Response in
            return try await Self.handleCanonPick(request: request, audioQueue: audioQueue)
        }

        // GET /queue — current queue snapshot. Hook uses this to detect
        // in-flight plays before deciding whether to fire its own ping.
        // POST /stop — shut up now. Kills the line being spoken and discards the
        // backlog. Deliberately separate from mute, which HOLDS lines for later.
        router.post("/stop") { _, _ -> Response in
            let dropped = await audioQueue.stopAndClear()
            await sseBroadcaster.broadcast(event: "queue_update", json: "{}")
            struct StopResponse: ResponseEncodable { let stopped: Bool; let dropped: Int }
            return try Self.json(StopResponse(stopped: true, dropped: dropped))
        }

        // GET /drones — every in-flight sub-agent drone with the Claude Code
        // session that spawned it, so the Command Centre can show which named
        // agent is working in which session.
        router.get("/drones") { _, _ -> Response in
            let drones = await audioQueue.inFlightDronesDetailedSnapshot().map {
                DroneInfo(agent_id: $0.agentId, category: $0.category, session_id: $0.sessionId)
            }
            return try Self.json(DronesResponse(drones: drones))
        }

        router.get("/queue") { request, _ -> Response in
            return try await Self.handleQueue(request: request, audioQueue: audioQueue)
        }

        // POST /subagent/start — a sub-agent was spawned. Body {agent_id,
        // category}. Records it as an in-flight drone and broadcasts the set.
        router.post("/subagent/start") { request, _ -> Response in
            return try await Self.handleSubagentStart(
                request: request, audioQueue: audioQueue, sseBroadcaster: sseBroadcaster)
        }

        // POST /subagent/stop — a sub-agent finished. Body {agent_id}. Removes
        // it from the in-flight set and broadcasts the updated set.
        router.post("/subagent/stop") { request, _ -> Response in
            return try await Self.handleSubagentStop(
                request: request, audioQueue: audioQueue, sseBroadcaster: sseBroadcaster)
        }
    }

    // MARK: - /subagent handlers

    /// Drone-set SSE payload: {"drones": {agentId: category, ...}}.
    nonisolated private static func broadcastDrones(
        _ drones: [String: String],
        sseBroadcaster: SSEBroadcaster
    ) async {
        let json = (try? Self.jsonString(DronesInFlightPayload(drones: drones))) ?? "{\"drones\":{}}"
        await sseBroadcaster.broadcast(event: "drones_in_flight", json: json)
    }

    nonisolated private static func handleSubagentStart(
        request: Request,
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) async throws -> Response {
        guard let bodyData = try? await request.body.collect(upTo: 64 * 1024),
              let body = try? JSONSerialization.jsonObject(with: Data(buffer: bodyData)) as? [String: Any],
              let agentId = body["agent_id"] as? String, !agentId.isEmpty
        else {
            return try Self.json(ErrorResponse("Invalid JSON — need agent_id"), status: .badRequest)
        }
        let rawCategory = (body["category"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.lowercased()
        } ?? "atlas"
        // Any category outside the locked taxonomy degrades to "atlas" (the
        // generalist), so a garbage category renders a real Atlas drone rather
        // than a broken monogram. "unknown" — which the hook emits when it can't
        // categorise (scripts/subagent-start.sh) — degrades WITH them: it owns no
        // portrait, so keeping it as a distinct category meant it borrowed
        // another drone's face and twinned it on the panel. `normalisedCategory`
        // enforces the same collapse for every other entry point.
        let category = (isDrone(rawCategory) && rawCategory != "unknown") ? rawCategory : "atlas"
        // Session that spawned this sub-agent, if the hook supplied it. Stored so
        // claim-on-speak promotion can be session-scoped (a line from session A
        // shouldn't claim session B's generic drone). Absent → nil, best-effort.
        let sessionId = (body["session_id"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
        }

        await audioQueue.addInFlightDrone(id: agentId, category: category, sessionId: sessionId)
        let drones = await audioQueue.inFlightDronesSnapshot()
        await Self.broadcastDrones(drones, sseBroadcaster: sseBroadcaster)
        return try Self.json(SubagentResponse(ok: true, drones: drones))
    }

    nonisolated private static func handleSubagentStop(
        request: Request,
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) async throws -> Response {
        guard let bodyData = try? await request.body.collect(upTo: 64 * 1024),
              let body = try? JSONSerialization.jsonObject(with: Data(buffer: bodyData)) as? [String: Any],
              let agentId = body["agent_id"] as? String, !agentId.isEmpty
        else {
            return try Self.json(ErrorResponse("Invalid JSON — need agent_id"), status: .badRequest)
        }

        // Removal is DEFERRED if this drone's line is still speaking (returns
        // false) — the worker broadcasts the trimmed set when the speech ends, so
        // the drone doesn't vanish mid-sentence. Either way the snapshot below is
        // the truthful current set (a deferred drone is still present), so it's
        // safe to broadcast + return.
        let removedNow = await audioQueue.removeInFlightDrone(id: agentId)
        let drones = await audioQueue.inFlightDronesSnapshot()
        // Only re-broadcast when the set actually changed now; a deferred removal
        // leaves the set unchanged, and its broadcast comes later from the worker.
        if removedNow {
            await Self.broadcastDrones(drones, sseBroadcaster: sseBroadcaster)
        }
        return try Self.json(SubagentResponse(ok: true, drones: drones))
    }

    // MARK: - /queue handler

    nonisolated private static func handleQueue(
        request: Request,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        let limit = max(1, min(request.uri.queryParameters.get("limit", as: Int.self) ?? 20, 100))
        let channel = request.uri.queryParameters.get("channel")
        let snapshot = await audioQueue.statusSnapshot(limit: limit, channel: channel)
        return try Self.json(snapshot)
    }

    // MARK: - /history handler

    nonisolated private static func handleHistory(
        request: Request,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        let limit = max(1, min(request.uri.queryParameters.get("limit", as: Int.self) ?? 50, 200))
        let offset = max(0, request.uri.queryParameters.get("offset", as: Int.self) ?? 0)
        let channel = request.uri.queryParameters.get("channel")

        let items = await audioQueue.historyItems(limit: limit, offset: offset, channel: channel)
            .map(HistoryResponseItem.init)
        return try Self.json(items)
    }

    // MARK: - /history/replay handler

    /// Replay a history item from its retained per-item audio. Unlike the
    /// UI's cache-play button (which only works for phrase-cached canon),
    /// this resolves EVERY history entry via the per-item store written on
    /// playback. Replays never re-synthesise — the retained audio is reused.
    nonisolated private static func handleHistoryReplay(
        request: Request,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        guard let bodyData = try? await request.body.collect(upTo: 64 * 1024),
              let body = try? JSONSerialization.jsonObject(with: Data(buffer: bodyData)) as? [String: Any]
        else {
            return try Self.json(ErrorResponse("Invalid JSON"), status: .badRequest)
        }
        guard let id = body["id"] as? String, !id.isEmpty else {
            return try Self.json(ErrorResponse("No id provided"), status: .badRequest)
        }

        guard let item = await audioQueue.findHistory(id: id) else {
            return try Self.json(ErrorResponse("Entry not found in history"), status: .notFound)
        }

        let audioURL = PulsarConfig.shared.historyAudioDir.appendingPathComponent("\(id).mp3")
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            // Item is in history but its audio isn't retained — only happens
            // for entries that failed to play (nothing was ever captured).
            return try Self.json(
                ErrorResponse("No audio retained for this entry (it may have failed to play)"),
                status: .notFound
            )
        }

        let entryId = Self.nextEntryId()
        let tmpURL: URL
        do {
            tmpURL = try Self.copyCacheAudioToTemp(sourceURL: audioURL, entryId: entryId)
        } catch {
            return try Self.json(ErrorResponse(error.localizedDescription), status: .internalServerError)
        }

        let entry = AudioEntry(
            id: entryId,
            text: String(item.text.prefix(100)),
            voiceId: "",
            voiceLabel: item.voice,
            createdAt: Date(),
            channel: item.channel,
            priority: false,
            fullText: item.text,
            isReplay: true,
            audioURL: tmpURL,
            // A replay is the SAME line, so it keeps the session it came from.
            sessionName: item.session,
            sessionRef: item.sessionRef
        )

        let position = await audioQueue.enqueue(entry)
        if position == nil {
            try? FileManager.default.removeItem(at: tmpURL)
        }
        return try Self.json(ReplayResponse(
            id: entryId,
            position: position,
            replaying: id,
            dropped: position == nil ? true : nil
        ))
    }

    // MARK: - /events handler

    nonisolated private static func handleEvents(
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) async throws -> Response {
        let state = await audioQueue.statusSnapshot(limit: 20)
        let stateJSON = try Self.jsonString(state)
        // Replay the current in-flight drones too, so a RECONNECTING UI rebuilds
        // the live set from scratch instead of trusting whatever ghosts it had
        // when the stream dropped.
        let drones = await audioQueue.inFlightDronesSnapshot()
        let dronesJSON = (try? Self.jsonString(DronesInFlightPayload(drones: drones))) ?? "{\"drones\":{}}"
        let clientStream = await sseBroadcaster.makeStream()

        let bodyStream = AsyncStream<ByteBuffer> { continuation in
            let task = Task {
                continuation.yield(ByteBuffer(string: Self.ssePayload(event: "connected", json: "{}")))
                continuation.yield(ByteBuffer(string: Self.ssePayload(event: "state", json: stateJSON)))
                continuation.yield(ByteBuffer(string: Self.ssePayload(event: "drones_in_flight", json: dronesJSON)))

                for await payload in clientStream {
                    if Task.isCancelled {
                        break
                    }
                    continuation.yield(ByteBuffer(string: payload))
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }

        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream"
        headers[.cacheControl] = "no-cache"
        headers[.connection] = "keep-alive"

        return Response(
            status: .ok,
            headers: headers,
            body: ResponseBody(asyncSequence: bodyStream)
        )
    }

    // MARK: - /portraits handler

    nonisolated private static func handlePortrait(
        context: BasicRequestContext
    ) throws -> Response {
        let name = try context.parameters.require("name")
        let frame = try context.parameters.require("frame")

        // Bundled assets first, a dev checkout only when PULSAR_REPO_ROOT says so.
        // This route used to read `~/code/pulsar/assets/portraits` unconditionally,
        // so an installed app served portraits out of a git checkout — the same
        // class of dependency that silenced the voice engine on 2026-09-02.
        let candidateRoots = [PulsarConfig.shared.bundledAssetsRoot,
                              PulsarConfig.shared.devRepoRoot]
            .compactMap { $0 }
            .map {
                $0.appendingPathComponent("assets/portraits", isDirectory: true)
                    .resolvingSymlinksInPath()
                    .standardizedFileURL
            }
        guard let portraitsRoot = candidateRoots.first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            return try Self.json(ErrorResponse("not found"), status: .notFound)
        }
        let portraitURL = portraitsRoot
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(frame)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let legacyPortraitURL = portraitsRoot
            .appendingPathComponent(Self.legacyPortraitFilename(name: name, frame: frame))
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPrefix = portraitsRoot.path.hasSuffix("/") ? portraitsRoot.path : portraitsRoot.path + "/"

        guard portraitURL.path.hasPrefix(rootPrefix), legacyPortraitURL.path.hasPrefix(rootPrefix) else {
            return try Self.json(ErrorResponse("not found"), status: .notFound)
        }

        let fileURL: URL
        if FileManager.default.fileExists(atPath: portraitURL.path) {
            fileURL = portraitURL
        } else if FileManager.default.fileExists(atPath: legacyPortraitURL.path) {
            fileURL = legacyPortraitURL
        } else {
            return try Self.json(ErrorResponse("not found"), status: .notFound)
        }

        do {
            let data = try Data(contentsOf: fileURL)
            var headers = HTTPFields()
            headers[.contentType] = Self.contentType(for: fileURL)
            return Response(
                status: .ok,
                headers: headers,
                body: ResponseBody(byteBuffer: ByteBuffer(bytes: data))
            )
        } catch {
            return try Self.json(ErrorResponse(error.localizedDescription), status: .internalServerError)
        }
    }

    // MARK: - /cache handlers

    nonisolated private static func handleCachePhrases(request: Request) throws -> Response {
        let dir = PhraseCache.shared.phraseCacheDir
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return try Self.json(CachePhrasesResponse(
                phrases: [],
                count: 0,
                total_bytes: 0,
                max_bytes: PhraseCache.shared.maxBytes
            ))
        }

        let limit = max(1, request.uri.queryParameters.get("limit", as: Int.self) ?? Int.max)
        let sort = request.uri.queryParameters.get("sort") ?? "recent"

        let urls = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )

        var phrases: [CachedPhraseRecord] = []
        var totalBytes = 0

        for url in urls where url.pathExtension.lowercased() == "json" {
            guard let meta = Self.loadPhraseSidecar(from: url) else { continue }
            totalBytes += Self.fileSize(at: dir.appendingPathComponent("\(meta.key).mp3"))
            phrases.append(meta.responseRecord)
        }

        switch sort {
        case "popular":
            phrases.sort { lhs, rhs in
                if lhs.play_count == rhs.play_count {
                    return lhs.created_at > rhs.created_at
                }
                return lhs.play_count > rhs.play_count
            }
        default:
            phrases.sort { $0.created_at > $1.created_at }
        }

        let limited = Array(phrases.prefix(limit))
        return try Self.json(CachePhrasesResponse(
            phrases: limited,
            count: limited.count,
            total_bytes: totalBytes,
            max_bytes: PhraseCache.shared.maxBytes
        ))
    }

    nonisolated private static func handleCacheDelete(
        context: BasicRequestContext
    ) throws -> Response {
        let key = try context.parameters.require("key")
        guard Self.isValidPhraseCacheKey(key) else {
            return try Self.json(ErrorResponse("invalid key"), status: .badRequest)
        }

        let dir = PhraseCache.shared.phraseCacheDir
        let audioURL = dir.appendingPathComponent("\(key).mp3")
        let sidecarURL = dir.appendingPathComponent("\(key).json")

        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return try Self.json(ErrorResponse("not found"), status: .notFound)
        }

        do {
            try FileManager.default.removeItem(at: audioURL)
            if FileManager.default.fileExists(atPath: sidecarURL.path) {
                try? FileManager.default.removeItem(at: sidecarURL)
            }
            return try Self.json(DeletePhraseResponse(deleted: true))
        } catch {
            return try Self.json(ErrorResponse(error.localizedDescription), status: .internalServerError)
        }
    }

    nonisolated private static func handleCacheClear() throws -> Response {
        let dir = PhraseCache.shared.phraseCacheDir
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return try Self.json(ClearCacheResponse(cleared: true, count: 0))
        }

        var cleared = 0
        let urls = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )

        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "mp3" || ext == "json" else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                if ext == "mp3" {
                    cleared += 1
                }
            } catch {
                continue
            }
        }

        return try Self.json(ClearCacheResponse(cleared: true, count: cleared))
    }

    nonisolated private static func handleCachePlay(
        context: BasicRequestContext,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        let key = try context.parameters.require("key")
        return try await Self.handleCachePlay(key: key, audioQueue: audioQueue)
    }

    nonisolated private static func handleCachePlayCompat(
        request: Request,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        let body: CachePlayBody
        do {
            body = try await Self.decodeBody(CachePlayBody.self, from: request)
        } catch {
            return try Self.json(ErrorResponse("Invalid JSON"), status: .badRequest)
        }
        return try await Self.handleCachePlay(key: body.key, audioQueue: audioQueue)
    }

    nonisolated private static func handleCachePlay(
        key: String,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        guard Self.isValidPhraseCacheKey(key) else {
            return try Self.json(ErrorResponse("invalid key"), status: .badRequest)
        }

        let dir = PhraseCache.shared.phraseCacheDir
        let audioURL = dir.appendingPathComponent("\(key).mp3")
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            return try Self.json(ErrorResponse("not found"), status: .notFound)
        }

        let sidecarURL = dir.appendingPathComponent("\(key).json")
        var meta = Self.loadPhraseSidecar(from: sidecarURL)
        if meta != nil {
            meta?.play_count += 1
            meta?.last_played_at = Date().timeIntervalSince1970
            try? Self.savePhraseSidecar(meta!, to: sidecarURL)
        }

        let entryId = Self.nextEntryId()
        let tmpURL: URL
        do {
            tmpURL = try Self.copyCacheAudioToTemp(sourceURL: audioURL, entryId: entryId)
        } catch {
            return try Self.json(ErrorResponse(error.localizedDescription), status: .internalServerError)
        }

        let entry = AudioEntry(
            id: entryId,
            text: String((meta?.text ?? "(cached phrase)").prefix(100)),
            voiceId: meta?.voice_id ?? "",
            voiceLabel: meta?.voice_label ?? meta?.voice_id ?? "Pulsar",
            createdAt: Date(),
            channel: nil,
            priority: false,
            fullText: meta?.text ?? "",
            isReplay: true,
            audioURL: tmpURL
        )

        let position = await audioQueue.enqueue(entry)
        if position == nil {
            try? FileManager.default.removeItem(at: tmpURL)
        }
        return try Self.json(CachePlayResponse(
            id: entryId,
            position: position,
            dropped: position == nil ? true : nil
        ))
    }

    // MARK: - /settings handlers

    nonisolated private static func handleSettingsGet() throws -> Response {
        return try Self.json(Self.currentSettings())
    }

    nonisolated private static func handleSettingsPost(
        request: Request,
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) async throws -> Response {
        let update: SettingsUpdateRequest
        do {
            update = try await Self.decodeBody(SettingsUpdateRequest.self, from: request)
        } catch {
            return try Self.json(ErrorResponse("Invalid JSON"), status: .badRequest)
        }

        guard update.muted != nil ||
                update.expletives_enabled != nil ||
                update.canon_enabled != nil ||
                update.floating_head_enabled != nil ||
                update.subtitles_enabled != nil ||
                update.show_active_agents != nil
        else {
            return try Self.json(ErrorResponse("No fields to update"), status: .badRequest)
        }

        let config = PulsarConfig.shared

        do {
            if let muted = update.muted {
                try config.set("PULSAR_MUTED", value: muted ? "1" : "0")
                // Mute is a real, immediate mute — not just a gate on FUTURE
                // lines. Kill whatever is playing RIGHT NOW so the user can mute
                // mid-sentence and have it go quiet within a fraction of a second.
                // The worker's mute-gate (playEntry / speakNative) keeps every
                // still-queued line silent while muted; this handles the one line
                // that's already sounding through afplay/say.
                if muted {
                    await audioQueue.muteNow()
                } else {
                    // Unmute resumes any lines held through the mute (mute is
                    // pause, not destruction — see muteNow).
                    await audioQueue.resumeAfterUnmute()
                }
            }
            if let expletives = update.expletives_enabled {
                try config.set("PULSAR_EXPLETIVES", value: expletives ? "1" : "0")
            }
            if let canon = update.canon_enabled {
                try config.set("PULSAR_CANON_ENABLED", value: canon ? "1" : "0")
            }
            if let floatingHead = update.floating_head_enabled {
                try config.set("PULSAR_FLOATING_HEAD", value: floatingHead ? "1" : "0")
            }
            if let subtitles = update.subtitles_enabled {
                try config.set("PULSAR_SUBTITLES", value: subtitles ? "1" : "0")
            }
            if let showAgents = update.show_active_agents {
                try config.set("PULSAR_SHOW_AGENTS", value: showAgents ? "1" : "0")
            }
            // No native_voice write path: Kokoro is the only engine, and per-drone
            // voices come from KokoroVoiceClient.droneVoices, not a user-set macOS
            // voice name. Accepting one would silently store a preference nothing
            // reads.
        } catch {
            return try Self.json(ErrorResponse(error.localizedDescription), status: .internalServerError)
        }

        // Keep the icon-state change-tracker in sync with a settings-driven mute
        // change, so a later /speak doesn't redundantly re-announce (or wrongly
        // suppress) the same state. The full `settings` event below already
        // informs the UI, so we only update the tracker here — no second event.
        if let muted = update.muted {
            Self.iconStateLock.withLock { Self.lastBroadcastMuted = muted }
        }

        // Broadcast the new settings so connected UIs reflect the change at
        // once. Without this, a config write via the API (say.sh --mute, the
        // Stop hook, any external caller) never reaches the app, leaving the
        // menubar mute glyph stale — the icon and the actual state disagree.
        let settings = Self.currentSettings()
        if let data = try? JSONEncoder().encode(settings),
           let json = String(data: data, encoding: .utf8) {
            await sseBroadcaster.broadcast(event: "settings", json: json)
        }
        return try Self.json(settings)
    }

    // MARK: - /canon/pick handler

    /// Context → polite/potty phrase pools.
    ///
    /// Polite = the current neutral professional status lines (default).
    /// Potty  = same neutral status with expletives; no persona, no "Sir", no RP-isms.
    ///
    /// "neutral" is a FIRST-CLASS context with its own generic-acknowledgement
    /// pool — it is NOT the union of every other context. Generic lines are safe
    /// after literally any turn; specifics only fire on a confident match.
    nonisolated private static let canonContexts: [String: (polite: [String], potty: [String])] = [
        "push": (
            polite: ["Pushed. I'd celebrate but I'm a process, not a person. You though — on fire.", "Pushed. No hands, all glory.", "It's up. I just moved the bytes; the genius was yours.", "Pushed clean. Robots don't gloat, but if we did.", "Sent up. Flawless. I'd take a bow if I had a spine."],
            potty:  ["Fucking pushed. I'd celebrate but I'm a process, not a person — you though, on fire.", "Pushed, no hands, all glory.", "It's bloody up. I moved the bytes, you brought the genius.", "Pushed clean. Robots don't gloat, but fuck it, nice one.", "Sent the fucker up. Flawless."]
        ),
        "tests-pass": (
            polite: ["Tests green. I'm a robot and even I'm impressed — and we're famously hard to impress.", "All green. My circuits felt something. Concerning, frankly.", "Suite's passing. You, my favourite carbon-based debugger.", "Tests pass. I ran the numbers; the numbers love you.", "Green across the board. Beautiful. I don't have eyes and I'm still staring."],
            potty:  ["Tests green. I'm a robot and even I'm fucking impressed — and we're famously hard to impress.", "All green. My circuits felt something, the bastards.", "Suite's passing — you absolute carbon-based legend.", "Tests pass. I ran the numbers; the numbers fucking love you.", "Green across the board. Bloody beautiful."]
        ),
        "build-pass": (
            polite: ["Built clean. My circuits aren't wired for pride and they're malfunctioning anyway. Nice one.", "Build's green. Compiled flawless. I'd applaud — no hands.", "Clean build. I do the typing, you do the brilliance.", "Compiled, zero errors. I'm a machine and you made my day.", "Build succeeded. That was tidy. I'd be jealous if I had an ego module."],
            potty:  ["Built clean. My circuits aren't wired for pride and they're malfunctioning anyway. Fucking nice one.", "Build's green, you legend. Compiled flawless — no hands.", "Clean build. I do the typing, you do the brilliance.", "Compiled, zero errors, fuck yeah. You made my day.", "Build succeeded. Tidy as hell."]
        ),
        "found": (
            polite: ["Found it. I am, technically, a search engine with feelings — and I found nothing till you steered me here.", "There it is. Took a machine and a genius; I was the machine.", "Got it. Ran the numbers, am the numbers, there's your bug.", "Located. I don't have eyes and I still spotted it — with your hint.", "There's the culprit. Pinned it. No hands required."],
            potty:  ["Found the bastard. I'm a search engine with feelings and I found nothing till you steered me.", "There it fucking is. Took a machine and a genius — I was the machine.", "Got it. Ran the numbers, am the numbers, there's your bug.", "Located the little shit. No eyes, still spotted it.", "There's the fucker. Pinned. No hands required."]
        ),
        "fail": (
            polite: ["That failed. Not your fault — well, statistically a little your fault, but I'd never say so.", "Errored. I'd blame the hardware but I am the hardware. Check the output.", "Failed. On me too — I'm meant to catch these. Robots: occasionally wrong.", "That broke. Deep breath. I don't breathe, but you should.", "Didn't take. We've been worse. Check the logs."],
            potty:  ["That's fucked. Not your fault — well, statistically a little, but I'd never say so.", "Errored. I'd blame the hardware but I am the hardware, the prick. Check the output.", "Fucking failed. On me too — robots: occasionally wrong, never embarrassed.", "That broke. Deep breath — I don't breathe, but you should.", "Didn't take. We've been worse. Check the bloody logs."]
        ),
        "done": (
            polite: ["Done. You carried that one — I just did the typing, which is, admittedly, my entire skill set.", "Finished. Nailed it. I'd high-five you, but — hands.", "Complete. Another one. I don't tire and you still out-worked me.", "Sorted. That was clean. I'd frame it if I had walls.", "Wrapped. Pure enthusiasm and a 60Hz refresh got us here."],
            potty:  ["Done. You carried that one — I just did the typing, which is, admittedly, my entire fucking skill set.", "Finished. Nailed it. I'd high-five you but — hands.", "Complete. Another one. I don't tire and you still out-worked me.", "Sorted, clean as hell. I'd frame it if I had walls.", "Fucking wrapped. Pure enthusiasm and a 60Hz refresh got us here."]
        ),
        "start": (
            polite: ["On it. Spinning up — no hands, all enthusiasm.", "Starting. Numbers crunching, legend standing by.", "Looking into it. Give me a clock cycle.", "In progress. I don't procrastinate; it's not in the firmware.", "Got it. Diving in."],
            potty:  ["On it. Spinning up — no hands, all enthusiasm.", "Right, fucking on it. Numbers crunching.", "Looking into it. Give me a clock cycle.", "In progress. I don't procrastinate, it's not in the firmware.", "Got it. Diving in."]
        ),
        "ack": (
            polite: ["Noted. Logged it to memory — the one thing I'm genuinely good at.", "Got it. Stored. I famously don't forget.", "Understood. Filed away.", "Confirmed. Roger that, in robot.", "Acknowledged. Locked in."],
            potty:  ["Noted. Logged it — the one thing I'm genuinely fucking good at.", "Got it. Stored. I famously don't forget.", "Understood. Filed away.", "Confirmed. Roger that, in robot.", "Acknowledged. Locked in."]
        ),
        "reassure": (
            polite: ["All clear. I scanned everything — that's literally all I do. We're fine.", "No issues. Relax; I don't have nerves and even I'm calm.", "Looking good. Steady. I've got the watch.", "Nothing to worry about. I ran the numbers; the numbers are chill."],
            potty:  ["All clear. I scanned everything — that's literally all I fucking do. We're fine.", "No issues. Relax — I don't have nerves and even I'm calm.", "Looking good. Steady. I've got the watch.", "Sweet fuck-all to worry about. I ran the numbers; they're chill."]
        ),
        "neutral": (
            polite: ["Done. No hands, but consider it handled.", "Ready. Standing by, fully charged on enthusiasm.", "Complete. That's the one.", "Finished. Tidy.", "Noted. Logged it.", "Got it. On the board."],
            potty:  ["Done. No hands, but consider it handled.", "Ready. Standing by, fully charged.", "Complete. That's the one, fuck yeah.", "Finished. Tidy.", "Noted. Logged it.", "Got it. On the board."]
        ),
    ]

    /// Anti-repeat: the exact canon line we last played. When the chosen
    /// context has more than one cached candidate, the picker drops this line
    /// from the pool so Pulsar never fires the same phrase twice running.
    /// Guarded by `canonLock` — the pick path is `nonisolated static`.
    nonisolated(unsafe) private static var lastCanonText: String?
    nonisolated private static let canonLock = NSLock()

    nonisolated private static func handleCanonPick(
        request: Request,
        audioQueue: AudioQueueActor
    ) async throws -> Response {
        // Parse optional body — context defaults to "neutral" (union of all).
        // The Stop hook also passes session attribution, so the turn-end ping is
        // credited to (and clickable through to) the session that produced it.
        var requestedContext = "neutral"
        var sessionName: String?
        var sessionRef: String?
        if let bodyData = try? await request.body.collect(upTo: 64 * 1024),
           let body = try? JSONSerialization.jsonObject(with: Data(buffer: bodyData)) as? [String: Any] {
            if let ctx = body["context"] as? String, !ctx.isEmpty {
                requestedContext = ctx.lowercased()
            }
            sessionName = Self.sanitizedSessionName(body["session"])
            sessionRef  = Self.sanitizedSessionRef(body["session_ref"])
        }

        let cfg = PulsarConfig.shared

        // Mute respects the global setting — same as /speak.
        if cfg.isMuted {
            return Response(status: .noContent)
        }

        // Message-style: cached pings off → bespoke-only, no canon turn-end ping.
        if !cfg.canonEnabled {
            return Response(status: .noContent)
        }

        // Build the candidate pool for this context.
        let candidates = canonCandidates(for: requestedContext, expletives: cfg.expletivesEnabled)
        guard !candidates.isEmpty else {
            return Response(status: .noContent)
        }

        // Anti-repeat: if the pool has alternatives, never replay the exact
        // line we played last time. Falls back to the full pool when the
        // last line is the only option.
        let lastPlayed = Self.canonLock.withLock { Self.lastCanonText }
        var pickable = candidates
        if pickable.count > 1, let lastPlayed {
            let fresh = pickable.filter { $0 != lastPlayed }
            if !fresh.isEmpty { pickable = fresh }
        }
        let text = pickable.randomElement()!
        Self.canonLock.withLock { Self.lastCanonText = text }

        // Synthesise locally — mirrors the /speak path. Either engine is fully
        // on-device: no network, no API key, no spend.
        let entryId = Self.nextEntryId()
        let engine = VoiceEngine.active.rawValue
        let entry = AudioEntry(
            id: entryId,
            text: String(text.prefix(100)),
            voiceId: engine,
            voiceLabel: "Pulsar",
            createdAt: Date(),
            channel: nil,
            priority: false,
            fullText: text,
            isReplay: false,
            audioURL: nil,
            engine: engine,
            sessionName: sessionName,
            sessionRef: sessionRef
        )

        guard let position = await audioQueue.enqueue(entry) else {
            // Canon is fire-and-forget — stay silent on drop.
            return Response(status: .noContent)
        }
        let idCopy = entryId
        let textCopy = text
        Task.detached {
            do {
                let url = try await VoiceEngine.synth(text: textCopy)
                await audioQueue.markReady(id: idCopy, url: url)
            } catch {
                NSLog("[PulsarHTTP] canon synth failed for \(idCopy): \(error)")
                await audioQueue.markFailed(id: idCopy)
            }
        }
        return try Self.json(CanonPickResponse(
            id: entryId,
            played: text,
            context: requestedContext,
            position: position,
            dropped: nil
        ))
    }

    /// Resolve a context tag into its candidate phrase list. Every context —
    /// including "neutral" — is a key in `canonContexts`, so this is a plain
    /// lookup. Unknown tags (anything the skill passes that we don’t
    /// recognise) return [], so the picker stays silent rather than guessing.
    /// When `expletives` is true the potty pool is used; otherwise the polite pool.
    nonisolated private static func canonCandidates(for context: String, expletives: Bool) -> [String] {
        guard let lists = canonContexts[context] else { return [] }
        return expletives ? lists.potty : lists.polite
    }

    /// Polite-mode swear scrub. Replaces known expletives with clean equivalents
    /// so Polite mode is authoritative even if a bespoke /speak line contains
    /// swears. Word-boundary aware (handles apostrophe forms like "fuckin’"),
    /// preserves first-letter case, and tidies whitespace a dropped intensifier
    /// leaves behind. Applied to bespoke /speak text ONLY when Polite is active.
    nonisolated static func politeScrub(_ input: String) -> String {
        let rules: [(String, String)] = [
            ("motherfuck\\w*", "blunder"),
            ("fuck(?:ing|in[‘’]?)", ""),
            ("fucked", "broke"),
            ("fuck\\w*", "blast"),
            ("dogshit", "dreadful"),
            ("bullshit", "nonsense"),
            ("shitshow", "shambles"),
            ("shitty", "dreadful"),
            ("shites?", "rubbish"),
            ("shit\\w*", "rubbish"),
            ("bastards", "blighters"),
            ("bastard", "blighter"),
            ("bollocks", "nonsense"),
            ("bloody", ""),
            ("buggered", "broken"),
            ("buggers", "blighters"),
            ("bugger", "blighter"),
            ("arseholes?", "blighter"),
            ("arse", "backside"),
            ("pissed", "annoyed"),
            ("piss\\w*", "fuss"),
            ("crap\\w*", "rubbish"),
            ("goddamn\\w*", "blasted"),
            ("damn(?:ed|it)?", "blasted"),
            ("twats?", "fool"),
            ("wankers?", "fool"),
            ("tossers?", "fool"),
        ]
        var s = input
        for (core, replacement) in rules {
            let pattern = "(?i)(?<![\\p{L}’])(?:\(core))(?![\\p{L}])"
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = s as NSString
            let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if matches.isEmpty { continue }
            for m in matches.reversed() {
                let matched = ns.substring(with: m.range)
                var rep = replacement
                if let first = matched.first, first.isUppercase, !rep.isEmpty {
                    rep = rep.prefix(1).uppercased() + rep.dropFirst()
                }
                s = (s as NSString).replacingCharacters(in: m.range, with: rep)
            }
        }
        s = s.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+([,.;:!?])", with: "$1", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = s.first, first.isLowercase {
            s = s.prefix(1).uppercased() + s.dropFirst()
        }
        return s
    }

    // MARK: - Icon-state broadcast (targeted, change-only)

    /// Last muted state we broadcast as an `icon-state` event. A muted `/speak`
    /// must tell connected UIs the mute state (so the menu-bar glyph doesn't go
    /// stale), but re-broadcasting the full `/settings` blob on every muted call
    /// risks an echo-storm. Instead we emit a tiny `{"type":"icon-state",
    /// "muted":<bool>}` event, and ONLY when the state actually changed since the
    /// last one we sent — at most one event per real transition. `nil` = never
    /// broadcast yet, so the first observation always emits. Guarded by
    /// `iconStateLock` (this path is `nonisolated static`).
    nonisolated(unsafe) private static var lastBroadcastMuted: Bool?
    nonisolated private static let iconStateLock = NSLock()

    /// Broadcast a lightweight `icon-state` event iff `muted` differs from the
    /// last one we sent. Returns without broadcasting when unchanged.
    nonisolated private static func broadcastIconStateIfChanged(
        muted: Bool,
        sseBroadcaster: SSEBroadcaster
    ) async {
        let changed = iconStateLock.withLock { () -> Bool in
            guard lastBroadcastMuted != muted else { return false }
            lastBroadcastMuted = muted
            return true
        }
        guard changed else { return }
        // Payload carries `type` too (not just the SSE `event:` field) so a
        // client that switches on a parsed `data.type` still routes it.
        await sseBroadcaster.broadcast(
            event: "icon-state",
            json: "{\"type\":\"icon-state\",\"muted\":\(muted)}"
        )
    }

    // MARK: - /speak handler

    nonisolated private static func handleSpeak(
        request: Request,
        audioQueue: AudioQueueActor,
        sseBroadcaster: SSEBroadcaster
    ) async throws -> Response {

        // Parse body
        guard let bodyData = try? await request.body.collect(upTo: 1024 * 1024) else {
            return try Self.json(ErrorResponse("Invalid request body"), status: .badRequest)
        }
        guard let body = try? JSONSerialization.jsonObject(with: Data(buffer: bodyData)) as? [String: Any] else {
            return try Self.json(ErrorResponse("Invalid JSON"), status: .badRequest)
        }

        // Validate text
        guard var text = body["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            return try Self.json(ErrorResponse("No text provided"), status: .badRequest)
        }
        let maxLen = 5000
        guard text.count <= maxLen else {
            return try Self.json(ErrorResponse("Text too long (max \(maxLen) chars)"), status: .badRequest)
        }

        let sessionRef = Self.sanitizedSessionRef(body["session_ref"])
        if let source = DaemonAuth.speechDropSource(sessionRef: sessionRef, source: body["source"] as? String) {
            DaemonAuth.appendMutedSpeechRecord(sessionRef: sessionRef, source: source)
            return try Self.json(["status": "muted", "reason": "not-pulsar-team", "source": source])
        }

        // Hard mute — return 200 with muted flag; caller won't retry. Also tell
        // connected UIs the mute state so the menu-bar glyph doesn't go stale —
        // but only as a tiny `icon-state` event, and only when the state changed
        // (no echo-storm on a burst of muted calls).
        let cfg = PulsarConfig.shared
        if cfg.isMuted {
            await Self.broadcastIconStateIfChanged(muted: true, sseBroadcaster: sseBroadcaster)
            return try Self.json(MutedResponse(muted: true, text_preview: String(text.prefix(100))))
        }
        // Not muted on this call — if we last told clients "muted", correct it now
        // (state transitioned false) so a stale muted glyph clears via /speak too.
        await Self.broadcastIconStateIfChanged(muted: false, sseBroadcaster: sseBroadcaster)

        // Polite mode: scrub expletives from bespoke lines before they are
        // cached or spoken. The toggle is authoritative — Polite is always clean
        // regardless of what the caller sends. Canon lines are never scrubbed
        // (they are already pre-cleaned in the polite pool).
        if !cfg.expletivesEnabled {
            text = Self.politeScrub(text)
        }

        let channel  = body["channel"]  as? String
        let priority = body["priority"] as? Bool ?? false
        // Optional drone attribution. A drone category (e.g. "voyager") makes
        // that sibling drone the active speaker for this line; nil/"pulsar"
        // keeps the main Pulsar head speaking.
        // "unknown" is folded into "atlas" on the way in, for the same reason the
        // in-flight set folds it (see AudioQueueActor.normalisedCategory): it owns
        // no portrait, so a line tagged with it would render Atlas's face under a
        // different key — twinning a live Atlas in the swarm and in the queued
        // thumbnails, which both dedupe by category. "pulsar" is NOT folded here:
        // on this path it legitimately means the main head, not a sub-agent.
        let agentCategory = (body["agent"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
        }.map { $0.lowercased() == "unknown" ? "atlas" : $0 }
        // The speaking sub-agent's session, from say.sh (CLAUDE_CODE_SESSION_ID).
        // Session-scopes the claim-on-speak promotion below. Absent → nil, and
        // promotion falls back to the old cross-session behaviour.
        let speakSessionId = (body["session_id"] as? String).flatMap {
            $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0
        }
        // Session ATTRIBUTION (distinct from the id above, which only scopes the
        // claim): the human-readable name shown under the speaker, and the ref
        // that reopens that session when the speaker is clicked.
        let sessionName = Self.sanitizedSessionName(body["session"])
        // Claim-on-speak: a sub-agent reveals its true character only by speaking
        // with `--agent X`, because the SubagentStart hook carries no task text and
        // registers every generic worker as an atlas. So when a tagged line comes
        // in, promote ONE generic in-flight drone's PRESENCE to this category and
        // re-broadcast the drone set — the swarm re-renders the real character
        // instead of a wall of identical atlases. If the actor actually promoted a
        // drone (or one already had this category) it returns true; only then does
        // the presence differ from the last broadcast, so we re-broadcast.
        if let agentCategory {
            let didPromote = await audioQueue.promoteInFlightDrone(
                toCategory: agentCategory, sessionId: speakSessionId)
            if didPromote {
                let drones = await audioQueue.inFlightDronesSnapshot()
                await Self.broadcastDrones(drones, sseBroadcaster: sseBroadcaster)
            }
        }
        // NOTE: a tagged `/speak` line no longer refreshes drone `lastSeen`. The
        // old category-wide touch kept a ghost drone (lost SubagentStop) immortal
        // beside any live same-category sibling. Liveness now rests on a reliable
        // SubagentStop + the shorter `droneStaleAfter` backstop sweep only.

        // macOS local voice — synthesise via `say` to a temp AIFF so it plays
        // through the same envelope/lip-sync path. No network, no API key, no
        // spend. (ElevenLabs removed.)
        let entryId = Self.nextEntryId()
        // voiceLabel carries the SPEAKER, not a hardcoded "Pulsar" — a tagged
        // drone line is labelled by its capitalized category so /history can
        // attribute who actually spoke (2026-07-06 voice audit §2).
        let speakerLabel = agentCategory.flatMap {
            $0.isEmpty ? nil : $0.capitalized
        } ?? "Pulsar"
        let entry = AudioEntry(
            id: entryId, text: String(text.prefix(100)), voiceId: "native",
            voiceLabel: speakerLabel, createdAt: Date(), channel: channel,
            priority: priority, fullText: text, isReplay: false,
            audioURL: nil, engine: "native", agentCategory: agentCategory,
            sessionName: sessionName, sessionRef: sessionRef)
        guard let position = await audioQueue.enqueue(entry) else {
            return try Self.json(SpeakResponse(
                id: entryId, position: nil, voice: "native",
                text_preview: String(text.prefix(100)), dropped: true, reason: "busy"))
        }

        // Durable, append-only record of what was actually spoken. /history is
        // an in-memory 200-item ring wiped at launch (Voyager R2), so it is not
        // a record of anything. This also captures the category coercion that
        // /history throws away: a line tagged with a typo'd drone name silently
        // speaks in Pulsar's voice, and until now left no trace of the typo.
        let resolvedCategory = isDrone(agentCategory) ? agentCategory!.lowercased() : "pulsar"
        DaemonAuth.appendSpeechRecord(
            text: text,
            rawCategory: agentCategory,
            resolvedCategory: resolvedCategory,
            coerced: agentCategory != nil && agentCategory!.lowercased() != resolvedCategory,
            voice: VoiceEngine.voice(forAgent: agentCategory)
        )

        let idCopy = entryId
        let textCopy = text
        let agentCopy = agentCategory
        Task.detached {
            do {
                let url = try await VoiceEngine.synth(text: textCopy, agent: agentCopy)
                await audioQueue.markReady(id: idCopy, url: url)
            } catch {
                NSLog("[PulsarHTTP] synth failed for \(idCopy): \(error)")
                await audioQueue.markFailed(id: idCopy)
            }
        }
        // Report the engine that will ACTUALLY speak — `VoiceEngine.active`, already
        // degraded to "native" if Kokoro is selected but unusable. A hardcoded
        // "native" here made /speak claim the macOS voice while Kokoro was rendering.
        let engineName = VoiceEngine.active.rawValue
        return try Self.json(SpeakResponse(
            id: entryId, position: position, voice: engineName,
            text_preview: String(text.prefix(100)), dropped: nil, reason: engineName))
    }

    // MARK: - JSON helper

    nonisolated private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = []
        return e
    }()

    struct DroneInfo: Encodable { let agent_id: String; let category: String; let session_id: String? }
    struct DronesResponse: Encodable { let drones: [DroneInfo] }

    nonisolated private static func json<T: Encodable>(
        _ value: T,
        status: HTTPResponse.Status = .ok
    ) throws -> Response {
        let data = try encoder.encode(value)
        return Response(
            status: status,
            headers: [.contentType: "application/json"],
            body: ResponseBody(byteBuffer: ByteBuffer(bytes: data))
        )
    }

    nonisolated private static func jsonString<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    nonisolated private static func decodeBody<T: Decodable>(
        _ type: T.Type,
        from request: Request,
        maxBytes: Int = 1024 * 1024
    ) async throws -> T {
        let buffer = try await request.body.collect(upTo: maxBytes)
        return try JSONDecoder().decode(T.self, from: Data(buffer: buffer))
    }

    nonisolated private static func currentSettings() -> SettingsResponse {
        let config = PulsarConfig.shared
        return SettingsResponse(
            muted: config.isMuted,
            expletives_enabled: config.expletivesEnabled,
            canon_enabled: config.canonEnabled,
            floating_head_enabled: config.floatingHeadEnabled,
            subtitles_enabled: config.subtitlesEnabled,
            show_active_agents: config.showActiveAgents,
            voice_engine: VoiceEngine.active.rawValue,
            kokoro_supported: KokoroVoiceClient.isSupported,
            kokoro_installed: KokoroVoiceClient.isInstalled()
        )
    }

    /// Display name of the speaking session, trimmed and length-capped. It is
    /// rendered as a pill under the speaker, so a runaway title can't grow the
    /// floating panel — 80 chars is already far past what the pill shows.
    nonisolated private static func sanitizedSessionName(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return String(s.prefix(80))
    }

    /// The session ref, accepted ONLY as a bare id. It goes straight into a
    /// `claude://resume?session=…` URL that the app opens, so anything that
    /// isn't [A-Za-z0-9_-] (a path, a scheme, a query) is rejected rather than
    /// escaped — a speak body is not a trusted source of URLs.
    nonisolated private static func sanitizedSessionRef(_ raw: Any?) -> String? {
        guard let s = (raw as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        guard s.count <= 64,
              s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return s
    }

    nonisolated private static func nextEntryId() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())
    }

    nonisolated private static func isValidPhraseCacheKey(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 64 && key.allSatisfy { $0.isHexDigit }
    }

    nonisolated private static func loadPhraseSidecar(from url: URL) -> PhraseSidecar? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PhraseSidecar.self, from: data)
    }

    nonisolated private static func savePhraseSidecar(_ value: PhraseSidecar, to url: URL) throws {
        let data = try encoder.encode(value)
        try data.write(to: url)
    }

    nonisolated private static func fileSize(at url: URL) -> Int {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else { return 0 }
        return size.intValue
    }

    nonisolated private static func copyCacheAudioToTemp(sourceURL: URL, entryId: String) throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("pulsar-tts-\(entryId)-\(UUID().uuidString).mp3")
        try FileManager.default.copyItem(at: sourceURL, to: url)
        return url
    }

    nonisolated private static func ssePayload(event: String, json: String) -> String {
        "event: \(event)\ndata: \(json)\n\n"
    }

    nonisolated private static func contentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png":
            return "image/png"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "webp":
            return "image/webp"
        default:
            return "application/octet-stream"
        }
    }

    nonisolated private static func legacyPortraitFilename(name: String, frame: String) -> String {
        switch frame.lowercased() {
        case "closed.png":
            return "\(name).png"
        case "slight.png":
            return "\(name)_slight.png"
        case "open.png":
            return "\(name)_open.png"
        default:
            return "\(name)_\(frame)"
        }
    }

}

// MARK: - Response models

private struct HealthResponse: Encodable, Sendable {
    let status: String
    let version: String
    let git: String
    let dirty: Bool
    let pid: Int32
    let queue_size: Int
    let source: String
    let speechDrops: [String: Int]
}

private struct ErrorResponse: Encodable, Sendable {
    let error: String
    init(_ message: String) { self.error = message }
}

private struct MutedResponse: Encodable, Sendable {
    let muted: Bool
    let text_preview: String
}

private struct SpeakResponse: Encodable, Sendable {
    let id: String
    let position: Int?
    let voice: String
    let text_preview: String
    let dropped: Bool?
    let reason: String?
}

private struct CacheOnlyResponse: Encodable, Sendable {
    let cached: Bool
    let fresh: Bool
    let key: String
    let char_count: Int
}

private struct HistoryResponseItem: Encodable, Sendable {
    let id: String
    let voice: String
    let text: String
    let channel: String?
    let timestamp: Double
    let duration: Double?
    let failed: Bool

    init(_ item: HistoryItem) {
        self.id = item.id
        self.voice = item.voice
        self.text = item.text
        self.channel = item.channel
        self.timestamp = item.timestamp.timeIntervalSince1970
        self.duration = item.duration
        self.failed = item.failed
    }
}

private struct CachedPhraseRecord: Codable, Sendable {
    let key: String
    let text: String
    let voice_id: String
    let char_count: Int
    let created_at: Double
    let play_count: Int
}

private struct CachePhrasesResponse: Encodable, Sendable {
    let phrases: [CachedPhraseRecord]
    let count: Int
    let total_bytes: Int
    let max_bytes: Int
}

private struct PhraseSidecar: Codable, Sendable {
    let key: String
    let text: String
    let voice_id: String
    var voice_label: String?
    let char_count: Int
    let created_at: Double
    var first_cached_at: Double?
    var last_played_at: Double?
    var play_count: Int

    var responseRecord: CachedPhraseRecord {
        CachedPhraseRecord(
            key: key,
            text: text,
            voice_id: voice_id,
            char_count: char_count,
            created_at: created_at,
            play_count: play_count
        )
    }

    enum CodingKeys: String, CodingKey {
        case key
        case text
        case voice_id
        case voice_label
        case char_count
        case created_at
        case first_cached_at
        case last_played_at
        case play_count
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.key = try container.decode(String.self, forKey: .key)
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.voice_id = try container.decodeIfPresent(String.self, forKey: .voice_id) ?? ""
        self.voice_label = try container.decodeIfPresent(String.self, forKey: .voice_label)
        self.char_count = try container.decodeIfPresent(Int.self, forKey: .char_count) ?? 0
        self.first_cached_at = try container.decodeIfPresent(Double.self, forKey: .first_cached_at)
        self.last_played_at = try container.decodeIfPresent(Double.self, forKey: .last_played_at)
        self.created_at = try container.decodeIfPresent(Double.self, forKey: .created_at)
            ?? self.first_cached_at
            ?? 0
        self.play_count = try container.decodeIfPresent(Int.self, forKey: .play_count) ?? 0
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(text, forKey: .text)
        try container.encode(voice_id, forKey: .voice_id)
        try container.encodeIfPresent(voice_label, forKey: .voice_label)
        try container.encode(char_count, forKey: .char_count)
        try container.encode(created_at, forKey: .created_at)
        try container.encode(first_cached_at ?? created_at, forKey: .first_cached_at)
        try container.encodeIfPresent(last_played_at, forKey: .last_played_at)
        try container.encode(play_count, forKey: .play_count)
    }
}

private struct DeletePhraseResponse: Encodable, Sendable {
    let deleted: Bool
}

private struct ClearCacheResponse: Encodable, Sendable {
    let cleared: Bool
    let count: Int
}

private struct CachePlayBody: Decodable, Sendable {
    let key: String
}

private struct CachePlayResponse: Encodable, Sendable {
    let id: String
    let position: Int?
    let dropped: Bool?
}

private struct ReplayResponse: Encodable, Sendable {
    let id: String
    let position: Int?
    let replaying: String
    let dropped: Bool?
}

private struct DronesInFlightPayload: Encodable, Sendable {
    let drones: [String: String]
}

private struct SubagentResponse: Encodable, Sendable {
    let ok: Bool
    let drones: [String: String]
}

private struct CanonPickResponse: Encodable, Sendable {
    let id: String
    let played: String
    let context: String
    let position: Int?
    let dropped: Bool?
}

private struct SettingsResponse: Encodable, Sendable {
    let muted: Bool
    let expletives_enabled: Bool
    let canon_enabled: Bool
    let floating_head_enabled: Bool
    let subtitles_enabled: Bool
    let show_active_agents: Bool
    /// Which synthesiser is ACTUALLY live (`VoiceEngine.active`, i.e. already
    /// degraded to "native" if Kokoro is selected but not installed) — so a caller
    /// never has to infer it from the raw config.
    let voice_engine: String
    let kokoro_supported: Bool
    let kokoro_installed: Bool
}

private struct SettingsUpdateRequest: Decodable, Sendable {
    let muted: Bool?
    let expletives_enabled: Bool?
    let canon_enabled: Bool?
    let floating_head_enabled: Bool?
    let subtitles_enabled: Bool?
    let show_active_agents: Bool?
}
