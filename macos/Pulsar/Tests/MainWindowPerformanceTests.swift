import AppKit
import Darwin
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
            let deadline = Date().addingTimeInterval(env["PULSAR_PERF_TEST"] == "1" ? 100 : 40)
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
        let root = UISnapshotMode.isolatedHome
        let records = root.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/fixture")
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        let now = Date()
        var processes: [SessionProcess] = []
        for index in 0..<830 {
            let id = "local_scale-\(index)"
            let record: [String: Any] = ["sessionId": id, "cliSessionId": "scale-\(index)", "title": "Sample task \(index)", "lastActivityAt": now.timeIntervalSince1970 * 1000]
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
