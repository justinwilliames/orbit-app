// DroneLifecycleTests.swift — standalone test harness for the AudioQueueActor
// in-flight sub-agent drone lifecycle.
//
// WHY A STANDALONE HARNESS (not `swift test` / XCTest):
// The build machine has Command Line Tools only (no full Xcode). That toolchain
// ships neither XCTest nor Swift Testing on the SwiftPM module search path, so a
// `.testTarget` fails to resolve `import XCTest`/`import Testing`. Rather than
// restructure the (Sparkle/rpath-sensitive) app build, this harness compiles the
// REAL AudioQueueActor + PulsarConfig sources (no duplication — the tests
// exercise the shipping code) together with a tiny built-in assert framework and
// runs as a plain executable. See scripts/run-tests.sh for the swiftc call.
//
// NativeVoiceClient is stubbed below rather than compiled: the actor references
// it ONLY from its audio-playback path (speakNative), which these lifecycle
// tests never invoke, and the real NativeVoiceClient drags in DroneRegistry +
// the SwiftUI colour stack. The stub satisfies the compiler with zero
// behavioural impact on the drone-lifecycle logic under test.
//
// It drives the actor directly via its internal test seams — no audio worker, no
// `afplay`, no live daemon — and points the drone store at a per-test temp file
// via `setDronesStoreOverride`, so the real repo-cache `cache/drones.json` and
// the running app are never touched.

import Foundation

// MARK: - Stub for the audio-only NativeVoiceClient dependency (see header note)

enum NativeVoiceClient {
    static let defaultRate = 168
    static func bestVoice() -> String { "Daniel" }
}

// MARK: - Minimal assertion harness

actor TestReport {
    private(set) var passed = 0
    private(set) var failed = 0
    private var failures: [String] = []

    func ok(_ cond: Bool, _ msg: String) {
        if cond { passed += 1 }
        else { failed += 1; failures.append(msg); print("  ✘ \(msg)") }
    }

    func summary() -> (Int, Int, [String]) { (passed, failed, failures) }
}

let report = TestReport()

func expect(_ cond: Bool, _ msg: String) async { await report.ok(cond, msg) }

/// Run a named test closure, printing its heading.
func test(_ name: String, _ body: () async -> Void) async {
    print("• \(name)")
    await body()
}

// MARK: - Fixtures

func makeActor() async -> (AudioQueueActor, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("drone-tests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = dir.appendingPathComponent("drones.json")
    let actor = AudioQueueActor()
    await actor.setDronesStoreOverride(store)
    return (actor, store)
}

/// Hand-write a drones.json with one drone at an explicit lastSeen, so restore
/// gives that drone a deterministic (e.g. ancient) timestamp.
func writeStore(_ url: URL, id: String, category: String, lastSeen: Date) {
    let payload: [String: [String: Any]] = [
        id: ["category": category, "lastSeen": lastSeen.timeIntervalSince1970],
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload)
    try! data.write(to: url)
}

// MARK: - Tests

func runAll() async {
    // 1. add then remove while NOT speaking → removed immediately
    await test("removeWhileNotSpeaking → removes immediately") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "a1", category: "voyager")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == "voyager", "added drone present")
        let removedNow = await actor.removeInFlightDrone(id: "a1")
        await expect(removedNow, "not speaking → removal returns true")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == nil, "drone gone")
        await expect(await actor._test_isPending(id: "a1") == false, "not left pending")
    }

    // 2. remove while its category IS speaking → deferred, then flushed
    await test("removeWhileSpeaking → deferred, then flushed") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "a1", category: "voyager")
        await actor._test_setSpeakingCategory("voyager")
        let removedNow = await actor.removeInFlightDrone(id: "a1")
        await expect(removedNow == false, "speaking → deferred, returns false")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == "voyager", "stays while speaking")
        await expect(await actor._test_isPending(id: "a1"), "marked pending")
        await actor._test_setSpeakingCategory(nil)
        let flushed = await actor.flushDeferredRemovals()
        await expect(flushed != nil, "flush returns snapshot when it removes")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == nil, "removed once speech ended")
    }

    // 2b. deferral holds while a same-category line is still QUEUED
    await test("flush holds while same-category line still queued") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "a1", category: "voyager")
        await actor._test_setSpeakingCategory("voyager")
        _ = await actor.removeInFlightDrone(id: "a1")
        await actor._test_setSpeakingCategory(nil)
        await actor._test_appendQueuedCategory("voyager")
        let flushedEarly = await actor.flushDeferredRemovals()
        await expect(flushedEarly == nil, "same-category still queued → deferral holds")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == "voyager", "drone retained")
    }

    // 3. sweepStaleDrones with injected clock
    await test("sweepStaleDrones evicts stale, keeps fresh") {
        let (actor, store) = await makeActor()
        let ancient = Date().addingTimeInterval(-(AudioQueueActor.droneStaleAfter + 300))
        writeStore(store, id: "old", category: "voyager", lastSeen: ancient)
        await actor.restoreInFlight()
        await actor.addInFlightDrone(id: "fresh", category: "sentinel")
        let swept = await actor.sweepStaleDrones(now: Date())
        await expect(swept != nil, "stale drone evicted → broadcast")
        let snap = await actor.inFlightDronesSnapshot()
        await expect(snap["old"] == nil, "stale drone evicted")
        await expect(snap["fresh"] == "sentinel", "fresh drone survives")
    }

    await test("sweep with nothing stale → nil (no broadcast)") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "a1", category: "voyager")
        await expect(await actor.sweepStaleDrones(now: Date()) == nil, "fresh → no eviction")
    }

    // 4. restoreInFlight round-trip — category + lastSeen preserved (promoted stays)
    await test("restore round-trip preserves category + lastSeen") {
        let (actor, store) = await makeActor()
        await actor.addInFlightDrone(id: "p1", category: "atlas")
        _ = await actor.promoteInFlightDrone(toCategory: "nebula")
        await actor.addInFlightDrone(id: "p2", category: "echo")
        let beforeSeen = await actor._test_lastSeen(id: "p2")
        await expect(beforeSeen != nil, "p2 has lastSeen")
        await actor.flushPersistForTests()

        let restored = AudioQueueActor()
        await restored.setDronesStoreOverride(store)
        await restored.restoreInFlight()
        let snap = await restored.inFlightDronesSnapshot()
        await expect(snap["p1"] == "nebula", "promoted category restored, NOT reverted to atlas")
        await expect(snap["p2"] == "echo", "plain category restored")
        let afterSeen = await restored._test_lastSeen(id: "p2")
        let delta = abs((afterSeen?.timeIntervalSince1970 ?? -1) - (beforeSeen?.timeIntervalSince1970 ?? 0))
        await expect(afterSeen != nil && delta < 0.001, "lastSeen preserved through round-trip")
    }

    // A store written by an OLDER build can hold a "pulsar" entry. restoreInFlight
    // assigns `inFlight` directly, so it bypasses both the /subagent/start degrade
    // and addInFlightDrone's guard — without normalising here, that entry puts a
    // second centre back in the orbit on every launch, surviving restarts.
    await test("restore normalises legacy \"pulsar\"/\"unknown\" entries (no twin resurrection)") {
        let (_, store) = await makeActor()
        let legacy = """
        {"old1":{"category":"pulsar","lastSeen":\(Date().timeIntervalSince1970),"sessionId":"s1"},\
        "old3":{"category":"unknown","lastSeen":\(Date().timeIntervalSince1970),"sessionId":"s1"},\
        "old2":{"category":"voyager","lastSeen":\(Date().timeIntervalSince1970),"sessionId":"s1"}}
        """
        try? legacy.write(to: store, atomically: true, encoding: .utf8)

        let restored = AudioQueueActor()
        await restored.setDronesStoreOverride(store)
        await restored.restoreInFlight()
        let snap = await restored.inFlightDronesSnapshot()
        await expect(snap["old1"] == "atlas", "legacy pulsar entry restores as atlas")
        await expect(snap["old3"] == "atlas", "legacy unknown entry restores as atlas — no borrowed face")
        await expect(snap["old2"] == "voyager", "real category survives restore untouched")
    }

    // 5. promote — generic promoted; already-labelled is a no-op; empty/pulsar never
    await test("promote: generic promoted, labelled is a no-op") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "g1", category: "atlas")
        let promoted = await actor.promoteInFlightDrone(toCategory: "nova")
        await expect(promoted, "generic atlas promoted → true")
        await expect(await actor.inFlightDronesSnapshot()["g1"] == "nova", "g1 now nova")
        let again = await actor.promoteInFlightDrone(toCategory: "nova")
        await expect(again == false, "already present → no-op false")
        let novaCount = await actor.inFlightDronesSnapshot().values.filter { $0 == "nova" }.count
        await expect(novaCount == 1, "no duplicate nova")
        await expect(await actor.promoteInFlightDrone(toCategory: "") == false, "empty never promotes")
        await expect(await actor.promoteInFlightDrone(toCategory: "pulsar") == false, "pulsar never promotes")
    }

    await test("promote prefers same-session generic") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "genA", category: "atlas", sessionId: "A")
        await actor.addInFlightDrone(id: "genB", category: "atlas", sessionId: "B")
        let promoted = await actor.promoteInFlightDrone(toCategory: "echo", sessionId: "B")
        await expect(promoted, "promoted within session B")
        let snap = await actor.inFlightDronesSnapshot()
        await expect(snap["genB"] == "echo", "same-session generic claimed")
        await expect(snap["genA"] == "atlas", "other session's generic untouched")
    }

    // 6. Regression guard — re-register clears pendingRemoval
    await test("re-registration clears pendingRemoval (not evicted by flush)") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "a1", category: "voyager")
        await actor._test_setSpeakingCategory("voyager")
        _ = await actor.removeInFlightDrone(id: "a1")
        await expect(await actor._test_isPending(id: "a1"), "deferred → pending")
        await actor.addInFlightDrone(id: "a1", category: "voyager")   // re-register
        await expect(await actor._test_isPending(id: "a1") == false, "re-register clears pending")
        await actor._test_setSpeakingCategory(nil)
        let flushed = await actor.flushDeferredRemovals()
        await expect(flushed == nil, "nothing pending → flush removes nothing")
        await expect(await actor.inFlightDronesSnapshot()["a1"] == "voyager", "re-registered drone survives")
    }

    await test("re-registration does not demote a promoted label") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "d1", category: "atlas")
        _ = await actor.promoteInFlightDrone(toCategory: "nova")
        await expect(await actor.inFlightDronesSnapshot()["d1"] == "nova", "promoted to nova")
        await actor.addInFlightDrone(id: "d1", category: "atlas")   // generic re-start
        await expect(await actor.inFlightDronesSnapshot()["d1"] == "nova", "generic re-start doesn't demote")
    }

    // Twin guard. The swarm draws one head per CATEGORY, so any category without
    // its own portrait borrows another's — and renders as that drone's double the
    // moment the lender is in flight too. "pulsar" borrowed the centre's face
    // (two Pulsars); "unknown" then borrowed Atlas's (two Atlases, live set
    // {3× atlas, 1× unknown}, 2026-08-21). Both must land on "atlas", which owns
    // its art: presence kept, face unique, still claimable on speak.
    await test("generic categories normalise to atlas (no duplicate face)") {
        let (actor, _) = await makeActor()
        await actor.addInFlightDrone(id: "p1", category: "pulsar")
        await expect(await actor.inFlightDronesSnapshot()["p1"] == "atlas",
                     "pulsar → atlas, never a second centre")
        await actor.addInFlightDrone(id: "p2", category: "  PULSAR  ")
        await expect(await actor.inFlightDronesSnapshot()["p2"] == "atlas",
                     "case/whitespace variants normalise too")
        await actor.addInFlightDrone(id: "p3", category: "")
        await expect(await actor.inFlightDronesSnapshot()["p3"] == "atlas",
                     "empty category → atlas, not a blank centre")
        await actor.addInFlightDrone(id: "p4", category: "Unknown")
        await expect(await actor.inFlightDronesSnapshot()["p4"] == "atlas",
                     "unknown → atlas: no category may render a borrowed face")
        // Normalised-to-generic must stay claimable, or a real --agent line
        // later in that sub-agent's run could never fix the face.
        _ = await actor.promoteInFlightDrone(toCategory: "nova")
        let claimed = await actor.inFlightDronesSnapshot().values.contains("nova")
        await expect(claimed, "normalised drone is still promotable on speak")
        // A real drone category is untouched by the guard.
        await actor.addInFlightDrone(id: "v1", category: "Voyager")
        await expect(await actor.inFlightDronesSnapshot()["v1"] == "voyager",
                     "real categories pass through (lowercased)")
    }

    // 7. Idempotent removal — removing an absent id returns false
    await test("removing an absent id returns false") {
        let (actor, _) = await makeActor()
        let removed = await actor.removeInFlightDrone(id: "ghost")
        await expect(removed == false, "absent id → not removed")
    }

    // sweep idempotence — second sweep of same state does not re-broadcast
    await test("second sweep of same state returns nil") {
        let (actor, store) = await makeActor()
        let ancient = Date().addingTimeInterval(-(AudioQueueActor.droneStaleAfter + 300))
        writeStore(store, id: "old", category: "voyager", lastSeen: ancient)
        await actor.restoreInFlight()
        await expect(await actor.sweepStaleDrones(now: Date()) != nil, "first sweep evicts")
        await expect(await actor.sweepStaleDrones(now: Date()) == nil, "second sweep → nil")
    }

    // MARK: - Mute: immediate silence, held queue (BUG 2 + 2026-07-30 revision)
    //
    // `muteNow` is the actor half of the immediate-mute path: kill the current
    // playback (no live process in a test, so that's a no-op) while HOLDING every
    // still-queued waiter. Mute is pause, not destruction — a parallel session's
    // brief mute/unmute dance must not vaporise another session's queued run (the
    // second roll-call killer). Silence-while-muted is enforced by the worker's
    // pause + playEntry's mute-gate, not by dropping the queue; a LONG mute still
    // self-clears via the progress-gated stale purge.

    await test("muteNow HOLDS queued lines (mute is pause, not destruction)") {
        let (actor, _) = await makeActor()
        await actor._test_appendQueuedCategory("voyager")
        await actor._test_appendQueuedCategory("nova")
        await actor._test_appendQueuedCategory("echo")
        await expect(await actor._test_queueDepth() == 3, "three lines queued")
        await actor.muteNow()
        await expect(await actor._test_queueDepth() == 3, "muteNow held all queued lines for unmute")
    }

    // The cycle-1 regression, guarded. resumeAfterUnmute() must re-stamp the
    // drain-progress marker: a pause makes no progress by definition, so after a
    // mute longer than the staleness window the purge gate would be wide open and
    // the re-armed worker's first iteration deleted every held line ("resuming 9
    // held line(s)" followed immediately by 9 purges). Asserting the STAMP rather
    // than the drained queue keeps this deterministic — the worker's own
    // progress-stamping can only make the marker fresher, never staler.
    await test("resumeAfterUnmute re-stamps drain progress (held lines survive a long mute)") {
        let (actor, _) = await makeActor()
        await actor._test_appendQueuedCategory("voyager")
        await actor._test_appendQueuedCategory("meridian")
        await actor.muteNow()
        await expect(await actor._test_queueDepth() == 2, "two lines held through the mute")
        await actor._test_ageDrainProgress(seconds: 90)
        await expect(await actor._test_drainProgressAge() > 60, "mute went quiet past the 60s window")
        await actor.resumeAfterUnmute()
        await expect(await actor._test_drainProgressAge() < 5, "unmute re-stamped progress — purge gate stays shut")
    }

    await test("resumeAfterUnmute on an empty queue does NOT stamp (nothing to resume)") {
        let (actor, _) = await makeActor()
        await actor._test_ageDrainProgress(seconds: 90)
        await actor.resumeAfterUnmute()
        await expect(await actor._test_drainProgressAge() > 60, "empty queue → guard returns early, marker untouched")
    }

    await test("muteNow on an empty queue is a safe no-op") {
        let (actor, _) = await makeActor()
        await expect(await actor._test_queueDepth() == 0, "starts empty")
        await actor.muteNow()  // must not crash / underflow
        await expect(await actor._test_queueDepth() == 0, "still empty, no throw")
    }

    // MARK: - PulsarConfig: Fix 2 (set() preserves siblings) + Fix 3 (migration)
    //
    // Config-only cases use explicit temporary roots. The queue's shared config
    // stays at the process-wide throwaway root seeded by main for its whole lifetime.

    // Default native voice (BUG 1): out-of-box, no PULSAR_NATIVE_VOICE is set, so
    // `nativeVoiceChoice` is empty → the resolver falls through to the BASE name
    // (Daniel), never an Enhanced/Premium variant a stock Mac lacks. This asserts
    // the config precondition that keeps the default a base voice; the resolver
    // itself (NativeVoiceClient, AVFoundation-backed) can't run in this harness.
    await test("default native voice is unset → base (BUG 1)") {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-voice-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = PulsarConfig(storageRoot: dir)
        unsetenv("PULSAR_NATIVE_VOICE")  // no env override either

        // A fresh config with NO voice key — the stock out-of-box shape.
        let seed: [String: Any] = ["PULSAR_MUTED": "0"]
        try! JSONSerialization.data(withJSONObject: seed).write(to: cfg.configPath)
        cfg.reload()

        await expect(cfg.nativeVoiceChoice.isEmpty,
                     "no explicit choice → empty (resolver uses base Daniel, not Enhanced)")

        // An EXPLICIT opt-in is preserved verbatim (honoured only if installed at
        // speak time — checked in NativeVoiceClient.resolvedRespectingChoice).
        try! cfg.set("PULSAR_NATIVE_VOICE", value: "Daniel (Enhanced)")
        cfg.reload()
        await expect(cfg.nativeVoiceChoice == "Daniel (Enhanced)",
                     "explicit Enhanced opt-in is retained")

        // Keep the process-wide throwaway storage root for every remaining test.
    }

    await test("set() preserves a Bool-valued sibling key (Fix 2)") {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-set-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = PulsarConfig(storageRoot: dir)

        // A config whose sibling holds a real JSON Bool (not a string) — the exact
        // shape the old strict `as? [String: String]` cast returned nil on, then
        // clobbered on the next write.
        let seed: [String: Any] = ["PULSAR_MUTED": true, "PULSAR_NATIVE_VOICE": "Trinoids"]
        let seedData = try! JSONSerialization.data(withJSONObject: seed)
        try! seedData.write(to: cfg.configPath)

        try! cfg.set("PULSAR_EXPLETIVES", value: "1")

        let after = try! JSONSerialization.jsonObject(
            with: Data(contentsOf: cfg.configPath)) as! [String: Any]
        await expect(after["PULSAR_EXPLETIVES"] as? String == "1", "new key written")
        // The Bool sibling must survive (coerced to "1"), NOT be wiped.
        let mutedSurvived = after["PULSAR_MUTED"] != nil
        await expect(mutedSurvived, "Bool sibling PULSAR_MUTED preserved (not wiped)")
        await expect(after["PULSAR_NATIVE_VOICE"] as? String == "Trinoids",
                     "string sibling preserved")

        // Keep the process-wide throwaway storage root for every remaining test.
    }

    await test("migration: CALDWELL_* → PULSAR_*, PULSAR_ wins, sentinel gates (Fix 3)") {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-mig-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cfg = PulsarConfig(storageRoot: dir)

        // A half-migrated live config exactly like the one found on disk: most
        // keys still CALDWELL_*, one already re-toggled to PULSAR_EXPLETIVES.
        let seed: [String: Any] = [
            "CALDWELL_MUTED": "0",
            "CALDWELL_NATIVE_VOICE": "Trinoids",
            "CALDWELL_EXPLETIVES": "0",   // conflicts with the PULSAR_ below
            "PULSAR_EXPLETIVES": "1",     // post-rename re-toggle — must WIN
        ]
        try! JSONSerialization.data(withJSONObject: seed).write(to: cfg.configPath)

        cfg.migrateLegacyConfigIfNeeded()

        let after = try! JSONSerialization.jsonObject(
            with: Data(contentsOf: cfg.configPath)) as! [String: Any]
        await expect(after["PULSAR_MUTED"] as? String == "0", "CALDWELL_MUTED → PULSAR_MUTED")
        await expect(after["PULSAR_NATIVE_VOICE"] as? String == "Trinoids",
                     "CALDWELL_NATIVE_VOICE → PULSAR_NATIVE_VOICE")
        await expect(after["PULSAR_EXPLETIVES"] as? String == "1",
                     "PULSAR_ wins on conflict (kept 1, not overwritten by CALDWELL 0)")
        let noLegacy = after.keys.contains { $0.hasPrefix("CALDWELL_") } == false
        await expect(noLegacy, "all CALDWELL_* keys dropped")

        // Sentinel written on success.
        let sentinel = dir.appendingPathComponent(".migrated")
        await expect(FileManager.default.fileExists(atPath: sentinel.path),
                     "sentinel written")

        // Idempotent: re-running does nothing even if we sneak a CALDWELL_ key back.
        var tampered = after
        tampered["CALDWELL_SNEAKY"] = "x"
        try! JSONSerialization.data(withJSONObject: tampered).write(to: cfg.configPath)
        cfg.migrateLegacyConfigIfNeeded()   // sentinel present → no-op
        let after2 = try! JSONSerialization.jsonObject(
            with: Data(contentsOf: cfg.configPath)) as! [String: Any]
        await expect(after2["CALDWELL_SNEAKY"] as? String == "x",
                     "sentinel gates re-run (sneaky key untouched, not re-migrated)")

        // Keep the process-wide throwaway storage root for every remaining test.
    }

    await test("AudioQueue priority lane — jump + stable class order") {
        let (actor, _) = await makeActor()
        func entry(_ id: String, priority: Bool, agedSeconds: TimeInterval = 0) -> AudioEntry {
            var e = AudioEntry(
                id: id, text: "line \(id)", voiceId: "native", voiceLabel: "Pulsar",
                createdAt: Date(), channel: nil, priority: priority, fullText: "line \(id)",
                isReplay: false, audioURL: nil, engine: "native", agentCategory: nil)
            e.enqueuedAt = Date().addingTimeInterval(-agedSeconds)
            return e
        }
        // Worker-free seam: same insertion code path as enqueue, no consumer racing.
        await actor._test_enqueue(entry("n1", priority: false))
        await actor._test_enqueue(entry("n2", priority: false))
        await actor._test_enqueue(entry("p1", priority: true))
        await actor._test_enqueue(entry("p2", priority: true))
        await actor._test_enqueue(entry("n3", priority: false))
        let order = await actor._test_queueIds()
        await expect(order == ["p1", "p2", "n1", "n2", "n3"],
                     "priority lane jumps, stable within class (got: \(order))")
    }

    await test("AudioQueue purge — 60s drops normals, 180s ceiling spares priority") {
        let (actor, _) = await makeActor()
        func entry(_ id: String, priority: Bool, agedSeconds: TimeInterval) -> AudioEntry {
            var e = AudioEntry(
                id: id, text: "line \(id)", voiceId: "native", voiceLabel: "Pulsar",
                createdAt: Date(), channel: nil, priority: priority, fullText: "line \(id)",
                isReplay: false, audioURL: nil, engine: "native", agentCategory: "voyager")
            e.enqueuedAt = Date().addingTimeInterval(-agedSeconds)
            return e
        }
        // 90s-old normal (past 60s → purged) vs 90s-old priority (under 180s →
        // survives) vs 200s-old priority (past 180s → purged: no immunity).
        await actor._test_enqueue(entry("old-normal", priority: false, agedSeconds: 90))
        await actor._test_enqueue(entry("old-priority", priority: true, agedSeconds: 90))
        await actor._test_enqueue(entry("ancient-priority", priority: true, agedSeconds: 200))
        // BUSY ≠ WEDGED (2026-07-30 roll-call bug): while playback is making
        // progress the purge must NOT fire — aged waiters are in line, not
        // stragglers. Drain progress is fresh here (actor just created), so this
        // insertion's purge pass must be a no-op even for the 200s entry.
        await actor._test_enqueue(entry("fresh", priority: false, agedSeconds: 0))
        let busyOrder = await actor._test_queueIds()
        await expect(busyOrder.contains("old-normal"), "90s normal SURVIVES while draining (busy ≠ wedged)")
        await expect(busyOrder.contains("ancient-priority"), "200s priority SURVIVES while draining")
        // Now the queue goes QUIET past the staleness window — a wedge. The
        // purge regains its teeth at the next insertion.
        await actor._test_ageDrainProgress(seconds: 90)
        await actor._test_enqueue(entry("fresh-2", priority: false, agedSeconds: 0))
        let order = await actor._test_queueIds()
        await expect(!order.contains("old-normal"), "90s normal purged (60s ceiling)")
        await expect(order.contains("old-priority"), "90s priority SURVIVES (180s ceiling)")
        await expect(!order.contains("ancient-priority"), "200s priority purged — no immunity")
        await expect(order.contains("fresh"), "fresh entry queued")
    }

    // MARK: - Mute is pause for the IN-FLIGHT line too (Sentinel C1 #5, #6)
    //
    // The line the worker has already dequeued — typically sitting in the
    // up-to-30s fetch wait — used to be DROPPED when a mute landed, while every
    // still-queued sibling was held. These two assert the hold and the honest
    // `paused` flag that lets a client tell "paused" from "wedged".
    //
    // Runs only in the standalone harness. main seeds temporary storage before
    // any singleton access and leaves it set for the entire process lifetime.
    await test("mute during the fetch wait HOLDS the in-flight line; /queue reports paused") {
        let cfg = PulsarConfig.shared
        try! JSONSerialization.data(withJSONObject: ["PULSAR_MUTED": "0"])
            .write(to: cfg.configPath)
        cfg.reload()

        let (actor, _) = await makeActor()
        await actor._test_appendQueuedCategory("nova")   // a sibling waiter
        let inFlight = AudioEntry(
            id: "in-flight", text: "held line", voiceId: "native", voiceLabel: "Pulsar",
            createdAt: Date(), channel: nil, priority: false, fullText: "held line",
            isReplay: false, audioURL: nil, engine: "native", agentCategory: "voyager")

        await expect(await actor.statusSnapshot().paused == false,
                     "unmuted → /queue reports paused:false")

        try! cfg.set("PULSAR_MUTED", value: "1")
        await expect(cfg.isMuted, "muted precondition")

        await actor._test_playEntryWhileMuted(inFlight)
        let ids = await actor._test_queueIds()
        await expect(ids.contains("in-flight"),
                     "in-flight line HELD, not dropped (got: \(ids))")
        await expect(ids.first == "in-flight",
                     "held at the HEAD — it was next to play (got: \(ids))")
        await expect(ids.count == 2, "sibling waiter still held too (got: \(ids.count))")

        let snapshot = await actor.statusSnapshot()
        await expect(snapshot.paused, "muted → /queue reports paused:true, not a wedge")
        await expect(snapshot.playing == false && snapshot.queued == 2,
                     "paused shape: playing:false, queued:2")

        try! cfg.set("PULSAR_MUTED", value: "0")
        // Keep the process-wide throwaway storage root for every remaining test.
        cfg.reload()
    }
}

// MARK: - Entry point

@main
struct DroneTestMain {
    static func main() async {
        // Seed PULSAR_STORAGE at a throwaway dir BEFORE any code touches
        // PulsarConfig.shared, so the singleton's one-time init (and every config
        // test below) reads/writes an isolated temp config.json — never the real
        // ~/Library/Application Support/Pulsar/config.json or the running app.
        let seedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfg-seed-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: seedDir, withIntermediateDirectories: true)
        setenv("PULSAR_STORAGE", seedDir.path, 1)
        defer { try? FileManager.default.removeItem(at: seedDir) }

        await runAll()
        let (passed, failed, failures) = await report.summary()
        print("\n─────────────────────────────")
        print("Drone lifecycle tests: \(passed) passed, \(failed) failed")
        if failed > 0 {
            print("FAILURES:")
            for f in failures { print("  - \(f)") }
            exit(1)
        }
        print("ALL PASSED ✓")
        exit(0)
    }
}
