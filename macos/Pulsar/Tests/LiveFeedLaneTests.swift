import XCTest
import SwiftUI
import Combine
@testable import Pulsar

final class LiveFeedLaneTests: XCTestCase {
    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-live-feed-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func append(_ record: [String: Any], to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
        try handle.seekToEnd(); var data = try JSONSerialization.data(withJSONObject: record); data.append(10)
        try handle.write(contentsOf: data)
    }
    func testDesktopCursorCachePreservesOtherConsumersAndInvalidatesOneRecord() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("local_sample.json")
        func write(_ title: String) throws {
            try JSONSerialization.data(withJSONObject: ["sessionId": "local_sample", "title": title]).write(to: file)
        }
        try write("First title")
        let reader = RoutingFlowReader(home: root, minimumPollInterval: 0)
        _ = await reader.desktopRecords(trustEvents: true)
        // Reconcile startup registration events, then warm an independent flow cursor.
        await reader.filesChanged([file.path])
        _ = await reader.desktopRecords(trustEvents: true)
        _ = await reader.read(live: .init())
        let checks = await reader.recordFileChecks
        for _ in 0..<5 { _ = await reader.desktopRecords(trustEvents: true) }
        let unchangedChecks = await reader.recordFileChecks
        XCTAssertEqual(checks, unchangedChecks)
        try write("Changed title")
        await reader.filesChanged([file.path])
        // One consumer cannot consume another consumer's invalidation.
        _ = await reader.read(live: .init())
        let rows = await reader.desktopRecords(trustEvents: true)
        XCTAssertEqual(rows.first?.title, "Changed title")
        let changedChecks = await reader.recordFileChecks
        XCTAssertEqual(changedChecks, checks + 1)
    }

    @MainActor func testNamedHeadlessFSEventToUIAndWorkerParentWithinTwoSeconds() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let engine = LiveSessions(home: root)
        let store = LiveSessionStore(engine: engine)
        await engine.start(); store.start()
        let session = UUID().uuidString
        let file = root.appendingPathComponent(".claude/projects/fixture/\(session).jsonl")
        let appeared = expectation(description: "headless session reaches UI store")
        var fulfilled = false
        let subscription = store.$snapshot.sink { snapshot in
            if !fulfilled, snapshot.live.contains(where: { $0.title == "Review fixture" }) { fulfilled = true; appeared.fulfill() }
        }
        let start = ContinuousClock.now
        try append(["type": "agent-name", "agentName": "Review fixture", "sessionId": session], to: file)
        try append(["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: Date()),
                    "message": ["role": "assistant", "content": "Working on fixture"]], to: file)
        await fulfillment(of: [appeared], timeout: 2)
        print("LANE1 transcript_write_to_ui_ms", milliseconds(start.duration(to: .now)))
        XCTAssertEqual(store.snapshot.sessionCount, 1)
        await engine.hook("CodexStart", body: ["session_id": session, "worker_id": "worker-fixture", "title": "Check build"])
        await engine.hook("SubagentStart", body: ["session_id": session, "agent_id": "nested"])
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sessionCount, 1); XCTAssertEqual(snapshot.agentCount, 2)
        XCTAssertEqual(snapshot.sessions.first { $0.id == "worker-fixture" }?.parentId, session)
        XCTAssertEqual(snapshot.sessions.first { $0.id == "worker-fixture" }?.displayTitle, "Check build")
        XCTAssertEqual(snapshot.sessions.first { $0.id == "worker-fixture" }?.openSessionId, session)
        let log = try await engine.log(for: session)
        XCTAssertTrue(log.contains("Review fixture"))
        let refreshes = await engine.refreshCount
        let hooked = ContinuousClock.now
        await engine.hook("PreToolUse", body: ["session_id": session, "tool_name": "AskUserQuestion"])
        let after = await engine.refreshCount
        XCTAssertEqual(refreshes, after, "known hooks must never run a synchronous full refresh")
        print("LANE1 hook_to_snapshot_ms", milliseconds(hooked.duration(to: .now)))
        await engine.hook("CodexStop", body: ["session_id": session, "worker_id": "worker-fixture"])
        let ended = await engine.snapshot()
        XCTAssertEqual(ended.agentCount, 1)
        subscription.cancel(); store.stop(); await engine.stop()
    }
    @MainActor func testRealIsolatedNamedHeadlessRun() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_HEADLESS_LIVE_AUDIT"] == "1" else { throw XCTSkip("Set PULSAR_HEADLESS_LIVE_AUDIT=1 for the isolated real CLI run") }
        let executable = try XCTUnwrap(ClaudeCLIResolver().resolve())
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let engine = LiveSessions(home: root)
        await engine.start()
        let store = LiveSessionStore(engine: engine); store.start()
        defer { store.stop() }
        let appeared = expectation(description: "real named CLI transcript in UI")
        var seen = false
        let subscription = store.$snapshot.sink { snapshot in
            if !seen, snapshot.live.contains(where: { $0.title == "Pulsar isolated CLI fixture" }) { seen = true; appeared.fulfill() }
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = executable
        process.arguments = ["-p", "Reply exactly fixture complete", "--name", "Pulsar isolated CLI fixture", "--session-id", UUID().uuidString,
            "--permission-mode", "acceptEdits", "--settings", "{\"disableAllHooks\":true}", "--setting-sources", "", "--output-format", "json"]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path; environment["CLAUDE_CONFIG_DIR"] = root.appendingPathComponent(".claude").path
        environment["PULSAR_TEST"] = "1"; environment.removeValue(forKey: "CLAUDECODE"); environment.removeValue(forKey: "CLAUDE_CODE_SESSION_ID")
        process.environment = environment; process.currentDirectoryURL = root
        process.standardOutput = pipe; process.standardError = pipe
        let started = ContinuousClock.now
        try process.run()
        let finish = Task.detached { () -> (Int32, String) in
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output, as: UTF8.self))
        }
        await fulfillment(of: [appeared], timeout: 2)
        print("LANE1 real_cli_launch_to_ui", started.duration(to: .now))
        if process.isRunning { process.terminate() }
        let (status, output) = await finish.value
        print("LANE1 real_cli_exit", status)
        if output.contains("Not logged in") { print("LANE1 real_cli_error Not logged in · Please run /login") }
        XCTAssertEqual(store.snapshot.live.first?.displayTitle, "Pulsar isolated CLI fixture")
        let row = try XCTUnwrap(store.snapshot.live.first)
        let log = try await engine.log(for: row.cliSessionId ?? row.id)
        XCTAssertTrue(log.contains("Pulsar isolated CLI fixture"))
        subscription.cancel(); await engine.stop()
    }

    @MainActor func testFailureStateScreenshotFixtures() throws {
        for dark in [false, true] {
            for state in ["daemon-down", "port-in-use", "reader-failed", "signed-out", "offline", "stale", "model-missing"] {
                let daemon = DaemonHealth()
                if state == "daemon-down" { daemon.failure = "Daemon down. Retry to reconnect." }
                if state == "port-in-use" { daemon.failure = "Port 7865 is in use. Free the port or retry." }
                let fixture = VStack(alignment: .leading, spacing: 12) {
                    Text("Pulsar · " + state).font(.headline)
                    DaemonRecoveryBanner(health: daemon)
                    if state == "reader-failed" || state == "stale" {
                        LiveReaderBanner(error: "Session reader unavailable", freshness: "Updated 16:04") {}
                    }
                    if ["signed-out", "offline", "stale"].contains(state) {
                        ForEach(["Claude", "Slack"], id: \.self) { pane in
                            PaneHealthBanner(pane: pane, signedIn: state != "signed-out", failed: state != "signed-out",
                                offline: state == "offline", updatedAt: nil) {}
                        }
                    }
                    if state == "model-missing" {
                        Label(VoiceReadiness.label(muted: false, modelReady: false, connected: true), systemImage: "exclamationmark.circle")
                        Button("Download voice") {}
                    }
                }.padding(20).frame(width: 640).background(DesignTokens.surface)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let renderer = ImageRenderer(content: fixture)
                let cg = try XCTUnwrap(renderer.cgImage)
                XCTAssertGreaterThan(cg.height, 70)
                if let directory = ProcessInfo.processInfo.environment["PULSAR_TEST_SNAPSHOTS"] {
                    let folder = URL(fileURLWithPath: directory)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("failure-\(state)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    func testNamedWorkerFollowsHeadlessParentWhenDesktopMetadataArrives() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let cli = UUID().uuidString, desktop = "local_" + UUID().uuidString
        let transcript = root.appendingPathComponent(".claude/projects/fixture/\(cli).jsonl")
        try append(["type": "agent-name", "agentName": "Headless fixture"], to: transcript)
        let engine = LiveSessions(home: root)
        await engine.refresh()
        await engine.hook("CodexStart", body: ["session_id": cli, "worker_id": "worker-fixture", "title": "Review build"])
        let record = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture/\(desktop).json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": desktop, "cliSessionId": cli, "title": "Desktop fixture", "lastActivityAt": Date().timeIntervalSince1970 * 1000]).write(to: record)
        await engine.indexFilesChanged([record.path]); await engine.refresh()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sessions.first { $0.id == "worker-fixture" }?.parentId, desktop)
        XCTAssertEqual(snapshot.sessionCount, 1); XCTAssertEqual(snapshot.agentCount, 1)
        await engine.stop()
    }

    func testLauncherAncestryDoesNotReparentCodexWorkers() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let engine = LiveSessions(home: root), now = Date()
        await engine.recordLaunched(LaunchedSession(requestId: "root", sessionId: "root-session",
            title: "Root fixture", startedAt: now))
        await engine.recordLaunched(LaunchedSession(requestId: "child", sessionId: "child-session",
            title: "Child fixture", startedAt: now, mission: "fixture-mission", parent: "root-session"))
        await engine.hook("CodexStart", body: ["session_id": "child-session", "worker_id": "worker-fixture", "title": "Review fixture"])
        await engine.refresh()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.sessions.first { $0.id == "child-session" }?.parentId, "root-session")
        XCTAssertEqual(snapshot.sessions.first { $0.id == "child-session" }?.mission, "fixture-mission")
        XCTAssertEqual(snapshot.sessions.first { $0.id == "worker-fixture" }?.parentId, "child-session")
        await engine.stop()
    }

    func testReaderFailureRetainsLastWorkAndRetryRecovers() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let engine = LiveSessions(home: root)
        let id = UUID().uuidString
        await engine.hook("SessionStart", body: ["session_id": id, "title": "Fixture work"])
        let record = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture/broken.json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("invalid json".utf8).write(to: record)
        await engine.indexFilesChanged([record.path]); await engine.refresh()
        let stale = await engine.snapshot()
        XCTAssertNotNil(stale.readerError); XCTAssertEqual(stale.sessionCount, 1)
        try FileManager.default.removeItem(at: record)
        await engine.indexFilesChanged([record.path]); await engine.refresh()
        let recovered = await engine.snapshot()
        XCTAssertNil(recovered.readerError); XCTAssertEqual(recovered.sessionCount, 1)
        await engine.stop()
    }

    func testTranscriptRevisionsDiscoverOnlyChangedFilesWithoutRescanning() throws {
        final class Visits: @unchecked Sendable { var count = 0 }
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let visits = Visits()
        let disk = SessionIndexFileSystem.disk
        let fs = SessionIndexFileSystem(children: { path in visits.count += 1; return disk.children(path) }, isDirectory: disk.isDirectory, exists: disk.exists)
        let projects = root.appendingPathComponent("projects")
        for index in 0..<100 { try append(["type": "name", "name": "Fixture"], to: projects.appendingPathComponent("fixture/\(index).jsonl")) }
        let index = SessionFileIndex(root: projects, kind: .transcripts, watches: false, fileSystem: fs)
        let (revision, seed) = index.changedURLs(since: 0)
        XCTAssertEqual(seed.count, 100)
        let before = visits.count
        let file = projects.appendingPathComponent("fixture/new.jsonl")
        try append(["type": "name", "name": "New fixture"], to: file)
        index.changed([file.path])
        let (next, changed) = index.changedURLs(since: revision)
        XCTAssertEqual(changed.map(\.path), [file.path])
        XCTAssertEqual(visits.count, before, "a file event must never enumerate a directory")
        XCTAssertTrue(index.changedURLs(since: next).1.isEmpty)
        XCTAssertEqual(index.fullScans, 1)
    }

    func testCandidateSelectionsCacheAndInvalidateAcrossConsumers() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let first = projects.appendingPathComponent("fixture/first.jsonl")
        try append(["type": "name", "name": "First"], to: first)
        let index = SessionFileIndex(root: projects, kind: .transcripts, watches: false)
        XCTAssertEqual(index.files(cliIDs: ["first"]), [first])
        let builds = index.selectionBuilds
        for _ in 0..<100 { XCTAssertEqual(index.files(cliIDs: ["first"]), [first]) }
        XCTAssertEqual(index.selectionBuilds, builds)
        let a = index.changedURLs(since: 0).0, b = a
        try append(["type": "name", "name": "Renamed"], to: first)
        index.changed([first.path])
        XCTAssertEqual(index.files(cliIDs: ["first"]), [first])
        XCTAssertEqual(index.changedURLs(since: a).1, [first])
        XCTAssertEqual(index.changedURLs(since: b).1, [first], "Each consumer keeps its own revision")
        XCTAssertEqual(index.selectionBuilds, builds + 1, "Appending bytes must retain sorted candidate selections; only the initial empty selection is new")
        index.forget([first.path]); XCTAssertTrue(index.files(cliIDs: ["first"]).isEmpty)
        index.changed([first.path]); XCTAssertEqual(index.files(cliIDs: ["first"]), [first])
    }

    func testChangedFileRefreshAndMinuteReconciliationDoNotReplayHistory() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent(".claude/projects/fixture")
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        for i in 0..<300 {
            let file = projects.appendingPathComponent("session-\(i).jsonl")
            try append(["type": "custom-title", "customTitle": "Fixture \(i)"], to: file)
            try append(["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "content": "Initial work"]], to: file)
        }
        let engine = LiveSessions(home: root)
        await engine.start(pollProcesses: false)
        try await SafeSleep.sleep(.milliseconds(1200))
        let before = await engine.bytesRead
        let processed = await engine.transcriptFilesProcessed
        await engine.refreshAndWait()
        let idleFiles = await engine.transcriptFilesProcessed
        XCTAssertEqual(idleFiles, processed, "A no-change refresh must not visit candidate files")
        let initial = await engine.publishedSnapshot()
        let file = projects.appendingPathComponent("session-0.jsonl")
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! NSNumber).uint64Value
        try append(["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "content": "Changed work"]], to: file)
        let growth = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! NSNumber).uint64Value - size
        await engine.indexFilesChanged([file.path]); await engine.refreshAndWait()
        let changedBytes = await engine.bytesRead
        XCTAssertEqual(changedBytes - before, growth, "Evicting a hot tail must retain its append cursor")
        let changed = await engine.publishedSnapshot()
        XCTAssertEqual(changed.sessions.first { $0.id == "session-0" }?.status, "Changed work")
        XCTAssertEqual(changed.sessions.first { $0.id == "session-1" }?.recoveryEvidence,
                       initial.sessions.first { $0.id == "session-1" }?.recoveryEvidence)
        await engine.refreshAndWait(now: now.addingTimeInterval(61))
        let reconciledBytes = await engine.bytesRead
        XCTAssertEqual(reconciledBytes, changedBytes, "The minute fallback stats files without replaying histories")
        let count = await engine.tailCount
        XCTAssertLessThanOrEqual(count, 256)
        await engine.stop()
    }

    func testStatesAgesCountsAndOrder() {
        let now = Date()
        var row = LiveSession(id: "work", title: "Fixture", state: .tool, startedAt: now, lastActivityAt: now, live: true)
        XCTAssertEqual(row.activity(now: now), .working)
        XCTAssertEqual(row.activity(now: now.addingTimeInterval(90)), .idle)
        XCTAssertTrue(row.isLive(at: now.addingTimeInterval(599)))
        XCTAssertFalse(row.isLive(at: now.addingTimeInterval(600)))
        XCTAssertEqual(row.activity(now: now).resolving(waitingOnYou: true), .waiting)
        XCTAssertEqual(row.activity(now: now).resolving(waitingOnYou: false), .working)
        row.state = .waiting_on_user; XCTAssertEqual(row.activity(now: now), .idle, "Nothing open to answer")
        row.permissionRequested = true; XCTAssertEqual(row.activity(now: now), .waiting)
        row.state = .ended; XCTAssertEqual(row.activity(now: now), .done)
        XCTAssertEqual(row.activity(now: now, stale: true), .stale)
        XCTAssertEqual(Set([LiveSession.Activity.working, .waiting, .idle, .done, .stale].map(\.symbol)).count, 5)
        XCTAssertEqual(row.updatedLabel(now: now.addingTimeInterval(125)), "updated 2m ago")
        XCTAssertEqual(VoiceReadiness.label(muted: false, modelReady: false, connected: true), "Can’t speak")
        XCTAssertEqual(VoiceReadiness.label(muted: false, modelReady: true, connected: false), "Daemon down")
        XCTAssertEqual(VoiceReadiness.label(muted: false, modelReady: true, connected: true), "Live")
        row.state = .waiting_on_user
        var working = row; working.id = "newest"; working.state = .tool
        var idle = row; idle.id = "idle"; idle.state = .idle
        var child = working; child.id = "child"; child.parentId = working.id
        let snapshot = LiveSessionsSnapshot(sessions: [idle, child, working, row])
        XCTAssertEqual(snapshot.rows.map(\.id), ["work", "newest", "child", "idle"])
        XCTAssertEqual(snapshot.countLabel, CountLabel.work(sessions: 3, agents: 1))
        XCTAssertEqual(snapshot.applying(to: RoutingFlowSnapshot()).countLabel, snapshot.countLabel)
    }
    @MainActor func testWatchdogCapturesActualStalledMainThreadOnce() throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let watchdog = MainThreadWatchdog(home: root, commit: "watchdog-test")
        watchdog.start(); defer { watchdog.stop() }
        // Deliberately block this test process's main thread; the sampler must
        // interrupt it and report the test stack, not its own background stack.
        let folder = root.appendingPathComponent(".claude/pulsar/crashes")
        let deadline = Date().addingTimeInterval(12)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        func reportFiles() -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.range(of: #"^[0-9]+-hang\.json$"#, options: .regularExpression) != nil }
        }
        // Keep the main thread stalled until the sampler has completed its report.
        // File existence can race an atomic write's staging/rename; a timestamped,
        // decodable report is the completion signal, with the same hard deadline.
        while Date() < deadline {
            if reportFiles().contains(where: { file in
                guard let data = try? Data(contentsOf: file) else { return false }
                return (try? decoder.decode(CapturedHang.self, from: data)) != nil
            }) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let files = reportFiles()
        XCTAssertEqual(files.count, 1)
        let report = try decoder.decode(CapturedHang.self, from: Data(contentsOf: XCTUnwrap(files.first)))
        XCTAssertGreaterThan(report.stallSeconds, 2)
        XCTAssertEqual(report.buildCommit, "watchdog-test")
        XCTAssertTrue(report.mainThreadStack.contains { $0.contains("testWatchdogCapturesActualStalledMainThreadOnce") }, report.mainThreadStack.joined(separator: "\n"))
    }

    func testHangReportIncludesStackCommitAndCountsAlongsideCrashes() async throws {
        let root = try home(); defer { try? FileManager.default.removeItem(at: root) }
        let watchdog = MainThreadWatchdog(home: root, commit: "fixture-commit")
        let file = try watchdog.write(stallSeconds: 5.2, stack: ["Pulsar fixtureMainThread()"])
        XCTAssertTrue(file.lastPathComponent.hasSuffix("-hang.json"))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(CapturedHang.self, from: Data(contentsOf: file))
        XCTAssertEqual(report.buildCommit, "fixture-commit"); XCTAssertEqual(report.mainThreadStack, ["Pulsar fixtureMainThread()"])
        let capture = CrashCapture(home: root)
        let records = try await capture.collect()
        XCTAssertEqual(records.count, 1); XCTAssertEqual(records.first?.signal, "Hang")
        let repeated = try await capture.collect()
        XCTAssertEqual(repeated, records)
    }
}
