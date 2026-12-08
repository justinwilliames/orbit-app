import AppKit
import WebKit
import Metal
import SwiftUI
import XCTest
@testable import Pulsar

final class RAMReadersTests: XCTestCase {
    private final class CountingDisk: @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [String: Int] = [:]
        func children(_ path: String) -> [String] {
            lock.lock(); reads[path, default: 0] += 1; lock.unlock()
            return (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return reads.values.reduce(0, +) }
        func count(_ path: String) -> Int { lock.lock(); defer { lock.unlock() }; return reads[path] ?? 0 }
        var seam: SessionIndexFileSystem {
            SessionIndexFileSystem(children: { self.children($0) }, isDirectory: SessionIndexFileSystem.disk.isDirectory, exists: SessionIndexFileSystem.disk.exists)
        }
    }
    private func temporaryHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func write(_ raw: [String: Any], _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: raw).write(to: url, options: .atomic)
    }
    private func record(_ home: URL, id: String = "local_named", cli: String = "cli", archived: Bool = false, at: Date = Date()) throws -> URL {
        let url = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org/\(id).json")
        try write(["sessionId": id, "cliSessionId": cli, "title": "Build the project", "isArchived": archived,
                   "lastActivityAt": at.timeIntervalSince1970 * 1000], url)
        return url
    }

    func testIndexCreatesDeletesAndPollsWithoutWalkingUnrelatedTrees() throws {
        let home = try temporaryHome(), root = home.appendingPathComponent("projects")
        let a = root.appendingPathComponent("a/one.jsonl"), b = root.appendingPathComponent("b/two.jsonl")
        try write([:], a); try write([:], b)
        try write([:], root.appendingPathComponent("worktrees/nested/scope/deep.jsonl"))
        try write([:], root.appendingPathComponent("a/one/tool-results/large.jsonl"))
        let disk = CountingDisk()
        let index = SessionFileIndex(root: root, kind: .transcripts, watches: false, fileSystem: disk.seam)
        XCTAssertEqual(Set(index.files().map(\.lastPathComponent)), ["one.jsonl", "two.jsonl", "deep.jsonl"])
        let reads = disk.count
        for _ in 0..<100 { XCTAssertEqual(index.files(cliIDs: ["one"]).count, 1) }
        XCTAssertEqual(disk.count, reads, "polls must not enumerate directories")
        let created = root.appendingPathComponent("a/three.jsonl")
        try write([:], created); index.changed([created.path])
        XCTAssertEqual(index.files(cliIDs: ["three"]).count, 1)
        XCTAssertEqual(disk.count, reads, "a file event needs no directory listing")
        try FileManager.default.removeItem(at: created); index.changed([created.path])
        XCTAssertTrue(index.files(cliIDs: ["three"]).isEmpty)
        let directory = root.appendingPathComponent("c")
        try write([:], directory.appendingPathComponent("four.jsonl")); index.changed([directory.path])
        XCTAssertEqual(index.files(cliIDs: ["four"]).count, 1)
        XCTAssertEqual(disk.count(root.path), 1)
        XCTAssertEqual(disk.count(root.appendingPathComponent("b").path), 1)
        XCTAssertEqual(index.fullScans, 1)
        XCTAssertEqual(disk.count(root.appendingPathComponent("a/one/tool-results").path), 0)
        index.forget([a.path]); XCTAssertTrue(index.files(cliIDs: ["one"]).isEmpty)
        index.changed([a.path]); XCTAssertEqual(index.files(cliIDs: ["one"]).count, 1)
        XCTAssertEqual(index.files(cliIDs: ["deep"]).count, 1)
    }

    func testLRUEvictsPathsAndValuesAndIndexIsBounded() throws {
        var cache = BoundedCache<String, String>(capacity: 2)
        cache["old"] = "a"; cache["keep"] = "b"; _ = cache["old"]; cache["new"] = "c"
        XCTAssertNil(cache["keep"]); XCTAssertEqual(cache.count, 2)
        cache.removeAll(); XCTAssertTrue(cache.keys.isEmpty)
        let home = try temporaryHome()
        for id in 0..<40 { try write([:], home.appendingPathComponent("project/\(id).jsonl")) }
        let index = SessionFileIndex(root: home, kind: .transcripts, capacity: 8, watches: false)
        XCTAssertEqual(index.files().count, 8); XCTAssertEqual(index.count, 8)
    }

    func testDesktopCachesAreSmallBoundedAndDiscardOldArchives() async throws {
        let home = try temporaryHome()
        for id in 0..<32 { _ = try record(home, id: "local_\(id)", cli: "cli-\(id)") }
        _ = try record(home, id: "local_old", archived: true, at: Date().addingTimeInterval(-8 * 86400))
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0, recordCacheCapacity: 8)
        let records = await reader.desktopRecords()
        XCTAssertEqual(records.count, 32); XCTAssertFalse(records.contains { $0.id == "local_old" })
        let count = await reader.cachedRecordCount; XCTAssertLessThanOrEqual(count, 8)
        let map = AgentMapReader(home: home, recordCacheCapacity: 8)
        _ = map.build(); XCTAssertLessThanOrEqual(map.cachedRecordCount, 8)
        map.releaseCaches(); XCTAssertEqual(map.cachedRecordCount, 0)
        await reader.releaseCaches(); let released = await reader.cachedRecordCount; XCTAssertEqual(released, 0)
    }

    func testTailCapPressureAndTenMinuteExpiry() async throws {
        let home = try temporaryHome(), now = Date()
        _ = try record(home, at: now)
        let transcript = home.appendingPathComponent(".claude/projects/project/cli.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: 2_000_000).write(to: transcript)
        let engine = LiveSessions(home: home)
        await engine.refresh(now: now)
        let initialBytes = await engine.bytesRead; XCTAssertEqual(initialBytes, 65_536)
        for _ in 0..<3 {
            let handle = try FileHandle(forWritingTo: transcript); try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: 65, count: 65_536)); try handle.close()
            await engine.refresh(now: now)
            let retained = await engine.retainedTailBytes; XCTAssertLessThanOrEqual(retained, 65_536)
        }
        await engine.hook("Stop", body: ["session_id": "cli"], now: now.addingTimeInterval(1))
        await engine.releaseMemoryPressureCaches(now: now.addingTimeInterval(1))
        let count = await engine.tailCount; XCTAssertEqual(count, 0)
        await engine.refresh(now: now.addingTimeInterval(1201))
        let expired = await engine.tailCount; XCTAssertEqual(expired, 0)
        await engine.stop()
    }

    func testUnnamedTranscriptsAndHelpersNeverInventCardsOrThinking() async throws {
        let home = try temporaryHome()
        try write(["type": "user"], home.appendingPathComponent(".claude/projects/project/unmapped.jsonl"))
        let engine = LiveSessions(home: home)
        await engine.refresh()
        var snapshot = await engine.snapshot(); XCTAssertTrue(snapshot.sessions.isEmpty)
        await engine.hook("SessionStart", body: ["session_id": "unmapped"])
        snapshot = await engine.snapshot(); XCTAssertTrue(snapshot.live.isEmpty)
        let url = try record(home)
        await engine.indexFilesChanged([url.path]); await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.first?.title, "Build the project")
        XCTAssertEqual(snapshot.live.first?.state, .idle)
        let stale = try record(home, id: "local_stale", cli: "resident-helper", at: Date().addingTimeInterval(-86400))
        try write(["sessionId": "local_stale", "cliSessionId": "resident-helper", "title": "Resident helper", "isRunning": true,
                   "lastActivityAt": Date().addingTimeInterval(-86400).timeIntervalSince1970 * 1000], stale)
        await engine.indexFilesChanged([stale.path]); await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertFalse(snapshot.live.contains { $0.id == "local_stale" }, "A resident helper flag cannot keep old work live")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Sessions/LiveSessions.swift")
        XCTAssertFalse(try String(contentsOf: source, encoding: .utf8).contains("\"CLI" + " session\""))
        await engine.stop()
    }

    func testProcessMappingUsesCLIAndOpenTranscriptBeforeAmbiguousCWD() {
        let a = node("local_a", cli: "cli-a"), b = node("local_b", cli: "cli-b")
        XCTAssertEqual(ClaudeProcessResolver.resolve(ClaudeProcess(pid: 1, refs: ["cli-b"]), nodes: [a, b])?.title, "Title local_b")
        XCTAssertEqual(ClaudeProcessResolver.resolve(ClaudeProcess(pid: 2, transcripts: ["/project/cli-a.jsonl"]), nodes: [a, b])?.id, a.id)
        XCTAssertEqual(ClaudeProcessResolver.resolve(ClaudeProcess(pid: 5, transcripts: ["/project/cli-b/subagents/agent-id.jsonl"]), nodes: [a, b])?.id, b.id)
        XCTAssertNil(ClaudeProcessResolver.resolve(ClaudeProcess(pid: 3, directories: ["/project"]), nodes: [a, b]))
        XCTAssertNil(ClaudeProcessResolver.resolve(ClaudeProcess(pid: 4), nodes: [a, b]))
        let snap = AgentMapSnapshot(workloadNodes: [a, b])
        let attached = AgentMapStore.attach([], to: snap, claudeProcesses: [ClaudeProcess(pid: 1, refs: ["cli-b"]), ClaudeProcess(pid: 4)])
        XCTAssertEqual(attached.workloadNodes.map(\.state), [.idle, .idle])
        XCTAssertTrue(attached.drones.isEmpty)
        XCTAssertTrue(attached.workloadNodes[1].hasClaude)
        let now = Date()
        let idle = LiveSession(id: a.id, title: a.title, state: .idle, startedAt: now, lastActivityAt: now, live: true)
        XCTAssertEqual(snap.applyingLive(LiveSessionsSnapshot(sessions: [idle])).workloadNodes[0].state, .idle)
    }

    func testOverflowTopologyContainsOnlyLiveWork() {
        let now = Date()
        let sources = (0..<600).map { id in SessionSource(id: "id-\(id)", title: "Work \(id)", section: nil,
            lastActivityAt: id < 3 ? now : now.addingTimeInterval(-601), parentID: id == 1 ? "id-0" : nil) }
        let flow = RoutingFlowSnapshot(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) }))
        let topology = CommandCentreSessionTopology(snapshot: flow, metadata: AgentMapSnapshot(), now: now)
        XCTAssertEqual(topology.targets.count, 2)
        XCTAssertEqual(topology.children.values.reduce(0) { $0 + $1.count }, 1)
    }

    @MainActor func testWarningAndCriticalReleaseTheRightResources() async {
        var images = 0, readers = 0, voice = 0, web = 0
        let handler = MemoryPressureController(clearImages: { images += 1 }, clearReaders: { readers += 1 }, unloadVoice: { voice += 1 }, releaseWeb: { web += 1 })
        handler.handle(.warning); await handler.waitForHandlers()
        XCTAssertEqual(images, 1); XCTAssertEqual(readers, 1); XCTAssertEqual(voice, 1); XCTAssertEqual(web, 0)
        handler.handle(.critical); await handler.waitForHandlers()
        XCTAssertEqual(images, 2); XCTAssertEqual(readers, 2); XCTAssertEqual(voice, 2); XCTAssertEqual(web, 1)
    }

    @MainActor func testSharedFacesAreDownsampledAndPressureClearsCache() throws {
        let cache = SharedFaceImageCache.shared; cache.clear()
        let asset = DroneRegistry.speaker(for: "pulsar").mouthFramePrefix + "0"
        let first = try XCTUnwrap(cache.image(named: asset)), second = try XCTUnwrap(cache.image(named: asset))
        XCTAssertTrue(first === second)
        // The decode is capped at 240 px; the image's size carries the decoded pixel size.
        // (A representation's pixelsWide follows the current display scale, so it isn't a stable check.)
        XCTAssertLessThanOrEqual(first.size.width, 240); XCTAssertLessThanOrEqual(first.size.height, 240)
        XCTAssertGreaterThan(first.size.width, 0)
        cache.clear(); XCTAssertEqual(cache.count, 0)
    }

    @MainActor func testCriticalPressureKeepsWebViewIdentityAndSavesURL() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_WEBKIT_TESTS"] == "1" else { throw XCTSkip("WebKit service access opt-in") }
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let view = PanelWebView(frame: .zero, configuration: WKWebViewConfiguration())
        window.contentView = view
        let home = try temporaryHome(), url = home.appendingPathComponent("pressure.html")
        try Data("<p>Pressure fixture</p>".utf8).write(to: url)
        view.loadFileURL(url, allowingReadAccessTo: home)
        for _ in 0..<100 where view.url == nil { try await SafeSleep.sleep(nanoseconds: 10_000_000) }
        let identity = ObjectIdentifier(view)
        XCTAssertTrue(view.releaseHiddenContent())
        XCTAssertEqual(view.pressureSavedURL, url)
        XCTAssertEqual(ObjectIdentifier(view), identity)
        XCTAssertTrue(view.memoryPressureBlank)
        window.orderOut(nil)
    }

    func testKokoroReleasesMetalWeightsAndReloadsWithinBudget() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_KOKORO_TESTS"] == "1" else { throw XCTSkip("Requires installed Kokoro weights and Metal service access") }
        guard !MTLCopyAllDevices().isEmpty else { throw XCTSkip("No Metal device is exposed to this process") }
        _ = try await KokoroVoiceClient.memoryDiagnostic() // warm the disk page cache
        let sample = try await KokoroVoiceClient.memoryDiagnostic()
        print("KOKORO MEMORY: reload_ms=\(sample.reloadMilliseconds), loaded=\(sample.loadedBytes), released=\(sample.releasedBytes), cache=\(sample.cacheBytes)")
        XCTAssertLessThan(sample.reloadMilliseconds, 1500)
        XCTAssertGreaterThan(sample.loadedBytes - sample.releasedBytes, 200 * 1024 * 1024)
        XCTAssertLessThan(sample.releasedBytes, 16 * 1024 * 1024)
        XCTAssertEqual(sample.cacheBytes, 0)
        XCTAssertEqual(KokoroVoiceClient.idleUnloadSeconds, 60)
    }

    /// Optional owner-machine soak of the real readers against 880 ids and four
    /// duplicate desktop records each. This measures the test process, not WebKit.
    func testReaderFootprintSoak() async throws {
        guard let rawSeconds = ProcessInfo.processInfo.environment["PULSAR_RAM_SOAK_SECONDS"],
              let seconds = Double(rawSeconds), seconds > 0 else { throw XCTSkip("Set PULSAR_RAM_SOAK_SECONDS=1800 for the reader soak") }
        let home = try temporaryHome(), now = Date()
        for copy in 0..<4 {
            for id in 0..<880 {
                let url = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account-\(copy)/org/local_\(id).json")
                try write(["sessionId": "local_\(id)", "cliSessionId": "cli-\(id)", "title": "Fixture \(id)",
                    "lastActivityAt": now.addingTimeInterval(-86400).timeIntervalSince1970 * 1000,
                    "discardedPayload": String(repeating: "x", count: 16_384)], url)
            }
        }
        for id in 0..<880 {
            try write([:], home.appendingPathComponent(".claude/projects/project/cli-\(id).jsonl"))
            try write([:], home.appendingPathComponent(".claude/projects/project/cli-\(id)/tool-results/ignored.jsonl"))
        }
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let engine = LiveSessions(home: home, reader: reader)
        let map = AgentMapReader(home: home)
        for _ in 0..<3 { await engine.refresh(); _ = map.build() }
        let baseline = try XCTUnwrap(ProcessMemory.physicalFootprint())
        let deadline = Date().addingTimeInterval(seconds)
        var samples: [UInt64] = [baseline], polls = 0
        while Date() < deadline {
            await engine.refresh(); _ = map.build(); polls += 1
            let bytes = try XCTUnwrap(ProcessMemory.physicalFootprint()); samples.append(bytes)
            print("RAM READER SOAK: poll=\(polls) phys_footprint_bytes=\(bytes)")
            try await SafeSleep.sleep(nanoseconds: UInt64(min(20, max(0, deadline.timeIntervalSinceNow)) * 1_000_000_000))
        }
        let final = try XCTUnwrap(ProcessMemory.physicalFootprint())
        print("RAM READER SOAK RESULT: seconds=\(seconds) before=\(baseline) after=\(final) peak=\(samples.max() ?? final)")
        XCTAssertLessThan(final, baseline + 16 * 1024 * 1024, "Steady-state readers must not grow with repeated polls")
        await engine.stop()
    }

    func testOccludedBarScheduleStopsNonessentialTicks() {
        let now = Date()
        XCTAssertEqual(Array(VisibilityTimelineSchedule(active: false).entries(from: now, mode: .normal)), [now])
        let active = Array(VisibilityTimelineSchedule(active: true).entries(from: now, mode: .normal).prefix(3))
        XCTAssertEqual(active.count, 3)
        XCTAssertEqual(active[2].timeIntervalSince(active[0]), 60)
    }

    func testEndedTailExpiresWithoutAnotherPollOrFileEvent() async throws {
        let home = try temporaryHome()
        _ = try record(home)
        let file = home.appendingPathComponent(".claude/projects/project/cli.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("unfinished tail".utf8).write(to: file)
        let engine = LiveSessions(home: home, tailRetention: 0.05)
        await engine.refresh()
        let initial = await engine.tailCount; XCTAssertEqual(initial, 1)
        await engine.hook("Stop", body: ["session_id": "cli"])
        for _ in 0..<100 {
            if await engine.tailCount == 0 { break }
            try await SafeSleep.sleep(nanoseconds: 10_000_000)
        }
        let expired = await engine.tailCount; XCTAssertEqual(expired, 0)
        await engine.stop()
    }

    private func node(_ id: String, cli: String) -> AgentNode {
        AgentNode(id: id, title: "Title \(id)", depth: 0, role: .program, region: nil, state: .idle, detail: "", openPRs: 0,
                  lastActivityAt: 0, cliIds: [cli], workingDirectories: ["/project"], children: [])
    }

    /// Readers share one record index; each keeps its own cursor, so one reader's poll never
    /// hides a change from another, and an unknowable change forces a full revalidation.
    func testRecordIndexChangeLogPerReaderCursor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("scope/inner")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let a = dir.appendingPathComponent("local_a.json"), b = dir.appendingPathComponent("local_b.json")
        try Data("{}".utf8).write(to: a); try Data("{}".utf8).write(to: b)
        let index = SessionFileIndex(root: root, kind: .desktop, watches: true)
        XCTAssertEqual(index.files().count, 2)
        let first = index.changes(since: 0)
        XCTAssertNil(first.paths, "First read revalidates everything")
        var readerOne = first.cursor, readerTwo = first.cursor
        index.changed([a.path])
        let one = index.changes(since: readerOne); readerOne = one.cursor
        XCTAssertEqual(one.paths, [a.path])
        let two = index.changes(since: readerTwo); readerTwo = two.cursor
        XCTAssertEqual(two.paths, [a.path], "Another reader still sees the change")
        XCTAssertEqual(index.changes(since: readerOne).paths, [])
        index.changed([dir.path])
        XCTAssertNil(index.changes(since: readerTwo).paths, "A directory event means revalidate")
    }
}
