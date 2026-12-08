import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class SessionDiscoveryTests: XCTestCase {
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    @discardableResult private func transcript(_ root: URL, _ id: String, _ lines: [[String: Any]], old: Bool = false) throws -> URL {
        let path = root.appendingPathComponent(".claude/projects/worktree/nested/\(id).jsonl")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var records = lines
        if !old {
            let stamp = ISO8601DateFormatter().string(from: Date())
            for index in records.indices where ["assistant", "user", "result", "session_end"].contains(records[index]["type"] as? String ?? "") && records[index]["timestamp"] == nil {
                records[index]["timestamp"] = stamp
            }
            // Naming metadata and file mtime cannot establish liveness; fresh fixtures
            // include a real timestamped conversation record.
            if !records.contains(where: { ["assistant", "user", "result", "session_end"].contains($0["type"] as? String ?? "") }) {
                records.append(["type": "assistant", "timestamp": stamp, "message": ["content": [["type": "tool_use", "id": "fixture", "name": "Read", "input": ["file_path": "Sources/Example.swift"]]]]])
            }
        }
        var data = Data()
        for line in records { data.append(try JSONSerialization.data(withJSONObject: line)); data.append(10) }
        try data.write(to: path)
        if old { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: path.path) }
        return path
    }
    private func row(arguments: [String], environment: [String: String] = [:], title: String, headless: Bool) async throws {
        let root = try home()
        let process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: arguments, environment: environment))
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refresh()
        let snap = await engine.snapshot()
        let session = try XCTUnwrap(snap.live.first)
        XCTAssertEqual(snap.sessionCount, 1)
        XCTAssertEqual(session.title, title); XCTAssertEqual(session.isHeadless, headless)
        XCTAssertNil(session.parentId); XCTAssertTrue(session.isRunning)
        XCTAssertEqual(snap.applying(to: RoutingFlowSnapshot()).targets.count, 1)
        XCTAssertEqual(snap.applying(to: RoutingFlowSnapshot()).sources[session.id]?.isHeadless, headless)
        await engine.stop()
    }
    func testProbeReusesArgumentsUntilProcessIdentityChanges() async throws {
        final class Input: @unchecked Sendable {
            let lock = NSLock()
            var identity = "first"
            var argumentReads = 0
            func rows() -> [ProcessReading] {
                lock.withLock { [ProcessReading(pid: 900001, parent: 1, name: "codex", identity: identity)] }
            }
            func arguments() -> ([String], [String: String]) {
                lock.withLock { argumentReads += 1; return (["codex", "exec", "Sample task"], [:]) }
            }
            func replace() { lock.withLock { identity = "replacement" } }
            func count() -> Int { lock.withLock { argumentReads } }
        }
        let input = Input()
        let probe = SessionProcessProbe(candidates: { input.rows() }, arguments: { _ in input.arguments() })
        let first = await probe.recoveryOwners()
        XCTAssertEqual(first?.count, 1)
        let second = await probe.recoveryOwners()
        XCTAssertEqual(first, second)
        XCTAssertEqual(input.count(), 1, "Unchanged PID/start identity reuses argv/environment")
        input.replace()
        _ = await probe.recoveryOwners()
        XCTAssertEqual(input.count(), 2, "A reused PID must reread identity evidence")
        XCTAssertEqual(SessionProcessProbe.interval(liveAndVisible: false), 10)
        XCTAssertEqual(SessionProcessProbe.interval(liveAndVisible: true), 2)
    }

    func testHeadlessPrintFromAnotherSessionsShell() async throws {
        try await row(arguments: ["/usr/local/bin/claude", "-p", "fixture", "--session-id", "own-session", "--name", "Headless fixture"], environment: ["CLAUDE_CODE_SESSION_ID": "shell-parent"], title: "Headless fixture", headless: true)
    }
    func testBackgroundOriginAndEqualsArguments() async throws {
        try await row(arguments: ["claude", "--bg", "--session-id=background", "--name=Background fixture"], title: "Background fixture", headless: true)
    }
    func testDesktopFlagOrigin() async throws {
        try await row(arguments: ["claude", "--desktop", "--resume", "desktop", "--name", "Desktop fixture"], title: "Desktop fixture", headless: false)
    }
    func testCodexExecOrigin() async throws {
        try await row(arguments: ["codex", "exec", "resume", "codex-own", "--name", "Codex fixture"], environment: ["CLAUDE_CODE_SESSION_ID": "shell-parent"], title: "Codex fixture", headless: true)
        XCTAssertNil(SessionProcess.parse(pid: 1, arguments: ["codex", "app-server"]))
        XCTAssertNil(SessionProcess.parse(pid: 2, arguments: ["claude", "auth", "status"]))
        XCTAssertNil(SessionProcess.parse(pid: 3, arguments: ["claude", "--version"]))
    }
    func testEnvironmentIdentityAndUnidentifiedChildAreSeparate() async throws {
        let own = try XCTUnwrap(SessionProcess.parse(pid: 1, arguments: ["claude"], environment: ["CLAUDE_CODE_SESSION_ID": "own-session"]))
        XCTAssertEqual(own.sessionID, "own-session")
        let child = try XCTUnwrap(SessionProcess.parse(pid: 2, arguments: ["claude", "-p", "fixture"], environment: ["CLAUDE_CODE_SESSION_ID": "shell-parent"]))
        XCTAssertNil(child.sessionID)
        XCTAssertEqual(child.fallbackID, "cli-claude-2")
        try await row(arguments: ["claude", "-p", "fixture"], environment: ["CLAUDE_CODE_SESSION_ID": "shell-parent"], title: "Claude CLI", headless: true)
    }
    func testDesktopRecordOriginAndTranscriptNamePrecedence() async throws {
        let root = try home(), cli = "desktop-cli", id = "local_desktop"
        try transcript(root, cli, [["type": "agent-name", "agentName": "Transcript fixture"]])
        let path = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture/\(id).json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["sessionId": id, "cliSessionId": cli, "title": "Session fixture", "lastActivityAt": Date().timeIntervalSince1970 * 1000]).write(to: path)
        let engine = LiveSessions(home: root)
        await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 1); XCTAssertEqual(snap.live.first?.id, id)
        XCTAssertEqual(snap.live.first?.title, "Transcript fixture"); XCTAssertFalse(snap.live.first?.isHeadless ?? true)
        await engine.stop()
    }
    func testPulsarLaunchOrigin() async throws {
        let root = try home(), engine = LiveSessions(home: root)
        await engine.recordLaunched(LaunchedSession(requestId: "fixture", sessionId: "pulsar-session", title: "Pulsar fixture", startedAt: Date()))
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.live.first?.title, "Pulsar fixture"); XCTAssertEqual(snap.live.first?.isHeadless, true)
        await engine.stop()
    }
    func testFreshWorktreeTranscriptsAndHistoricalFloodGuard() async throws {
        let root = try home()
        for i in 0..<558 { try transcript(root, "history-\(i)", [["type": "summary", "summary": "Historical fixture"]], old: true) }
        let names = [["agentName": "Agent name fixture"], ["aiTitle": "AI title fixture"], ["customTitle": "Custom title fixture"], ["type": "user", "message": ["content": "Inspect fresh worktree fixture"]]] as [[String: Any]]
        for (i, name) in names.enumerated() { try transcript(root, "fresh-\(i)", [name]) }
        let engine = LiveSessions(home: root)
        await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 4); XCTAssertTrue(snap.live.allSatisfy(\.isHeadless))
        XCTAssertFalse(snap.sessions.contains { $0.id.hasPrefix("history-") })
        let bytes = await engine.bytesRead
        for _ in 0..<3 { await engine.refresh() }
        let warmBytes = await engine.bytesRead
        XCTAssertEqual(bytes, warmBytes)
        let new = try transcript(root, "event-fixture", [["type": "name", "name": "Event fixture"]])
        await engine.indexFilesChanged([new.path]); await engine.refresh()
        let changed = await engine.snapshot()
        XCTAssertEqual(changed.sessionCount, 5)
        await engine.stop()
    }
    func testRunningProcessNamesOldTranscriptAndWinsTitle() async throws {
        let root = try home()
        try transcript(root, "old-live", [["agentName": "Old fixture"], ["type": "session_end"]], old: true)
        let process = try XCTUnwrap(SessionProcess.parse(pid: 10, arguments: ["claude", "-p", "fixture", "--resume", "old-live", "--name", "Running fixture"]))
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 1); XCTAssertEqual(snap.live.first?.title, "Running fixture")
        await engine.stop()
    }
    func testSubagentDirectoryRepairsWrongShellParent() async throws {
        let root = try home(), engine = LiveSessions(home: root)
        try transcript(root, "shell-parent", [["agentName": "Shell fixture"]])
        try transcript(root, "headless-child", [["agentName": "Child fixture"]])
        await engine.refresh()
        await engine.hook("SubagentStart", body: ["session_id": "shell-parent", "agent_id": "worker"])
        let path = try transcript(root, "headless-child/subagents/agent-worker", [["type": "assistant", "message": ["content": "Inspect fixture"]]])
        await engine.indexFilesChanged([path.path]); await engine.refresh()
        var snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 2); XCTAssertEqual(snap.agentCount, 1)
        XCTAssertEqual(snap.live.first { $0.id.hasSuffix("/agent-worker") }?.parentId, "headless-child")
        await engine.hook("SubagentStart", body: ["session_id": "shell-parent", "agent_id": "worker"])
        snap = await engine.snapshot()
        XCTAssertEqual(snap.agentCount, 1)
        XCTAssertEqual(snap.live.first { $0.id.hasSuffix("/agent-worker") }?.openSessionId, "headless-child")
        let metadata = AgentMapStore.attach([DaemonAPI.InFlightDrone(agent_id: "worker", category: "nova", session_id: "shell-parent")], to: AgentMapSnapshot().applyingLive(snap))
        XCTAssertEqual(metadata.drones.first?.sessionID, "headless-child", "the rendered drone must use transcript ownership too")
        let topology = CommandCentreSessionTopology(snapshot: snap.applying(to: RoutingFlowSnapshot()), metadata: metadata)
        XCTAssertEqual(topology.children["headless-child"]?.count, 1)
        XCTAssertNil(topology.children["shell-parent"])
        await engine.stop()
    }
    func testReparentingPreservesNewerSubagentStop() async throws {
        let root = try home(), engine = LiveSessions(home: root), now = Date()
        try transcript(root, "shell-parent", [["agentName": "Shell fixture"]])
        try transcript(root, "owner", [["agentName": "Owner fixture"]])
        await engine.refresh(now: now)
        await engine.hook("SubagentStop", body: ["session_id": "shell-parent", "agent_id": "stopped"], now: now.addingTimeInterval(2))
        let path = try transcript(root, "owner/subagents/agent-stopped", [["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: now), "message": ["content": "Earlier fixture work"]]])
        await engine.indexFilesChanged([path.path]); await engine.refresh(now: now.addingTimeInterval(3))
        let snap = await engine.snapshot(now: now.addingTimeInterval(3))
        let child = try XCTUnwrap(snap.sessions.first { $0.id == "owner/agent-stopped" })
        XCTAssertEqual(child.state, .ended); XCTAssertFalse(child.live)
        XCTAssertNil(snap.sessions.first { $0.id == "shell-parent/agent-stopped" })
        await engine.stop()
    }
    func testAgentIDsInOwningTranscriptOverrideHookParent() async throws {
        let root = try home(), engine = LiveSessions(home: root)
        try transcript(root, "shell-parent", [["agentName": "Shell fixture"]])
        await engine.refresh()
        await engine.hook("SubagentStart", body: ["session_id": "shell-parent", "agent_id": "embedded"])
        let path = try transcript(root, "child", [["agentName": "Child fixture"], ["toolUseResult": ["agentId": "embedded"]]])
        await engine.indexFilesChanged([path.path]); await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.agentCount, 1)
        XCTAssertEqual(snap.live.first { $0.id.hasSuffix("/agent-embedded") }?.parentId, "child")
        await engine.stop()
    }
    func testFreshSubagentFindsItsOldParentWithoutAProcess() async throws {
        let root = try home()
        try transcript(root, "owner", [["agentName": "Owner fixture"]], old: true)
        try transcript(root, "owner/subagents/agent-fresh", [["type": "assistant", "message": ["content": "Fresh fixture"]]])
        let engine = LiveSessions(home: root)
        await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 1); XCTAssertEqual(snap.agentCount, 1)
        XCTAssertEqual(snap.live.first { $0.parentId == nil }?.title, "Owner fixture")
        XCTAssertEqual(snap.live.first { $0.parentId != nil }?.parentId, "owner")
        await engine.stop()
    }
    func testProcessRegistryFindsGeneratedIdentityWithoutShellAttribution() async throws {
        let root = try home()
        try transcript(root, "own", [["agentName": "Named fixture"]])
        let process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "-p", "fixture", "--name", "Named fixture"], environment: ["CLAUDE_CODE_SESSION_ID": "parent"]))
            .applyingRegistry(["pid": 42, "procStart": "Tue Dec  1 12:00:00 2026", "sessionId": "own"], processStart: "Tue Dec 1 12:00:00 2026")
        let engine = LiveSessions(home: root, processProvider: { [process] })
        await engine.refresh(); await engine.refresh()
        let snap = await engine.snapshot()
        XCTAssertEqual(snap.sessionCount, 1); XCTAssertEqual(snap.live.first?.id, "own")
        XCTAssertTrue(snap.live.first?.isRunning ?? false); XCTAssertNil(snap.live.first?.parentId)
        await engine.stop()
    }
    func testRegistryRejectsReusedPIDAndPreservesExplicitArguments() throws {
        let process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "-p", "fixture", "--session-id", "explicit", "--name", "Explicit fixture"]))
        let raw: [String: Any] = ["pid": 42, "procStart": "Tue Dec 1 12:00:00 2026", "sessionId": "generated", "name": "Registry fixture"]
        let result = process.applyingRegistry(raw, processStart: "Tue Dec 1 12:00:00 2026")
        XCTAssertEqual(result.sessionID, "explicit"); XCTAssertEqual(result.name, "Explicit fixture")
        XCTAssertEqual(result.sessionTitle, "Registry fixture")
        let unknown = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "-p", "fixture"]))
        XCTAssertNil(unknown.applyingRegistry(raw, processStart: "Tue Dec 1 13:00:00 2026").sessionID)
        var wrongPID = raw; wrongPID["pid"] = 43
        XCTAssertNil(unknown.applyingRegistry(wrongPID, processStart: "Tue Dec 1 12:00:00 2026").sessionID)
    }
    func testProcessExitAllowsCardToExpire() async throws {
        actor Fixture {
            var processes: [SessionProcess]
            init(_ processes: [SessionProcess]) { self.processes = processes }
            func read() -> [SessionProcess] { processes }
            func end() { processes = [] }
        }
        let root = try home(), now = Date()
        let process = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["codex", "exec", "--name", "Exit fixture"]))
        let fixture = Fixture([process])
        let engine = LiveSessions(home: root, processProvider: { await fixture.read() })
        await engine.refresh(now: now)
        await fixture.end()
        await engine.refresh(now: now.addingTimeInterval(601))
        let snap = await engine.snapshot(now: now.addingTimeInterval(601))
        XCTAssertTrue(snap.live.isEmpty)
        await engine.stop()
    }
    @MainActor func testHeadlessTagRendersOnBothSurfaces() throws {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 120), styleMask: [], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HeadlessSessionTag())
        window.layoutIfNeeded()
        XCTAssertFalse(window.isOnAnyScreen)
        let source = SessionSource(id: "fixture", title: "Fixture", section: nil, isHeadless: true)
        let renderer = ImageRenderer(content: CommandCentreSessionCard(source: source, status: "Working", size: CGSize(width: 260, height: 120)))
        XCTAssertNotNil(renderer.cgImage)
        window.orderOut(nil)
    }
}

/// Opt-in machine audit prints counts and timing only, never user titles or paths.
final class SessionDiscoveryAudit: XCTestCase {
    func testProcessesAndFreshTranscripts() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_LIVE_LAYER_AUDIT"] == "1" else { throw XCTSkip("Set PULSAR_LIVE_LAYER_AUDIT=1") }
        let now = Date()
        let processes = await SessionProcessProbe.shared.processes()
        let processError = await SessionProcessProbe.shared.readError
        let rawPS = CodexProbe.output("/bin/ps", ["-ww", "-axo", "comm="])
        let psCounts = rawPS.split(separator: "\n").map { URL(fileURLWithPath: String($0).trimmingCharacters(in: .whitespaces)).lastPathComponent }
        print("DISCOVERY_AUDIT ps_readable", !rawPS.isEmpty, "claude", psCounts.filter { $0 == "claude" }.count, "codex", psCounts.filter { $0 == "codex" }.count,
              "session_processes", processes.count, "process_probe_available", processError == nil)
        let files = SessionFileIndex.projects.files()
        let fresh = files.filter { path in
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.modificationDate] as? Date else { return false }
            return ActiveSessionRule.isActive(lastActivity: modified, now: now)
        }
        print("DISCOVERY_AUDIT transcripts", files.count, "fresh_top", fresh.filter { !$0.path.contains("/subagents/") }.count, "fresh_sub", fresh.filter { $0.path.contains("/subagents/") }.count)
        let engine = LiveSessions()
        let start = ContinuousClock.now
        await engine.start(pollProcesses: false)
        let snap = await engine.snapshot()
        print("DISCOVERY_AUDIT live_sessions", snap.sessionCount, "live_agents", snap.agentCount, "cold_ms", Double(start.duration(to: .now).components.attoseconds) / 1e15 + Double(start.duration(to: .now).components.seconds) * 1000)
        let missing = processes.filter { process in
            !snap.live.contains { row in
                row.id == process.fallbackID || row.id == process.workerID || process.sessionID.map { row.id == $0 || row.cliSessionId == $0 || row.id == "local_" + $0 } == true
            }
        }
        print("DISCOVERY_AUDIT process_cards_missing", processError == nil ? String(missing.count) : "unavailable")
        try await SafeSleep.sleep(nanoseconds: 800_000_000)
        await engine.refreshAndWait()
        let warm = ContinuousClock.now
        let before = await engine.bytesRead
        for _ in 0..<5 { await engine.refreshAndWait() }
        let duration = warm.duration(to: .now).components
        let after = await engine.bytesRead
        print("DISCOVERY_AUDIT warm_refresh_ms", String(format: "%.2f", (Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15) / 5), "appended_bytes", after - before)
        await engine.stop()
    }
}


/// One-shot headless processes (`claude -p` from tests, helpers or scripts) must not
/// fill the live map with "Claude CLI" nodes after they exit (8 Dec 2026: 57 such rows).
final class OneShotLingerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func exitedOneShot(title: String = "Claude CLI") -> LiveSession {
        var row = LiveSession(id: UUID().uuidString, cliSessionId: nil, title: title, startedAt: start, lastActivityAt: start)
        row.isHeadless = true; row.processGone = true; row.isRunning = false; row.state = .idle
        return row
    }

    func testExitedUnnamedOneShotLeavesAfterLinger() {
        let row = exitedOneShot()
        XCTAssertTrue(row.isUnnamedOneShot)
        XCTAssertTrue(row.isLive(at: start.addingTimeInterval(60)))
        XCTAssertFalse(row.isLive(at: start.addingTimeInterval(LiveSession.oneShotLinger)))
        XCTAssertFalse(exitedOneShot(title: "Codex exec").isLive(at: start.addingTimeInterval(121)))
    }

    func testRunningProcessStays() {
        var row = exitedOneShot(); row.processGone = nil; row.isRunning = true
        XCTAssertFalse(row.isUnnamedOneShot)
        XCTAssertTrue(row.isLive(at: start.addingTimeInterval(3_600)))
    }

    func testNamedChildOrDesktopRowsKeepTheNormalWindow() {
        var named = exitedOneShot(title: "Build text audit page")
        XCTAssertFalse(named.isUnnamedOneShot)
        XCTAssertTrue(named.isLive(at: start.addingTimeInterval(300)))
        var child = exitedOneShot(); child.parentId = "parent"
        XCTAssertTrue(child.isLive(at: start.addingTimeInterval(300)))
        var desktop = exitedOneShot(); desktop.isHeadless = false
        XCTAssertTrue(desktop.isLive(at: start.addingTimeInterval(300)))
        named.processGone = nil
        XCTAssertTrue(named.isLive(at: start.addingTimeInterval(300)))
    }

    func testExternalWorkerKeepsTheNormalWindow() {
        var row = exitedOneShot(); row.externalWorker = true
        XCTAssertFalse(row.isUnnamedOneShot)
    }

    func testSnapshotRunsNeverResolveARealCLI() {
        let real = URL(fileURLWithPath: "/usr/local/bin/claude")
        XCTAssertNil(NativeChatModel.cliResolver(snapshot: true, { real })())
        XCTAssertEqual(NativeChatModel.cliResolver(snapshot: false, { real })(), real)
    }
}
