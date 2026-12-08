import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Work that runs without writing a transcript must stay on the map.
final class MapLivenessTests: XCTestCase {
    private func home() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A real, long-lived process whose executable is named `codex`, started detached.
    private func startCodex(_ root: URL) throws -> Process {
        let source = root.appendingPathComponent("codex.c"), binary = root.appendingPathComponent("codex")
        try Data("#include <unistd.h>\nint main(void) { for (;;) sleep(60); }\n".utf8).write(to: source)
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc"); compile.arguments = [source.path, "-o", binary.path]
        try compile.run(); compile.waitUntilExit()
        try XCTSkipIf(compile.terminationStatus != 0, "No C compiler on this machine")
        let process = Process()
        process.executableURL = binary
        process.arguments = ["exec", "-c", "key=value", "Review the fixture"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        return process
    }

    func testRealCodexProcessAndQuietDesktopSessionStayOnTheMap() async throws {
        let root = try home(), codex = try startCodex(root)
        let records = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let id = UUID().uuidString, quiet = Date().addingTimeInterval(-8 * 60)
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_\(id)", "cliSessionId": id, "title": "Quiet fixture",
            "createdAt": quiet.timeIntervalSince1970 * 1000, "lastActivityAt": quiet.timeIntervalSince1970 * 1000])
            .write(to: records.appendingPathComponent("local_\(id).json"))
        // Files the desktop app keeps in the same folders.
        try Data(#"{"scheduledTasks":[]}"#.utf8).write(to: records.appendingPathComponent("scheduled-tasks.json"))
        try Data(#"{"tasks":[]}"#.utf8).write(to: records.appendingPathComponent("tasks.json"))
        let transcript = root.appendingPathComponent(".claude/projects/fixture/\(id).jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        var line = try JSONSerialization.data(withJSONObject: ["type": "assistant", "timestamp": ISO8601DateFormatter().string(from: quiet),
            "message": ["content": [["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "swift test"]]]]])
        line.append(10); try line.write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: quiet], ofItemAtPath: transcript.path)
        let claude = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--desktop", "--resume", id]))
        let pid = Int(codex.processIdentifier)
        let probe = SessionProcessProbe()
        let engine = LiveSessions(home: root, processProvider: { [claude] + (await probe.processes()).filter { $0.pid == pid } })
        // Cold, then warm: the warm pass used to raise the reader error forever.
        for pass in 0..<3 {
            await engine.refresh()
            let snapshot = await engine.snapshot()
            XCTAssertNil(snapshot.readerError, "pass \(pass)")
            var fetch = LiveMapFetchState()
            let received = try XCTUnwrap(fetch.receive(LiveSessionsSnapshot(presentationOf: snapshot), at: Date()))
            let rows = LiveMapGraph.rows(flow: .init(), live: received, missions: .init())
            XCTAssertTrue(rows.contains { $0.cliPID == pid }, "Codex, pass \(pass)")
            XCTAssertTrue(rows.contains { $0.cliSessionId == id }, "Desktop session, pass \(pass)")
        }
        await engine.stop()
    }

    func testJSONListBesideRecordsIsNotAReadError() async throws {
        let root = try home()
        let folder = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"[{"name":"one"},{"name":"two"}]"#.utf8).write(to: folder.appendingPathComponent("mod-commands.json"))
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_listed", "title": "Listed fixture"])
            .write(to: folder.appendingPathComponent("local_listed.json"))
        let engine = LiveSessions(home: root, processProvider: { [] })
        for pass in 0..<3 {
            await engine.refresh()
            let snapshot = await engine.snapshot()
            XCTAssertNil(snapshot.readerError, "pass \(pass)")
            XCTAssertTrue(snapshot.sessions.contains { $0.id == "local_listed" })
        }
        // A session file holding a list is a failed read of that row only.
        await engine.indexFilesChanged([folder.appendingPathComponent("local_bad.json").path])
        try Data("[]".utf8).write(to: folder.appendingPathComponent("local_bad.json"))
        // A good record torn mid-write keeps its last row.
        try Data("{".utf8).write(to: folder.appendingPathComponent("local_listed.json"))
        await engine.indexFilesChanged(["local_bad.json", "local_listed.json"].map { folder.appendingPathComponent($0).path })
        await engine.refresh()
        let torn = await engine.snapshot()
        XCTAssertNil(torn.readerError)
        XCTAssertEqual(torn.sessions.first { $0.id == "local_listed" }?.title, "Listed fixture")
        await engine.stop()
    }

    /// A record caught half-written, then completed with the same size and modification time.
    func testHalfWrittenRecordRecoversAtTheSameSizeAndTime() async throws {
        let root = try home()
        let folder = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = folder.appendingPathComponent("local_torn.json"), stamp = Date().addingTimeInterval(-30)
        let whole = try JSONSerialization.data(withJSONObject: ["sessionId": "local_torn", "cliSessionId": UUID().uuidString, "title": "Torn fixture"])
        func put(_ data: Data) throws {
            try data.write(to: record)
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: record.path)
        }
        try put(whole.prefix(whole.count / 2) + Data(repeating: 32, count: whole.count - whole.count / 2))
        let engine = LiveSessions(home: root, processProvider: { [] })
        await engine.start(pollProcesses: false)
        await engine.refresh()
        var snapshot = await engine.snapshot()
        XCTAssertNotNil(snapshot.readerError)
        // No event is guaranteed for the completing write; the engine must retry by itself.
        try put(whole)
        let deadline = Date().addingTimeInterval(15)
        repeat {
            try await SafeSleep.sleep(.milliseconds(200)); snapshot = await engine.snapshot()
        } while snapshot.readerError != nil && Date() < deadline
        XCTAssertNil(snapshot.readerError)
        XCTAssertTrue(snapshot.sessions.contains { $0.id == "local_torn" })
        await engine.stop()
    }

    func testLonePulsarKeepsItsOrdinarySize() {
        for size in [CGSize(width: 360, height: 400), CGSize(width: 900, height: 700), CGSize(width: 1500, height: 1000)] {
            let scene = LiveMapScene(rows: [])
            let scale = LiveMapTransform.fit(scene: scene, in: CGRect(origin: .zero, size: size)).scale
            XCTAssertLessThanOrEqual(scale * 56, 56.5)
            XCTAssertGreaterThan(scale * 56, 30)
        }
    }

    func testUnreadableRecordNeverFreezesTheMap() {
        var row = LiveSession(id: "work", title: "Work", startedAt: Date(), lastActivityAt: Date())
        row.isRunning = true; row.state = .tool
        var fetch = LiveMapFetchState(); let now = Date()
        let next = LiveSessionsSnapshot(sessions: [row], readerError: "Session record unreadable. Showing stale data.")
        XCTAssertEqual(fetch.receive(next, at: now)?.sessions.count, 1)
        XCTAssertTrue(fetch.stale(at: now.addingTimeInterval(10)))
    }

    func testPersistentCodexServicesAreNotWork() {
        for service in ["app-server", "exec-server"] {
            XCTAssertNil(SessionProcess.parse(pid: 1, arguments: ["codex", "-c", "features.code_mode_host=true", service, "--flag"]))
        }
        XCTAssertNotNil(SessionProcess.parse(pid: 1, arguments: ["codex", "exec", "-c", "a=b", "Review"]))
    }

    func testBackgroundJobSurvivesPresentation() {
        var row = LiveSession(id: "work", title: "Work", startedAt: Date(), lastActivityAt: Date())
        row.live = true; row.isRunning = true; row.state = .waiting_on_user
        row.recoveryEvidence = SessionRecoveryEvidence(backgroundJobs: ["shell"])
        let live = LiveSessionsSnapshot(presentationOf: .init(sessions: [row]))
        XCTAssertEqual(LiveMapGraph.rows(flow: .init(), live: live, missions: .init()).count, 1)
        row.isRunning = false; row.live = false
        XCTAssertTrue(LiveMapGraph.rows(flow: .init(), live: .init(presentationOf: .init(sessions: [row])), missions: .init()).isEmpty)
    }

    /// Scroll positions are the thumb's business; they must not rebuild the content.
    @MainActor func testScrollingDoesNotRebuildContent() async throws {
        final class Count { var builds = 0 }
        let count = Count()
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: OverlayScrollView {
            let _ = (count.builds += 1)
            LazyVStack { ForEach(0..<50) { Text("Row \($0)").frame(height: CGFloat(20 + ($0 % 5) * 14)) } }
        })
        window.contentView = host; window.orderBack(nil)
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(20)) }
        let before = count.builds
        func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
        let scroll = try XCTUnwrap(find(host))
        for y in stride(from: 10, through: 100, by: 10) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView)
            try await SafeSleep.sleep(.milliseconds(20))
        }
        XCTAssertEqual(count.builds, before)
        window.close()
    }

    /// The Agents module must come to rest: no body rebuilds once nothing changes.
    @MainActor func testAgentsModuleSettlesWithHistory() async throws {
        let model = DashboardViewModel()
        model.playback = PlaybackState(spokenHistoryURL: try home().appendingPathComponent("speech.jsonl"))
        model.playback.recentLines = (0..<50).map { index in
            PlaybackState.SpokenLine(id: "l\(index)", timestamp: Date().addingTimeInterval(Double(-index) * 4000), category: "nova",
                text: String(repeating: "Fixture line of work. ", count: 1 + index % 9), sessionRef: nil, sessionTitle: nil)
        }
        var rows: [LiveSession] = []
        for index in 0..<21 {
            var row = LiveSession(id: "s\(index)", title: "Session \(index)", startedAt: Date(), lastActivityAt: Date())
            row.isRunning = true; row.state = .tool; row.status = String(repeating: "Status text ", count: 1 + index % 5)
            rows.append(row)
        }
        for (width, height) in [(300.0, 520.0), (300, 700), (360, 900)] {
            for error in [nil, "Session record unreadable. Showing stale data."] {
                let store = LiveSessionStore(snapshot: LiveSessionsSnapshot(sessions: rows, readerError: error))
                let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
                let host = NSHostingView(rootView: AgentBar(viewModel: model, sessions: store, embedded: true).frame(width: width, height: height))
                window.contentView = host; window.orderBack(nil)
                for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(25)) }
                let start = ProcessInfo.processInfo.systemUptime, cpu = clock()
                for _ in 0..<40 { host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(50)) }
                let share = Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / (ProcessInfo.processInfo.systemUptime - start)
                print("AGENTS_SETTLE \(Int(width))x\(Int(height)) error=\(error != nil) cpu=\(String(format: "%.1f", share * 100))%")
                XCTAssertLessThan(share, 0.25)
                // Rest at offsets inside the lazy content, where its height is only estimated.
                func scrolls(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls) }
                for fraction in [0.15, 0.5, 0.85, 1.0] {
                    for view in scrolls(host) {
                        let room = max(0, (view.documentView?.bounds.height ?? 0) - view.contentView.bounds.height)
                        view.contentView.scroll(to: NSPoint(x: 0, y: room * fraction)); view.reflectScrolledClipView(view.contentView)
                    }
                    // New work and a new line arrive while scrolled away from the top.
                    model.playback.recentLines.insert(.init(id: UUID().uuidString, timestamp: Date(), category: "iris", text: "New fixture line of work that wraps onto a second row"), at: 0)
                    model.playback.recentLines = Array(model.playback.recentLines.prefix(50))
                    for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(25)) }
                    let start = ProcessInfo.processInfo.systemUptime, cpu = clock()
                    for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(50)) }
                    let share = Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / (ProcessInfo.processInfo.systemUptime - start)
                    print("AGENTS_SCROLL \(Int(width))x\(Int(height)) error=\(error != nil) at=\(fraction) cpu=\(String(format: "%.1f", share * 100))%")
                    XCTAssertLessThan(share, 0.25)
                }
                window.orderOut(nil); window.contentView = nil
            }
        }
    }
}
