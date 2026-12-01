import XCTest
import Darwin
@testable import Pulsar

final class LiveSessionsTests: XCTestCase {
    private struct Writer {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = UUID().uuidString
        let desktop = "local_" + UUID().uuidString
        var transcript: URL { home.appendingPathComponent(".claude/projects/project/\(cli).jsonl") }
        var record: URL { home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/organization/\(desktop).json") }
        func write(_ value: Any, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: value).write(to: url, options: .atomic)
        }
        func metadata(archived: Bool = false, scheduled: Bool = false, now: Date = Date()) throws {
            var raw: [String: Any] = ["sessionId": desktop, "cliSessionId": cli, "title": "🛠 Build project",
                                     "isArchived": archived, "createdAt": now.timeIntervalSince1970 * 1000,
                                     "lastActivityAt": now.timeIntervalSince1970 * 1000]
            if scheduled { raw["scheduledTaskId"] = "routine" }
            try write(raw, to: record)
        }
        @discardableResult func append(tool: String? = nil, description: String = "Checking build", type: String = "assistant", to url: URL? = nil, now: Date = Date()) throws -> Int {
            let date = ISO8601DateFormatter(); date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let blocks: [[String: Any]] = tool.map { [["type": "tool_use", "name": $0, "input": ["description": description, "file_path": "/project/main.swift"]]] }
                ?? [["type": "text", "text": "Checking the implementation. More detail follows."]]
            let raw: [String: Any] = ["type": type, "timestamp": date.string(from: now), "message": ["role": type, "content": blocks]]
            var data = try JSONSerialization.data(withJSONObject: raw); data.append(10)
            let url = url ?? transcript
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            let file = try FileHandle(forWritingTo: url); defer { try? file.close() }
            try file.seekToEnd(); try file.write(contentsOf: data)
            return data.count
        }
        func clean() { try? FileManager.default.removeItem(at: home) }
    }

    private func wait(_ engine: LiveSessions, until predicate: @escaping @Sendable (LiveSessionsSnapshot) -> Bool) async throws -> LiveSessionsSnapshot {
        try await withThrowingTaskGroup(of: LiveSessionsSnapshot.self) { group in
            group.addTask {
                for await snapshot in await engine.updates() {
                    if predicate(snapshot) { return snapshot }
                }
                throw CancellationError()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                throw NSError(domain: "LiveSessionsTimeout", code: 1)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    func testFilesystemAppearUpdateNestEndAndArchiveLatency() async throws {
        let writer = Writer(); defer { writer.clean() }
        try FileManager.default.createDirectory(at: writer.home, withIntermediateDirectories: true)
        let engine = LiveSessions(home: writer.home)
        await engine.start()
        let start = ContinuousClock.now
        try writer.metadata()
        try writer.append(tool: "Bash")
        let first = try await wait(engine) { $0.live.contains { $0.status == "Checking build" } }
        let latency = start.duration(to: .now)
        print("SESSION APPEARANCE LATENCY (temp record/JSONL write → published snapshot): \(latency)")
        XCTAssertLessThan(latency, .seconds(1))
        XCTAssertEqual(first.live.map(\.id), [writer.desktop])
        let before = await engine.bytesRead
        let appended = try writer.append(tool: "Edit")
        let updated = try await wait(engine) { $0.live.contains { $0.status == "Editing main.swift" } }
        print("SESSION STATUS UPDATED")
        XCTAssertEqual(updated.live.first?.tool, "Edit")
        let after = await engine.bytesRead
        XCTAssertEqual(after - before, UInt64(appended))
        let agent = UUID().uuidString
        let sub = writer.home.appendingPathComponent(".claude/projects/project/\(writer.cli)/subagents/agent-\(agent).jsonl")
        try writer.append(tool: "Read", to: sub)
        let nested = try await wait(engine) { $0.live.count == 2 }
        print("SESSION SUBAGENT APPEARED")
        XCTAssertEqual(nested.rows.last?.parentId, writer.desktop)
        XCTAssertEqual(nested.rows.first?.id, writer.desktop)
        try writer.append(type: "session_end", to: sub)
        _ = try await wait(engine) { $0.live.count == 1 }
        print("SESSION SUBAGENT ENDED")
        try writer.metadata(archived: true)
        _ = try await wait(engine) { $0.live.isEmpty }
        print("SESSION ARCHIVED")
        await engine.stop()
    }

    func testEndIdleHooksAndScheduledSeatExclusion() async throws {
        let writer = Writer(); defer { writer.clean() }
        let now = Date()
        try writer.metadata(now: now)
        try writer.append(tool: "Bash", now: now)
        let engine = LiveSessions(home: writer.home)
        await engine.refresh(now: now)
        var snapshot = await engine.snapshot(now: now)
        XCTAssertEqual(snapshot.live.count, 1)
        snapshot = await engine.snapshot(now: now.addingTimeInterval(600.01))
        XCTAssertTrue(snapshot.live.isEmpty)
        await engine.hook("Stop", body: ["session_id": writer.cli], now: now.addingTimeInterval(1))
        snapshot = await engine.snapshot(now: now.addingTimeInterval(1))
        XCTAssertTrue(snapshot.live.isEmpty)
        XCTAssertEqual(snapshot.sessions.first?.state, .ended)
        await engine.hook("SessionStart", body: ["session_id": writer.cli], now: now.addingTimeInterval(2))
        snapshot = await engine.snapshot(now: now.addingTimeInterval(2))
        XCTAssertEqual(snapshot.live.count, 1)
        await engine.hook("PreToolUse", body: ["session_id": writer.cli, "tool_name": "AskUserQuestion"], now: now.addingTimeInterval(3))
        snapshot = await engine.snapshot(now: now.addingTimeInterval(3))
        XCTAssertEqual(snapshot.live.first?.state, .waiting_on_user)
        try writer.metadata(scheduled: true, now: now)
        await engine.refresh(now: now.addingTimeInterval(3))
        snapshot = await engine.snapshot(now: now.addingTimeInterval(3))
        XCTAssertTrue(snapshot.live.isEmpty)
        try writer.metadata(now: now)
        try writer.write(["commandCentreSessionId": writer.desktop], to: writer.home.appendingPathComponent(".claude/command-centre.json"))
        await engine.refresh(now: now.addingTimeInterval(3))
        snapshot = await engine.snapshot(now: now.addingTimeInterval(3))
        XCTAssertEqual(snapshot.live.count, 1)
        await engine.stop()
    }

    func testOldTranscriptsWithUntimedLinesAreNotLiveAtLaunch() async throws {
        // 1 Dec 2026: lines with no timestamp were stamped "now" during the launch backfill,
        // so every recent transcript looked live and hundreds of rows flooded the bar.
        let writer = Writer(); defer { writer.clean() }
        let old = Date().addingTimeInterval(-3 * 3600)
        try writer.append(tool: "Read", now: old)
        let handle = try FileHandle(forWritingTo: writer.transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"summary","summary":"Earlier work"}"#.utf8 + [10]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: writer.transcript.path)
        let engine = LiveSessions(home: writer.home)
        await engine.start()
        let snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.live.isEmpty, "an old transcript must not become live at launch")
        await engine.stop()
    }

    func testIdleDeadlinePublishesRemovalWithoutPolling() async throws {
        let writer = Writer(); defer { writer.clean() }
        let activity = Date().addingTimeInterval(-599.7)
        try writer.metadata(now: activity)
        try writer.append(tool: "Read", now: activity)
        try FileManager.default.setAttributes([.modificationDate: activity], ofItemAtPath: writer.transcript.path)
        let engine = LiveSessions(home: writer.home)
        await engine.start()
        let initial = await engine.snapshot()
        XCTAssertEqual(initial.live.count, 1)
        _ = try await wait(engine) { $0.live.isEmpty }
        await engine.stop()
    }

    func testInitialTailBoundPartialLineAndRotation() async throws {
        let writer = Writer(); defer { writer.clean() }
        try writer.metadata()
        try FileManager.default.createDirectory(at: writer.transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((String(repeating: " ", count: 100_000) + "\n").utf8).write(to: writer.transcript)
        try writer.append(tool: "Read")
        let engine = LiveSessions(home: writer.home)
        await engine.refresh()
        let bytes = await engine.bytesRead
        XCTAssertLessThanOrEqual(bytes, 65_536)
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.first?.status, "Reading main.swift")
        let file = try FileHandle(forWritingTo: writer.transcript)
        try file.seekToEnd(); try file.write(contentsOf: Data("{\"type\":\"session_".utf8)); try file.close()
        await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.count, 1)
        let remainder = try FileHandle(forWritingTo: writer.transcript)
        try remainder.seekToEnd(); try remainder.write(contentsOf: Data("end\"}\n".utf8)); try remainder.close()
        await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.count, 1) // An untimestamped record cannot change conversation state.
        try writer.append(type: "session_end")
        await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.live.isEmpty)
        try Data().write(to: writer.transcript, options: .atomic)
        try writer.append(tool: "Write")
        await engine.refresh()
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.first?.status, "Editing main.swift")
        await engine.stop()
    }

    func testIdleCPUAndNoTranscriptReads() async throws {
        let writer = Writer(); defer { writer.clean() }
        try writer.append(tool: "Read")
        let engine = LiveSessions(home: writer.home)
        await engine.start()
        // Let start-up file events settle past one coalescing interval before measuring idle.
        try await Task.sleep(nanoseconds: 800_000_000)
        let before = await engine.bytesRead
        let reads = await engine.refreshCount
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let start = cpu()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        print("IDLE SESSION ENGINE PROCESS CPU over 1 second: \((cpu() - start) * 100)%")
        let after = await engine.bytesRead
        XCTAssertEqual(before, after)
        let finalReads = await engine.refreshCount
        XCTAssertEqual(reads, finalReads)
        await engine.stop()
    }

    func testLateDesktopMetadataAdoptsNamedCLIAndSubagent() async throws {
        let writer = Writer(); defer { writer.clean() }
        try writer.append(tool: "Read")
        let engine = LiveSessions(home: writer.home)
        await engine.refresh()
        let agent = UUID().uuidString
        await engine.hook("SubagentStart", body: ["session_id": writer.cli, "agent_id": agent])
        let before = await engine.bytesRead
        try writer.metadata()
        // Deliver the same creation event as FSEvents without a timing race.
        await engine.indexFilesChanged([writer.record.path])
        await engine.refresh()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.count, 2)
        XCTAssertEqual(snapshot.rows.first?.id, writer.desktop)
        XCTAssertEqual(snapshot.rows.last?.parentId, writer.desktop)
        XCTAssertEqual(snapshot.rows.last?.openSessionId, writer.desktop)
        XCTAssertEqual(snapshot.rows.first?.status, "Reading main.swift")
        let after = await engine.bytesRead
        XCTAssertEqual(before, 0) // an incomplete transcript with no name/prompt is only a candidate
        XCTAssertGreaterThan(after, before)
        await engine.stop()
    }

    func testHookLatencyAndSessionsSSE() async throws {
        let writer = Writer(); defer { writer.clean() }
        try FileManager.default.createDirectory(at: writer.home, withIntermediateDirectories: true)
        let engine = LiveSessions(home: writer.home)
        let broadcaster = SSEBroadcaster()
        await engine.start(broadcaster: broadcaster)
        let stream = await broadcaster.makeStream()
        let started = ContinuousClock.now
        await engine.hook("SessionStart", body: ["session_id": writer.cli, "title": "Build project"])
        let latency = started.duration(to: .now)
        print("HOOK APPEARANCE LATENCY (hook accepted → published snapshot): \(latency)")
        XCTAssertLessThan(latency, .seconds(1))
        var iterator = stream.makeAsyncIterator()
        let received = await iterator.next()
        let packet = try XCTUnwrap(received)
        XCTAssertTrue(packet.hasPrefix("event: sessions\ndata: "))
        let json = packet.components(separatedBy: "data: ")[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual((object["sessions"] as? [[String: Any]])?.count, 1)
        let agent = UUID().uuidString
        await engine.hook("SubagentStart", body: ["session_id": writer.cli, "agent_id": agent,
            "category": DroneRegistry.drones.first { $0.category != "pulsar" }!.category])
        var snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.rows.last?.parentId, writer.cli)
        await engine.hook("SubagentStop", body: ["agent_id": agent])
        snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.count, 1)
        await engine.hook("Stop", body: ["session_id": writer.cli])
        snapshot = await engine.snapshot()
        XCTAssertTrue(snapshot.live.isEmpty)
        await engine.stop()
    }

    func testUnknownToolUsesLatestAssistantSentence() async throws {
        let writer = Writer(); defer { writer.clean() }
        try writer.metadata()
        try writer.append()
        try writer.append(tool: "Other")
        let engine = LiveSessions(home: writer.home)
        await engine.refresh()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.live.first?.status, "Checking the implementation")
        await engine.stop()
    }

    func testStatusTemplates() {
        let inputs: [String: Any] = ["file_path": "/project/source.swift", "description": "Checking tests"]
        for (tool, sentence) in [("Bash", "Checking tests"), ("Edit", "Editing source.swift"), ("Write", "Editing source.swift"),
                                 ("MultiEdit", "Editing source.swift"), ("Read", "Reading source.swift"), ("Grep", "Searching the code"),
                                 ("Glob", "Searching the code"), ("Agent", "Briefing a sub-agent: Checking tests"),
                                 ("Task", "Briefing a sub-agent: Checking tests"), ("WebFetch", "Reading the web"),
                                 ("WebSearch", "Reading the web"), ("mcp__service__search", "Using service tools")] {
            XCTAssertEqual(SessionStatusSentence.make(tool: tool, input: inputs), sentence)
        }
        XCTAssertEqual(SessionStatusSentence.make(tool: "Bash"), "Running a command")
        XCTAssertEqual(SessionStatusSentence.make(tool: "Bash", input: ["description": ""]), "Running a command")
        XCTAssertEqual(SessionStatusSentence.make(tool: "Other", assistant: "Inspecting results. Next sentence."), "Inspecting results")
        XCTAssertEqual(SessionStatusSentence.make(tool: nil, assistant: String(repeating: "x", count: 90)).count, 90, "A single identifier must never be cut mid-word")
    }

    func testJSONShapeAllLiveRowsAndSharedFlowMembership() throws {
        let now = Date()
        let rows = (0..<15).map { index in LiveSession(id: UUID().uuidString, title: "Session \(index)",
            state: .thinking, startedAt: now, lastActivityAt: now, live: true) }
        let snapshot = LiveSessionsSnapshot(sessions: rows)
        XCTAssertEqual(snapshot.visibleRows.count, 15)
        XCTAssertEqual(snapshot.overflow, 0)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snapshot.json().utf8)) as? [String: Any])
        let sessions = try XCTUnwrap(raw["sessions"] as? [[String: Any]])
        XCTAssertEqual(sessions.count, 15)
        for key in ["id", "title", "state", "status", "startedAt", "lastActivityAt", "elapsed", "live", "isArchived"] {
            XCTAssertNotNil(sessions[0][key], key)
        }
        let flow = snapshot.applying(to: RoutingFlowSnapshot())
        XCTAssertEqual(Set(flow.targets.map(\.id)), Set(snapshot.live.map(\.id)))
    }

    @MainActor func testSpeakerWidthAndRemovedSurfaces() throws {
        XCTAssertEqual(AgentBar.speakerCategory(isSpeaking: true, agent: nil, last: "atlas"), "pulsar")
        XCTAssertEqual(AgentBar.speakerCategory(isSpeaking: true, agent: "atlas"), "atlas")
        XCTAssertEqual(AgentBar.speakerCategory(isSpeaking: false, agent: "atlas"), "pulsar")
        XCTAssertEqual(AgentBar.titleEmoji("🛠 Build project"), "🛠")
        XCTAssertEqual(AgentBar.titleEmoji("Session 123"), "")
        XCTAssertEqual(AgentBar.clampedWidth(1), 260)
        XCTAssertEqual(AgentBar.clampedWidth(999), 420)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let removed = ["Floating" + "HeadsView", "Floating" + "PanelController", "Speaking" + "Panel", "Subtitle" + "BubbleView"]
        for case let url as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for type in removed { XCTAssertFalse(text.contains(type), url.lastPathComponent + ": " + type) }
        }
        let routes = try String(contentsOf: sources.appendingPathComponent("HTTPServer/PulsarHTTPServer.swift"), encoding: .utf8)
        XCTAssertTrue(routes.contains("router.get(\"/sessions\")"))
        XCTAssertTrue(routes.contains("DaemonAuthMiddleware(port: port)"))
        XCTAssertTrue(routes.contains("ssePayload(event: \"sessions\""))
    }
}

/// Opt-in, local only: runs the live layer over this Mac's real sessions and prints the live set size.
final class LiveLayerAudit: XCTestCase {
    func testPrintLive() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_LIVE_LAYER_AUDIT"] == "1" else { throw XCTSkip("Set PULSAR_LIVE_LAYER_AUDIT=1.") }
        let engine = LiveSessions()
        let start = Date()
        await engine.start(pollProcesses: false)
        let snapshot = await engine.snapshot()
        print("LAUDIT refresh_s", String(format: "%.2f", Date().timeIntervalSince(start)), "all", snapshot.sessions.count, "live", snapshot.live.count,
              "live_top", snapshot.live.filter { $0.parentId == nil }.count, "live_sub", snapshot.live.filter { $0.parentId != nil }.count)
        try await SafeSleep.sleep(nanoseconds: 800_000_000)
        await engine.refreshAndWait()
        let warmStart = Date()
        for _ in 0..<5 { await engine.refreshAndWait() }
        print("LAUDIT warm_refresh_ms", String(format: "%.1f", Date().timeIntervalSince(warmStart) * 1000 / 5))
        await engine.stop()
    }
}
