import AppKit
import Darwin
import Hummingbird
import ObjectiveC.runtime
import QuartzCore
import SwiftUI
import XCTest
@testable import Pulsar

/// Real main-window hierarchy in a fresh process so singleton fixtures/preferences never
/// leak into another test or touch the installed app. Default: 2s per visibility state;
/// PULSAR_PERF_TEST=1: 20s per state. CPU is ONE main thread, not process CPU or wall time.
@MainActor
final class MainWindowPerformanceTests: XCTestCase {
    func testLiveWindow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_PERF_CHILD"] == "1" else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-perf-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let log = directory.appendingPathComponent("result.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest", "PulsarTests.MainWindowPerformanceTests/testLiveWindow",
                                 Bundle(for: Self.self).bundlePath]
            process.environment = env.merging(["PULSAR_PERF_CHILD": "1", "PULSAR_UI_SNAPSHOTS": directory.path,
                "PULSAR_CC_FIXTURE": "3", "PULSAR_STORAGE": directory.path]) { _, new in new }
            process.standardOutput = output; process.standardError = output
            try process.run()
            let deadline = Date().addingTimeInterval(env["PULSAR_PERF_TEST"] == "1" ? 150 : 60)
            while process.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(100)) }
            if process.isRunning { process.terminate(); XCTFail("Main-window perf harness timed out") }
            let result = try String(contentsOf: log, encoding: .utf8)
            print(result)
            XCTAssertFalse(process.isRunning)
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 0, result) }
            XCTAssertTrue(result.contains("PULSAR_PERF phase=visible"), result)
            return
        }
        XCTAssertTrue(UISnapshotMode.enabled)
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: UISnapshotMode.isolatedHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: UISnapshotMode.isolatedHome) }
        let defaults = UISnapshotMode.defaults
        defer { defaults.removePersistentDomain(forName: "Pulsar.UISnapshots.\(ProcessInfo.processInfo.processIdentifier)") }
        defaults.set(true, forKey: "onboarding.complete")
        defaults.set(false, forKey: NativeChatSettings.fallbackKey)
        let modules = ModuleLayoutStore.shared
        modules.apply(.default)
        modules.reveal(.cast)
        let home = UISnapshotMode.isolatedHome
        let store = AgentMapStore(clearedURL: home.appendingPathComponent("cleared.json"), markDoneURL: home.appendingPathComponent("done.json"))
        let vm = DashboardViewModel()
        vm.connectionStatus = .connected
        let map = try XCTUnwrap(CommandCentreFixture.snapshot(environment: ["PULSAR_CC_FIXTURE": "3"]))
        store.apply(map)
        let start = Date()
        var live = LiveSessionsSnapshot(sessions: (0..<3).map { index in
            LiveSession(id: "fixture-\(index)", cliSessionId: "cli-fixture-\(index)", title: "Fixture session \(index)",
                droneCategory: ["nova", "voyager", "sentinel"][index], state: .tool, status: "Reading transcript",
                startedAt: start, lastActivityAt: start, isRunning: true, live: true)
        })
        LiveSessionStore.shared.installUISnapshot(live)
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host = NSHostingView.frameSized(rootView: CommandCentreView(store: store, slack: SlackWebModel(), setup: SetupModel(), viewModel: vm)
            .defaultAppStorage(defaults).environment(vm))
        // Match shipping sizing options; this intentionally catches intrinsic-size negotiation.
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close(); vm.disconnect() }
        let client = SSEClient(url: URL(string: "http://127.0.0.1:1/events")!) { events, status in
            vm.applySSEUpdate(events, status: status)
        }
        defer { client.disconnect() }
        let sse = Data("event: state\ndata: {\"playing\":false,\"queued\":0,\"total\":0,\"items\":[],\"paused\":false,\"channel_paused\":[]}\n\nevent: drones_in_flight\ndata: {\"drones\":{}}\n\nevent: pause_state\ndata: {\"global_paused\":false,\"channel_paused\":[]}\n\n".utf8)
        // Warm font/image/SwiftUI caches outside measurement.
        try await SafeSleep.sleep(.seconds(1))
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        try await scriptedDrag(in: window, root: host, extended: env["PULSAR_PERF_TEST"] == "1")
        let counter = HostingLayoutCounter(root: host)
        defer { counter.restore() }
        let duration = env["PULSAR_PERF_TEST"] == "1" ? 20.0 : 2.0
        for phase in ["visible", "occluded", "closed"] {
            if phase != "visible" {
                window.simulatedOcclusion = []
                if phase == "closed" { window.orderOut(nil); store.windowClosed() }
                NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            try await SafeSleep.sleep(.milliseconds(300))
            let layouts = counter.count
            let counts = counter.counts
            let cpu = try mainThreadCPU()
            let clock = ProcessInfo.processInfo.systemUptime
            var tick = 0
            var snapshots = 0
            var nextSnapshot = 0.0, nextMapPoll = 0.0
            while ProcessInfo.processInfo.systemUptime - clock < duration {
                let elapsed = ProcessInfo.processInfo.systemUptime - clock
                if elapsed >= nextSnapshot {
                    nextSnapshot += 0.5
                    let index = snapshots % 3
                    live.sessions[index].lastActivityAt = Date()
                    live.sessions[index].status = "Reading transcript \(snapshots)"
                    live.eventObservedAt = Date()
                    LiveSessionStore.shared.installUISnapshot(live)
                    store.applyMissionSource(MissionBoard(), live: live)
                    snapshots += 1
                }
                if elapsed >= nextMapPoll { store.apply(map); nextMapPoll += 5 }
                client.receive(sse)
                // Offscreen fixtures need visible display servicing. Occluded/closed windows
                // must use their natural scheduling: explicitly laying them out adds work
                // the shipping app does not perform and masks background suspension.
                if phase == "visible" { host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
                tick += 1
                try await SafeSleep.sleep(.milliseconds(50))
            }
            let seconds = ProcessInfo.processInfo.systemUptime - clock
            let cpuSeconds = try mainThreadCPU() - cpu
            let passes = counter.count - layouts
            let percent = 100 * cpuSeconds / seconds
            print(String(format: "PULSAR_PERF phase=%@ wall_s=%.3f main_cpu_s=%.6f main_cpu_pct=%.3f hosting_layouts=%d snapshots=%d sse_events=%d", phase, seconds, cpuSeconds, percent, passes, snapshots, tick * 3))
            print("PULSAR_PERF layouts_by_host=", counter.counts.map { "\($0.key):\($0.value - (counts[$0.key] ?? 0))" }.sorted().joined(separator: ","))
            XCTAssertFalse(window.isOnAnyScreen)
            XCTAssertEqual(window.frame.origin, OffscreenTestWindow.origin)
            XCTAssertGreaterThan(snapshots, 2)
            // Debug builds and shared CI hosts vary. The extended run prints goal-level data;
            // the default suite catches layout storms without asserting machine-specific <5%.
            let limit = duration > 2 ? (phase == "visible" ? 5.0 : 1.0) : 15.0
            XCTAssertLessThan(percent, limit, "\(phase): main-thread CPU regression")
            XCTAssertLessThan(Double(passes) / seconds, 180, "\(phase): hosting layout storm")
        }
    }

    func testMapAtInstalledScale() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_MAP_PERF_CHILD"] == "1" else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("map-scale-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let log = directory.appendingPathComponent("result.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xctest", "-XCTest", "PulsarTests.MainWindowPerformanceTests/testMapAtInstalledScale", Bundle(for: Self.self).bundlePath]
            process.environment = env.merging(["PULSAR_MAP_PERF_CHILD": "1", "PULSAR_UI_SNAPSHOTS": directory.path, "PULSAR_STORAGE": directory.path]) { _, new in new }
            process.standardOutput = output; process.standardError = output
            try process.run()
            let deadline = Date().addingTimeInterval(120)
            while process.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(100)) }
            if process.isRunning { process.terminate(); XCTFail("Map scale harness timed out") }
            let result = try String(contentsOf: log, encoding: .utf8)
            print(result)
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 0, result) }
            XCTAssertTrue(result.contains("MAP_HOTFIX_PERF"), result)
            return
        }
        _ = NSApplication.shared
        // The alpha-zero fixture must retain the scheduling policy of the open
        // user window it represents, as the steady-state CPU harness does.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Visible map frame measurement")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let root = UISnapshotMode.isolatedHome
        let records = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let now = Date()
        var processes: [SessionProcess] = []
        for index in 0..<830 {
            let id = "local_scale-\(index)"
            // Installed scale: 830 records on disk, only the 30 with a process were active in the last ten minutes.
            // The map mirrors Agents membership, so every recently active record would be a node.
            let active = index < 30 ? now : now.addingTimeInterval(-3600)
            let record: [String: Any] = ["sessionId": id, "cliSessionId": "scale-\(index)", "title": "Sample task \(index)", "lastActivityAt": active.timeIntervalSince1970 * 1000]
            try JSONSerialization.data(withJSONObject: record).write(to: records.appendingPathComponent("\(id).json"))
            if index < 30 { processes.append(try XCTUnwrap(SessionProcess.parse(pid: 20_000 + index, arguments: ["claude", "--resume", "scale-\(index)"]))) }
        }
        let running = processes
        let engine = LiveSessions(home: root, processProvider: { running })
        await engine.refreshAndWait(now: now)
        for index in 0..<30 { await engine.hook("PreToolUse", body: ["session_id": "scale-\(index)", "tool_name": "Read"], now: now) }
        for index in 0..<50 { await engine.hook("SubagentStart", body: ["session_id": "scale-\(index % 30)", "agent_id": "sample-\(index)", "description": "Check sample \(index)"], now: now) }
        let snapshot = await engine.snapshot()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: records.path).count, 830)
        let rows = LiveMapGraph.rows(flow: .init(), live: snapshot, missions: .init(), at: now)
        XCTAssertEqual(rows.filter { $0.parentId == nil }.count, 30)
        XCTAssertEqual(rows.filter { $0.parentId != nil }.count, 50)
        LiveSessionStore.shared.installUISnapshot(snapshot)
        AnswerInbox.shared.installUISnapshot(.init())
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host = NSHostingView.frameSized(rootView: LiveMapView(flow: .init(), metadata: .init(), visible: true, open: { _ in }))
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close(); LiveSessionStore.shared.installUISnapshot(.init()) }
        try await SafeSleep.sleep(.seconds(2))
        host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let cpuStart = try mainThreadCPU(), wallStart = ProcessInfo.processInfo.systemUptime
        // Exercise the real on-disk reader and publish fresh live work throughout.
        for tick in 0..<100 {
            if tick % 50 == 0 { await engine.refreshAndWait() }
            if tick % 5 == 0 {
                await engine.hook("PreToolUse", body: ["session_id": "scale-0", "tool_name": "Read"], now: Date())
                LiveSessionStore.shared.installUISnapshot(await engine.snapshot())
            }
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(100))
        }
        let cpu = (try mainThreadCPU() - cpuStart) / (ProcessInfo.processInfo.systemUptime - wallStart) * 100
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let input = try XCTUnwrap(descendants(host).compactMap { $0 as? LiveMapInput.InputView }.first)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        var frames: [Double] = [], readbacks: [Double] = []
        for _ in 0..<120 {
            let start = CACurrentMediaTime()
            input.input?.pan(CGSize(width: 1, height: 0))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            frames.append((CACurrentMediaTime() - start) * 1000)
            // Export redraws the entire native window into a synchronous bitmap,
            // including unchanged controls. Keep that cost separate from a frame's
            // layout/display servicing, while still forcing real raster output.
            host.cacheDisplay(in: host.bounds, to: bitmap)
            readbacks.append((CACurrentMediaTime() - start) * 1000)
            try await SafeSleep.sleep(.milliseconds(17))
        }
        frames.sort(); readbacks.sort()
        let readbackP95 = readbacks[Int(Double(readbacks.count - 1) * 0.95)]
        let p95 = frames[Int(Double(frames.count - 1) * 0.95)]
        let report = "MAP_HOTFIX_PERF disk=830 live=30 agents=50 visible=1440x900 main_thread_cpu_percent=\(cpu) pan_frames=120 frame_servicing_p95_ms=\(p95) frame_servicing_max_ms=\(frames.last!) full_window_bitmap_p95_ms=\(readbackP95)\n"
        print(report)
        if let path = env["PULSAR_MAP_PERF_REPORT"] { try report.write(toFile: path, atomically: true, encoding: .utf8) }
        XCTAssertLessThan(cpu, 5)
        XCTAssertLessThan(p95, 16.7)
        await engine.stop()
    }

    /// Installed-scale regression: real indexed files, recovery ON, the full window with
    /// System Health visible and a consuming SSE subscriber. rusage includes ALL threads.
    func testSteadyStateAtInstalledScale() async throws {
        try await installedScale(manyWriters: false)
    }

    func testManyConcurrentWriters() async throws {
        try await installedScale(manyWriters: true)
    }

    func testIdleAtInstalledScale() async throws {
        try await installedScale(manyWriters: false, idle: true)
    }

    private func installedScale(manyWriters: Bool, idle: Bool = false) async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PULSAR_STEADY_CHILD"] == "1" else {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("steady-scale-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let log = directory.appendingPathComponent("result.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            let test = idle ? "testIdleAtInstalledScale" : (manyWriters ? "testManyConcurrentWriters" : "testSteadyStateAtInstalledScale")
            process.arguments = ["xctest", "-XCTest", "PulsarTests.MainWindowPerformanceTests/" + test, Bundle(for: Self.self).bundlePath]
            process.environment = env.merging(["PULSAR_STEADY_CHILD": "1", "PULSAR_UI_SNAPSHOTS": directory.path,
                "PULSAR_STORAGE": directory.path]) { _, new in new }
            process.standardOutput = output; process.standardError = output
            try process.run()
            let deadline = Date().addingTimeInterval(150)
            while process.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(100)) }
            if process.isRunning { process.terminate(); XCTFail("Steady-state harness timed out") }
            let result = try String(contentsOf: log, encoding: .utf8)
            print(result)
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 0, result) }
            XCTAssertTrue(result.contains("STEADY_HOTFIX_PERF"), result)
            return
        }
        _ = NSApplication.shared
        // Match a user-open window even though the fixture must stay offscreen.
        // Prevent App Nap heuristics for this finite benchmark, allowing idle sleep.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Visible Pulsar window CPU measurement")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let home = UISnapshotMode.isolatedHome
        defer { try? FileManager.default.removeItem(at: home) }
        let projects = home.appendingPathComponent(".claude/projects/fixture")
        let records = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let now = Date(), formatter = ISO8601DateFormatter()
        let diskCount = manyWriters ? 912 : 830
        let liveCount = manyWriters ? 12 : 30
        let agentCount = manyWriters ? 0 : 50
        let ids = (0..<diskCount).map { String(format: "00000000-0000-4000-8000-%012d", $0) }
        var processes: [SessionProcess] = []
        for index in ids.indices {
            let id = ids[index], active = index < liveCount
            let stamp = formatter.string(from: now.addingTimeInterval(active ? -120 : -3600))
            var lines = Data()
            let title: [String: Any] = ["type": "custom-title", "customTitle": "Sample task \(index)", "timestamp": stamp]
            lines.append(try JSONSerialization.data(withJSONObject: title)); lines.append(10)
            for step in 0..<(active ? 60 : 1) {
                let event: [String: Any] = ["type": "assistant", "timestamp": stamp, "message": ["role": "assistant", "content": [
                    ["type": "tool_use", "id": "read-\(step)", "name": "Read", "input": ["file_path": "Sources/Example\(step).swift"]]]]]
                lines.append(try JSONSerialization.data(withJSONObject: event)); lines.append(10)
            }
            if manyWriters {
                // Mixed histories, including three 16 MiB transcripts. Creation is untimed;
                // steady writes must never reread these prefixes.
                let padding = index < 3 ? 16 * 1024 * 1024 : (index % 10 == 0 ? 256 * 1024 : 0)
                if padding > 0 { lines.insert(contentsOf: Data((String(repeating: " ", count: padding) + "\n").utf8), at: 0) }
            }
            try lines.write(to: projects.appendingPathComponent(id + ".jsonl"))
            let record: [String: Any] = ["sessionId": "local_" + id, "cliSessionId": id, "title": "Sample task \(index)",
                "lastActivityAt": now.addingTimeInterval(active ? -120 : -3600).timeIntervalSince1970 * 1000]
            try JSONSerialization.data(withJSONObject: record).write(to: records.appendingPathComponent("local_" + id + ".json"))
            if active { processes.append(try XCTUnwrap(SessionProcess.parse(pid: 20_000 + index, arguments: ["claude", "--resume", id]))) }
        }
        let running = processes
        let broadcaster = SSEBroadcaster()
        let reader = RoutingFlowReader(home: home, minimumPollInterval: 0)
        let engine = LiveSessions(home: home, reader: reader, processProvider: {
            if idle { _ = await SessionProcessProbe.shared.processes() }
            return running
        })
        await engine.start(broadcaster: broadcaster, pollProcesses: idle)
        if idle { await engine.setWindowVisible(true) }
        for index in 0..<agentCount { await engine.hook("SubagentStart", body: ["session_id": ids[index % liveCount], "agent_id": "sample-\(index)", "description": "Check sample \(index)"]) }
        let recovery = StallRecovery(home: home, enabled: { true }, owners: { running })
        // Prefer a real loopback connection. Managed sandboxes may deny bind(); retain
        // the same consuming SSE stream there and label the measured transport explicitly.
        var session: URLSession?, base: URL?, server: Task<Void, Error>?, consume: Task<Void, Error>?
        defer { consume?.cancel(); session?.invalidateAndCancel(); server?.cancel() }
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let bindError = errno
        if bound == 0 {
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
            }
            let nameError = errno
            close(socketFD)
            guard named == 0 else { throw POSIXError(POSIXErrorCode(rawValue: nameError) ?? .EIO) }
            let port = Int(UInt16(bigEndian: address.sin_port))
            let router = Router<BasicRequestContext>()
            let queue = AudioQueueActor()
            router.get("/events") { _, _ in
                try await PulsarHTTPServer.handleEvents(audioQueue: queue, sseBroadcaster: broadcaster, sessions: engine)
            }
            router.get("/sessions") { _, _ in
                Response(status: .ok, headers: [.contentType: "application/json"],
                    body: .init(byteBuffer: ByteBuffer(string: try await engine.sessionsJSON())))
            }
            let app = Application(router: router, configuration: .init(address: .hostname("127.0.0.1", port: port)))
            server = Task { try await app.runService() }
            let client = URLSession(configuration: .ephemeral)
            let url = URL(string: "http://127.0.0.1:\(port)")!
            session = client; base = url
            var ready = false
            for _ in 0..<50 {
                if let (_, response) = try? await client.data(from: url.appendingPathComponent("/sessions")),
                   (response as? HTTPURLResponse)?.statusCode == 200 { ready = true; break }
                try await SafeSleep.sleep(.milliseconds(100))
            }
            XCTAssertTrue(ready)
            consume = Task {
                let (bytes, _) = try await client.bytes(from: url.appendingPathComponent("/events"))
                for try await _ in bytes.lines { if Task.isCancelled { break } }
            }
            for _ in 0..<50 {
                if await broadcaster.clientCount > 0 { break }
                try await SafeSleep.sleep(.milliseconds(100))
            }
        } else {
            close(socketFD)
            guard bindError == EPERM || bindError == EACCES else { throw POSIXError(POSIXErrorCode(rawValue: bindError) ?? .EIO) }
            print("STEADY_HOTFIX_TRANSPORT loopback=denied errno=\(bindError) using=consuming-SSE-stream")
            let stream = await broadcaster.makeStream()
            _ = try await engine.sessionsJSON()
            consume = Task { for await _ in stream { if Task.isCancelled { break } } }
        }
        let connected = await broadcaster.clientCount
        XCTAssertEqual(connected, 1)
        // Recovery's first durable state write creates directories and triggers metadata
        // reconciliation. Warm that path before timing steady state, including parent
        // activity propagation, so the map does not cold-fit 80 nodes in the CPU window.
        await recovery.tick(sessions: engine.publishedSnapshot().sessions, launched: [])
        // Drain any startup refresh that began before the hook fixture was complete.
        await engine.refreshAndWait()
        await engine.indexFilesChanged([home.appendingPathComponent(".claude/pulsar/recovery.json").path])
        await engine.refreshAndWait()
        let initial = await engine.publishedSnapshot()
        XCTAssertEqual(LiveMapGraph.rows(flow: .init(), live: initial, missions: .init()).count, liveCount + agentCount)
        XCTAssertEqual(initial.sessions.filter { $0.parentId == nil }.count, diskCount)
        XCTAssertGreaterThanOrEqual(initial.live.count, liveCount + agentCount)
        XCTAssertTrue(initial.sessions.contains { $0.recoveryEvidence?.loop != nil })
        LiveSessionStore.shared.installUISnapshot(initial)
        let inboxAsks: [InboxAsk] = manyWriters ? (0..<12).map { index in
            InboxAsk(id: "fixture-ask-\(index)", version: 1, mission: "Sample task \(index)",
                question: "Review sample step \(index)", kind: .reply, options: [],
                target: .init(session_local_id: "local_" + ids[index], cli_session_id: ids[index]),
                waiting_on: "user", state: .open, updatedAt: formatter.string(from: now))
        } : []
        AnswerInbox.shared.installUISnapshot(.init(ownerName: "User", asks: inboxAsks))
        let defaults = UISnapshotMode.defaults
        defaults.set(true, forKey: StallRecovery.setting)
        defaults.set(true, forKey: "onboarding.complete")
        let modules = ModuleLayoutStore.shared
        modules.apply(.default); modules.reveal(.systemHealth)
        let store = AgentMapStore(clearedURL: home.appendingPathComponent("cleared.json"), markDoneURL: home.appendingPathComponent("done.json"))
        let vm = DashboardViewModel(); vm.connectionStatus = .connected
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1440, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.simulatedOcclusion = .visible
        let host = NSHostingView.frameSized(rootView: CommandCentreView(store: store, slack: SlackWebModel(), setup: SetupModel(), viewModel: vm)
            .defaultAppStorage(defaults).environment(vm))
        window.contentView = host; window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close(); vm.disconnect() }
        // Snapshot mode disables automatic singleton loops; explicitly run the real health
        // sampler here so the measured window includes its read and render cost.
        let profileHealth = env["PULSAR_PERF_LOG"] == "1"
        let health = SystemHealthSampler(read: {
            guard profileHealth else { return SystemHealthReader.read() }
            var before = rusage(); getrusage(RUSAGE_SELF, &before)
            let start = ProcessInfo.processInfo.systemUptime
            let result = SystemHealthReader.read()
            var after = rusage(); getrusage(RUSAGE_SELF, &after)
            let used = Double(after.ru_utime.tv_sec + after.ru_stime.tv_sec - before.ru_utime.tv_sec - before.ru_stime.tv_sec)
                + Double(after.ru_utime.tv_usec + after.ru_stime.tv_usec - before.ru_utime.tv_usec - before.ru_stime.tv_usec) / 1_000_000
            print(String(format: "STEADY_HEALTH_READ process_cpu_ms=%.3f wall_ms=%.3f processes=%d", used * 1000,
                         (ProcessInfo.processInfo.systemUptime - start) * 1000, result.processes.count))
            return result
        })
        await health.configure(.visible) { SystemHealthModel.shared.snapshot = $0 }
        let source = MissionBoard(missions: manyWriters ? (0..<12).map { index in
            let ask = MissionAsk(id: "fixture-mission-\(index)", title: "Sample task \(index)",
                createdAt: now, updatedAt: now, status: "Active", sessions: ["local_" + ids[index]])
            return Mission(id: ask.id, title: ask.title, history: [ask], column: .active)
        } : [])
        let updates = await engine.updates()
        let deliver = Task {
            for await value in updates {
                LiveSessionStore.shared.installUISnapshot(value)
                if manyWriters {
                    store.applyMissionSource(source, live: value)
                    _ = await reader.desktopRecords(trustEvents: true)
                    _ = await reader.read(live: value)
                }
            }
        }
        defer { deliver.cancel() }
        try await SafeSleep.sleep(.seconds(3))
        // Offscreen windows do not receive normal display servicing. Drain the
        // native layout/SwiftUI transaction and routing work before starting CPU.
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await SafeSleep.sleep(.milliseconds(100))
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let workspace = try XCTUnwrap(descendants(host).compactMap { $0 as? ModuleWorkspaceView }.first)
        let healthModule = try XCTUnwrap(workspace.modules[.systemHealth])
        XCTAssertFalse(healthModule.isHidden)
        XCTAssertGreaterThan(healthModule.content.bounds.height, 90)
        func processCPU() -> Double {
            var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let captureStacks = env["PULSAR_PERF_STACKS"] == "1"
        let watchdog = MainThreadWatchdog(home: home)
        if captureStacks { watchdog.start() }
        defer { if captureStacks { watchdog.stop() } }
        let stacks = Task.detached { () -> [[String]] in
            guard captureStacks else { return [] }
            var result: [[String]] = []
            for _ in 0..<1000 {
                if Task.isCancelled { break }
                if let stack = watchdog.cheapSelfSample() { result.append(stack) }
                try? await SafeSleep.sleep(.milliseconds(10))
            }
            return result
        }
        defer { stacks.cancel() }
        // Real agent sessions are separate processes. Exclude fixture JSON/file
        // writes from Pulsar's rusage/main-thread counters by using an isolated writer.
        let writerStart = home.appendingPathComponent("writers.start")
        let writerStop = home.appendingPathComponent("writers.stop")
        let writerReady = home.appendingPathComponent("writers.ready")
        var writerProcess: Process?
        let writerFiles = Array(ids.prefix(12)).map { projects.appendingPathComponent($0 + ".jsonl") }
        func writerBytes() throws -> UInt64 {
            try writerFiles.reduce(0) { total, file in
                total + ((try FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)!.uint64Value
            }
        }
        let initialWriterBytes = manyWriters ? try writerBytes() : 0
        if manyWriters {
            let script = home.appendingPathComponent("concurrent-writers.py")
            let code = #"""
import datetime, json, pathlib, sys, time
projects, start, stop, ready = map(pathlib.Path, sys.argv[1:])
files = sorted(projects.glob('*.jsonl'))[:12]
ready.touch()
while not start.exists() and not stop.exists():
    time.sleep(.01)
tick, deadline = 0, time.monotonic()
while not stop.exists():
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    for file in files:
        event = {'type': 'assistant', 'timestamp': stamp, 'message': {'role': 'assistant', 'content': [
            {'type': 'tool_use', 'id': 'steady-%d' % tick, 'name': 'Read', 'input': {'file_path': 'Sources/Step%d.swift' % tick}}]}}
        with file.open('ab', buffering=0) as output:
            output.write(json.dumps(event, separators=(',', ':')).encode())
            output.write(b'\n')
    tick += 1
    deadline += .2
    time.sleep(max(0, deadline - time.monotonic()))
"""#
            try code.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, projects.path, writerStart.path, writerStop.path, writerReady.path]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.standardError
            try process.run(); writerProcess = process
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: writerReady.path), process.isRunning, Date() < deadline {
                try await SafeSleep.sleep(.milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: writerReady.path), "Concurrent writer did not start")
        }
        defer {
            if let process = writerProcess, process.isRunning { process.terminate() }
        }
        let initialFiles = await engine.transcriptFilesProcessed
        let initialBytes = await engine.bytesRead
        let initialRefreshes = await engine.refreshCount
        let initialPublishes = await engine.publishCount
        let initialTimingCount = await engine.refreshTimings.count
        var appendedBytes: UInt64 = 0
        print("STEADY_HOTFIX_MEASURE begin")
        let start = ProcessInfo.processInfo.systemUptime, totalStart = processCPU(), mainStart = try mainThreadCPU()
        if manyWriters { try Data().write(to: writerStart) }
        let duration = env["PULSAR_PERF_TEST"] == "1" ? (idle ? 65.0 : 30.0) : 6.0
        var tick = 0
        let profileStages = env["PULSAR_PERF_LOG"] == "1"
        var stageCPU = processCPU(), stageMain = try mainThreadCPU()
        var stageCosts: [String: (process: Double, main: Double)] = [:]
        func mark(_ name: String) throws {
            guard profileStages else { return }
            let nextCPU = processCPU(), nextMain = try mainThreadCPU()
            let old = stageCosts[name] ?? (0, 0)
            stageCosts[name] = (old.process + nextCPU - stageCPU, old.main + nextMain - stageMain)
            stageCPU = nextCPU; stageMain = nextMain
        }
        while ProcessInfo.processInfo.systemUptime - start < duration {
            try mark("events")
            if !idle && !manyWriters && tick % 10 == 0 {
                for writer in 0..<1 {
                    // File appends exercise the same event index with recovery evidence retained.
                    let url = projects.appendingPathComponent(ids[writer] + ".jsonl")
                    let event: [String: Any] = ["type": "assistant", "timestamp": formatter.string(from: Date()),
                        "message": ["role": "assistant", "content": [["type": "tool_use", "id": "steady-\(tick)",
                            "name": "Read", "input": ["file_path": "Sources/Step\(tick).swift"]]]]]
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.seekToEnd()
                    let data = try JSONSerialization.data(withJSONObject: event)
                    try handle.write(contentsOf: data); try handle.write(contentsOf: Data([10])); try handle.close()
                    appendedBytes += UInt64(data.count + 1)
                }
            }
            try mark("append")
            // Concurrent writers are driven exclusively by filesystem notifications.
            if !idle && !manyWriters && tick % 5 == 0 { await engine.refreshAndWait() }
            try mark("refresh")
            if tick % 100 == 0 { await recovery.tick(sessions: engine.publishedSnapshot().sessions, launched: []) }
            try mark("recovery")
            if tick % 10 == 0 {
                if let session, let base { _ = try await session.data(from: base.appendingPathComponent("/sessions")) }
                else { _ = try await engine.sessionsJSON() }
            }
            try mark("HTTP")
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try mark("layout")
            tick += 1
            try await SafeSleep.sleep(.milliseconds(100))
        }
        try mark("events")
        let wall = ProcessInfo.processInfo.systemUptime - start
        let total = (processCPU() - totalStart) / wall * 100, main = (try mainThreadCPU() - mainStart) / wall * 100
        if let process = writerProcess {
            try Data().write(to: writerStop)
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning, Date() < deadline { try await SafeSleep.sleep(.milliseconds(20)) }
            XCTAssertFalse(process.isRunning, "Concurrent writer did not stop")
            if !process.isRunning { XCTAssertEqual(process.terminationStatus, 0) }
            appendedBytes = try writerBytes() - initialWriterBytes
        }
        if captureStacks {
            for (index, frames) in (await stacks.value).enumerated() {
                print("STEADY_STACK \(index)\n" + frames.joined(separator: "\n"))
            }
        }
        for key in stageCosts.keys.sorted() {
            let cost = stageCosts[key]!
            print(String(format: "STEADY_HOTFIX_STAGE stage=%@ process_cpu_pct=%.3f main_cpu_pct=%.3f", key, cost.process / wall * 100, cost.main / wall * 100))
        }
        let finalSnapshot = await engine.publishedSnapshot()
        XCTAssertEqual(LiveMapGraph.rows(flow: .init(), live: finalSnapshot, missions: .init()).count, liveCount + agentCount,
            "Steady-state fixture membership must not end a turn during measurement")
        let processed = await engine.transcriptFilesProcessed - initialFiles
        let healthSamples = await health.current().sampleCount
        XCTAssertGreaterThan(healthSamples, 2)
        // Append/close events can arrive separately, including a refresh between them.
        // Allow bounded duplicate notifications for the changed file, never a disk sweep.
        XCTAssertLessThan(processed, manyWriters ? (tick / 2 + 1) * 12 * 3 : (tick / 10 + 1) * 3, "Recovery must not stat unchanged transcripts each tick")
        let refreshes = await engine.refreshCount - initialRefreshes
        if idle {
            XCTAssertEqual(refreshes, 0, "No inputs changed: no idle refresh")
            let publishes = await engine.publishCount - initialPublishes
            let bytes = await engine.bytesRead - initialBytes
            XCTAssertEqual(publishes, 0, "No inputs or deadlines changed: no idle publication")
            XCTAssertEqual(bytes, 0)
            print("IDLE_HOTFIX_COUNTERS refreshes=\(refreshes) publishes=\(publishes) bytes_read=\(bytes)")
        }
        let refreshTimes = Array(await engine.refreshTimings.dropFirst(initialTimingCount)).sorted()
        if !refreshTimes.isEmpty {
            print(String(format: "STEADY_HOTFIX_REFRESH mean_ms=%.3f p95_ms=%.3f", refreshTimes.reduce(0, +) / Double(refreshTimes.count), refreshTimes[min(refreshTimes.count - 1, refreshTimes.count * 95 / 100)]))
        }
        if manyWriters {
            if env["PULSAR_PERF_BASELINE"] != "1" { XCTAssertLessThanOrEqual(refreshes, Int(ceil(wall)) + 1) }
            // Drain the final coalesced write outside the CPU window, then prove
            // the cursor consumed every appended byte and no historical prefix.
            try await SafeSleep.sleep(.milliseconds(1200))
            let bytes = await engine.bytesRead - initialBytes
            XCTAssertEqual(bytes, appendedBytes)
            print("STEADY_HOTFIX_APPEND bytes_appended=\(appendedBytes) bytes_read=\(bytes) refreshes=\(refreshes)")
        }
        print("STEADY_HOTFIX_COUNTERS transcript_files_processed=\(processed) health_samples=\(healthSamples)")
        print("STEADY_HOTFIX_FIXTURE case=\(idle ? "idle" : (manyWriters ? "many-concurrent-writers" : "single-writer")) disk=\(diskCount) live=\(liveCount) agents=\(agentCount) writers=\(idle ? 0 : (manyWriters ? 12 : 1)) writer_process=\(manyWriters ? "external" : "in-process") append_ms=\(manyWriters ? 200 : 1000)")
        print(String(format: "STEADY_HOTFIX_PERF recovery=on health=visible sse=%@ wall_s=%.3f process_cpu_pct=%.3f main_cpu_pct=%.3f", base == nil ? "in-process" : "HTTP-connected", wall, total, main))
        if env["PULSAR_PERF_BASELINE"] != "1" {
            // The extended release run is the CPU acceptance gate; the short suite
            // also runs unoptimized builds and catches saturation/layout storms.
            let extended = env["PULSAR_PERF_TEST"] == "1"
            XCTAssertLessThan(total, extended ? (idle ? 1 : 5) : 25)
            XCTAssertLessThan(main, extended ? 2 : 15)
        }
        await health.configure(.stopped) { _ in }
        await engine.stop()
    }

    /// Synthetic AppKit header events exercise the shipping tracking path. Work per frame
    /// includes native/SwiftUI layout and drawing; no capture/encoding IO is timed.
    private func scriptedDrag(in window: OffscreenTestWindow, root: NSView, extended: Bool) async throws {
        func workspace(in view: NSView) -> ModuleWorkspaceView? {
            if let workspace = view as? ModuleWorkspaceView { return workspace }
            return view.subviews.lazy.compactMap { workspace(in: $0) }.first
        }
        let view = try XCTUnwrap(workspace(in: root))
        let modules = view.store
        modules.apply(.default); modules.reveal(.cast)
        root.layoutSubtreeIfNeeded()
        let originalHosts = view.modules.mapValues(ObjectIdentifier.init)
        let frame = try XCTUnwrap(view.modules[.missions]?.frame)
        let header = try XCTUnwrap(view.modules[.missions]?.header)
        let start = CGPoint(x: frame.midX, y: frame.minY + 16)
        let destination = CGPoint(x: view.columnFrames[2].midX, y: 90)
        var costs: [Double] = []
        let cpu = try mainThreadCPU(), clock = ProcessInfo.processInfo.systemUptime
        try header.mouseDown(with: dragEvent(.leftMouseDown, point: start, in: view))
        let frames = extended ? 180 : 30
        for index in 0..<frames {
            let began = ProcessInfo.processInfo.systemUptime
            let fraction = min(1, Double(index + 1) / Double(frames - 5))
            let point = CGPoint(x: start.x + (destination.x - start.x) * fraction,
                                y: start.y + (destination.y - start.y) * fraction)
            try header.mouseDragged(with: dragEvent(.leftMouseDragged, point: point, in: view))
            view.flushPointerMove()
            root.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            costs.append(ProcessInfo.processInfo.systemUptime - began)
            let remaining = max(0.001, clock + Double(index + 1) / 60 - ProcessInfo.processInfo.systemUptime)
            try await SafeSleep.sleep(.nanoseconds(Int64(remaining * 1_000_000_000)))
        }
        try header.mouseUp(with: dragEvent(.leftMouseUp, point: destination, in: view))
        let elapsed = ProcessInfo.processInfo.systemUptime - clock
        let percent = 100 * (try mainThreadCPU() - cpu) / elapsed
        let p95 = costs.sorted()[Int(Double(costs.count - 1) * 0.95)] * 1000
        print(String(format: "PULSAR_PERF phase=drag frames=%d frame_work_p95_ms=%.3f main_cpu_pct=%.3f wall_s=%.3f", frames, p95, percent, elapsed))
        XCTAssertLessThan(p95, 16.7)
        XCTAssertNil(modules.moving)
        XCTAssertFalse(view.trackingDisplayRefresh)
        XCTAssertEqual(view.modules.mapValues(ObjectIdentifier.init), originalHosts)
        // Do not service layout or poll after drop: a leaked timer/display link must show
        // up here. Use the same 1% extended CPU ceiling as occluded/closed phases.
        let idleCPU = try mainThreadCPU(), idleClock = ProcessInfo.processInfo.systemUptime
        let idleDuration = extended ? 10.0 : 0.5
        try await SafeSleep.sleep(.milliseconds(Int64(idleDuration * 1000)))
        let idleWall = ProcessInfo.processInfo.systemUptime - idleClock
        let idlePercent = 100 * (try mainThreadCPU() - idleCPU) / idleWall
        print(String(format: "PULSAR_PERF phase=after_drop wall_s=%.3f main_cpu_pct=%.3f", idleWall, idlePercent))
        XCTAssertLessThan(idlePercent, extended ? 1 : 15)
        if let path = ProcessInfo.processInfo.environment["PULSAR_DRAG_PROOF"] {
            try await captureDrag(in: window, root: root, workspace: view, directory: URL(fileURLWithPath: path))
        }
        modules.apply(.default); modules.reveal(.cast)
    }

    private func captureDrag(in window: OffscreenTestWindow, root: NSView, workspace view: ModuleWorkspaceView, directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            root.appearance = window.appearance
            view.store.apply(.default); view.store.reveal(.cast)
            root.layoutSubtreeIfNeeded()
            try await SafeSleep.sleep(.milliseconds(300))
            func capture(_ name: String) throws {
                XCTAssertFalse(window.isOnAnyScreen)
                XCTAssertEqual(window.frame.origin, OffscreenTestWindow.origin)
                root.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1440, pixelsHigh: 900, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = root.bounds.size
                root.cacheDisplay(in: root.bounds, to: rep)
                // Render the presentation tree, including native layer springs and the
                // lifted shadow. cacheDisplay alone captures only final model frames.
                let layer = try XCTUnwrap(root.layer?.presentation() ?? root.layer)
                let cg = try XCTUnwrap(CGContext(data: nil, width: 1440, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                cg.translateBy(x: 0, y: 900)
                cg.scaleBy(x: 1440 / root.bounds.width, y: -900 / root.bounds.height)
                layer.render(in: cg)
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(cg.makeImage()))
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
            }
            try capture("before-1440-" + theme)
            let framesDirectory = directory.appendingPathComponent("frames-" + theme)
            try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
            let module = try XCTUnwrap(view.modules[.missions])
            let start = CGPoint(x: module.frame.midX, y: module.frame.minY + 16)
            let destination = CGPoint(x: view.columnFrames[2].midX, y: 90)
            try module.header.mouseDown(with: dragEvent(.leftMouseDown, point: start, in: view))
            for index in 0..<60 {
                let fraction = min(1, Double(index) / 45)
                let point = CGPoint(x: start.x + (destination.x - start.x) * fraction,
                                    y: start.y + (destination.y - start.y) * fraction)
                try module.header.mouseDragged(with: dragEvent(.leftMouseDragged, point: point, in: view))
                view.flushPointerMove()
                if index == 45 { try capture("mid-drag-1440-" + theme) }
                try capture(String(format: "frames-%@/frame-%03d", theme, index))
                try await SafeSleep.sleep(.milliseconds(16))
            }
            try module.header.mouseUp(with: dragEvent(.leftMouseUp, point: destination, in: view))
            for index in 60..<90 {
                try capture(String(format: "frames-%@/frame-%03d", theme, index))
                try await SafeSleep.sleep(.milliseconds(16))
            }
            try capture("after-1440-" + theme)
        }
    }

    private func mainThreadCPU() throws -> Double {
        XCTAssertTrue(Thread.isMainThread)
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
    }
}

/// Count actual NSHostingView.layout calls (root AND retained module hosts), not body
/// evaluations or a synthetic GeometryReader. All runtime changes are test-process-local.
@MainActor
private final class HostingLayoutCounter {
    private(set) var count = 0
    private(set) var counts: [String: Int] = [:]
    private var originals: [(Method, IMP, IMP)] = []
    init(root: NSView) {
        var methods = Set<UInt>()
        var labels: [ObjectIdentifier: String] = [ObjectIdentifier(root): "root"]
        func labelModules(_ view: NSView) {
            if let workspace = view as? ModuleWorkspaceView {
                for (id, module) in workspace.modules { labels[ObjectIdentifier(module.content)] = id.rawValue }
            }
            view.subviews.forEach(labelModules)
        }
        labelModules(root)
        func visit(_ view: NSView) {
            // Count the SwiftUI render entry, excluding deferred native layout attempts.
            var hostClass: AnyClass? = type(of: view)
            while let current = hostClass, !String(describing: current).hasPrefix("NSHostingView") {
                hostClass = class_getSuperclass(current)
            }
            if let hostClass,
               let method = class_getInstanceMethod(hostClass, #selector(NSView.layout)),
               methods.insert(UInt(bitPattern: method)).inserted {
                let original = method_getImplementation(method)
                let block: @convention(block) (NSView) -> Void = { [weak self] view in
                    MainActor.assumeIsolated {
                        self?.count += 1
                        self?.counts[labels[ObjectIdentifier(view)] ?? "nested", default: 0] += 1
                    }
                    typealias Layout = @convention(c) (NSView, Selector) -> Void
                    unsafeBitCast(original, to: Layout.self)(view, #selector(NSView.layout))
                }
                let replacement = imp_implementationWithBlock(block)
                method_setImplementation(method, replacement)
                originals.append((method, original, replacement))
            }
            view.subviews.forEach(visit)
        }
        visit(root)
    }
    func restore() {
        for (method, original, replacement) in originals.reversed() {
            method_setImplementation(method, original); imp_removeBlock(replacement)
        }
        originals = []
    }
}
