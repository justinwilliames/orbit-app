import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class SystemHealthTests: XCTestCase {
    private func process(_ pid: Int = 42, parent: Int = 1, name: String = "claude", cpu: UInt64 = 0, footprint: UInt64 = 100_000_000, identity: String = "start") -> ProcessReading {
        ProcessReading(pid: pid, parent: parent, name: name, identity: identity, cpuNanoseconds: cpu, footprint: footprint)
    }
    private func reading(time: Double, processes: [ProcessReading], ticks: [UInt64] = [10, 10, 80, 0]) -> HealthRawReading {
        HealthRawReading(time: time, processes: processes, hostTicks: ticks, memoryUsed: 8_000_000_000, pressure: 1, swapUsed: 1234,
            gpu: 12, thermal: "Nominal", diskFree: 100_000_000_000, battery: 80, power: "AC Power")
    }
    func testCPUDeltasAndFootprint() {
        XCTAssertEqual(HealthMath.cpu(previous: 1_000_000_000, current: 1_400_000_000, elapsed: 2)!, 20, accuracy: 0.001)
        XCTAssertNil(HealthMath.cpu(previous: 9, current: 2, elapsed: 2))
        XCTAssertNil(HealthMath.cpu(previous: 0, current: 1, elapsed: 0))
        XCTAssertNil(HealthMath.cpu(previous: nil, current: 1, elapsed: 2))
        XCTAssertEqual(HealthMath.hostCPU(previous: [10, 10, 80, 0], current: [20, 20, 160, 0])!, 20, accuracy: 0.001)
        var math = HealthMath()
        let first = math.ingest(reading(time: 0, processes: [process()]), pulsarPID: 42)
        XCTAssertNil(first.pulsarCPU)
        XCTAssertEqual(first.pulsarFootprint, 100_000_000)
        let second = math.ingest(reading(time: 2, processes: [process(cpu: 40_000_000, footprint: 200_000_000)]), pulsarPID: 42)
        XCTAssertEqual(second.pulsarCPU!, 2, accuracy: 0.001)
        XCTAssertEqual(second.pulsarFootprint, 200_000_000)
        XCTAssertEqual(second.history["footprint"]?.points(now: 2).last?.value, 200_000_000)
        XCTAssertEqual(second.history["memoryUsed"]?.points(now: 2).last?.value, 8_000_000_000)
        let reused = math.ingest(reading(time: 4, processes: [process(cpu: 80_000_000, identity: "new")]), pulsarPID: 42)
        XCTAssertNil(reused.pulsarCPU)
    }
    func testSwapGPUAndThermalParsing() {
        var swap = xsw_usage(); swap.xsu_used = 3_456_789
        let data = withUnsafeBytes(of: &swap) { Data($0) }
        XCTAssertEqual(SystemHealthReader.swap(data), 3_456_789)
        XCTAssertNil(SystemHealthReader.swap(Data([1, 2])))
        XCTAssertEqual(SystemHealthReader.gpu(["Device Utilization %": 37]), 37)
        XCTAssertNil(SystemHealthReader.gpu([:]))
        XCTAssertNil(SystemHealthReader.gpu(["Device Utilization %": -1]))
        XCTAssertNil(SystemHealthReader.gpu(["Device Utilization %": 101]))
        XCTAssertNil(SystemHealthReader.gpu(["Device Utilization %": Double.nan]))
        XCTAssertEqual([ProcessInfo.ThermalState.nominal, .fair, .serious, .critical].map(SystemHealthReader.thermal), ["Nominal", "Fair", "Serious", "Critical"])
    }
    func testAncestryReusesLiveOwnersAndHandlesOrphansCyclesAndCodex() {
        let rows = [process(10), process(11, parent: 10, name: "sh"), process(12, parent: 11, name: "swift-frontend"), process(20, name: "codex"), process(21, parent: 20), process(30, parent: 31), process(31, parent: 30)]
        let table = Dictionary(uniqueKeysWithValues: rows.map { ($0.pid, $0) })
        XCTAssertEqual(HealthMath.session(pid: 12, table: table, owners: [10: "session-a"]), "session-a")
        XCTAssertEqual(HealthMath.session(pid: 21, table: table, owners: [20: "session-b"]), "session-b")
        XCTAssertNil(HealthMath.session(pid: 30, table: table, owners: [:]))
        XCTAssertNil(HealthMath.session(pid: 99, table: table, owners: [10: "session-a"]))
    }
    func testRunawayRequiresFiveMinutesResetsAndFlagsFootprintImmediately() {
        var math = HealthMath(), result = HealthSnapshot()
        for second in stride(from: 0, through: 300, by: 2) {
            result = math.ingest(reading(time: Double(second), processes: [process(cpu: UInt64(second) * 1_000_000_000)]), pulsarPID: 99)
        }
        XCTAssertFalse(result.processes[0].runaway) // First CPU delta at 2s; 298s accumulated.
        result = math.ingest(reading(time: 302, processes: [process(cpu: 302_000_000_000)]), pulsarPID: 99)
        XCTAssertTrue(result.processes[0].runaway)
        result = math.ingest(reading(time: 304, processes: [process(cpu: 302_000_000_000)]), pulsarPID: 99)
        XCTAssertFalse(result.processes[0].runaway)
        result = math.ingest(reading(time: 306, processes: [process(cpu: 302_000_000_000, footprint: 2_000_000_001)]), pulsarPID: 99)
        XCTAssertTrue(result.processes[0].runaway)
    }
    func testBudgetAlertsAfterSixtySecondsAndClearsOnRecoveryOrGap() {
        var math = HealthMath(), result = HealthSnapshot()
        for second in stride(from: 0, through: 60, by: 2) {
            result = math.ingest(reading(time: Double(second), processes: [process(cpu: UInt64(second) * 100_000_000, footprint: 500_000_000)]), pulsarPID: 42)
        }
        XCTAssertEqual(result.alerts.count, 1) // Memory known at t=0; CPU starts at t=2.
        result = math.ingest(reading(time: 62, processes: [process(cpu: 6_200_000_000, footprint: 500_000_000)]), pulsarPID: 42)
        XCTAssertEqual(result.alerts.count, 2)
        XCTAssertTrue(result.alerts.contains("Pulsar is using 10.0% CPU"))
        result = math.ingest(reading(time: 64, processes: [process(cpu: 6_200_000_000)]), pulsarPID: 42)
        XCTAssertTrue(result.alerts.isEmpty)
        result = math.ingest(reading(time: 1000, processes: [process(cpu: 100_000_000_000, footprint: 500_000_000)]), pulsarPID: 42)
        XCTAssertTrue(result.alerts.isEmpty)
    }
    func testRingsAreBoundedAndTimeWindowIsTenMinutes() {
        var ring = HealthRing()
        for index in 0..<1000 { ring.append(.init(time: Double(index * 2), value: Double(index))) }
        XCTAssertEqual(ring.points(now: 1998).count, 300)
        XCTAssertEqual(ring.points(now: 1998).first?.value, 700)
        XCTAssertTrue(ring.points(now: 3000).isEmpty)
    }
    private final class SignalSpy: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func signal(_ pid: Int32) -> Bool { lock.lock(); defer { lock.unlock() }; value += 1; return true }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
    func testStopRequiresNamedConfirmationAndRevalidatesIdentity() async {
        let spy = SignalSpy(), candidate = process(42_424, name: "claude")
        let sampler = SystemHealthSampler(lookup: { _ in candidate }, signal: { spy.signal($0) })
        let row = HealthProcess(reading: candidate, cpu: 99, session: nil, runaway: true)
        XCTAssertEqual(row.confirmation, "Stop claude (PID 42424)?")
        let unconfirmed = await sampler.stop(row, confirmed: false)
        XCTAssertFalse(unconfirmed); XCTAssertEqual(spy.count, 0)
        let confirmed = await sampler.stop(row, confirmed: true)
        XCTAssertTrue(confirmed); XCTAssertEqual(spy.count, 1)
        let reusedSampler = SystemHealthSampler(lookup: { _ in nil }, signal: { spy.signal($0) })
        let reused = await reusedSampler.stop(row, confirmed: true)
        XCTAssertFalse(reused); XCTAssertEqual(spy.count, 1)
        let source = try? String(contentsOf: sourceRoot.appendingPathComponent("SystemHealth/SystemHealthView.swift"), encoding: .utf8)
        XCTAssertTrue(source?.contains(".alert(pendingStop?.confirmation") == true)
        XCTAssertTrue(source?.contains("pendingStop = process") == true)
    }
    private var sourceRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources") }
    func testSlowEnvironmentMetadataCadenceAndClockReset() {
        let cache = HealthEnvironmentCache(interval: 30)
        var loads = 0
        func load() -> HealthEnvironmentReading {
            loads += 1
            return HealthEnvironmentReading(diskFree: Int64(loads), battery: 50, power: "Battery")
        }
        XCTAssertEqual(cache.read(now: 10, load: load).diskFree, 1)
        XCTAssertEqual(cache.read(now: 39, load: load).diskFree, 1)
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(cache.read(now: 40, load: load).diskFree, 2)
        XCTAssertEqual(cache.read(now: 1, load: load).diskFree, 3)
    }
    func testHealthFastProcessReadingPreservesIdentityAndAncestry() throws {
        let pid = Int32(ProcessInfo.processInfo.processIdentifier)
        guard let full = ProcessTable.read(pid: pid), let fast = ProcessTable.read(pid: pid, agentUsageOnly: true) else {
            throw XCTSkip("Process metadata is unavailable under the host permissions")
        }
        XCTAssertEqual(fast.pid, full.pid)
        XCTAssertEqual(fast.parent, full.parent)
        XCTAssertEqual(fast.identity, full.identity)
        XCTAssertEqual(fast.name, full.name)
    }
    func testFilteredHealthTableRetainsOwnUsageAndAgentAncestorChains() throws {
        let rows = try XCTUnwrap(ProcessTable.read(agentUsageOnly: true))
        let own = try XCTUnwrap(rows.first { $0.pid == Int(getpid()) })
        XCTAssertNotNil(own.cpuNanoseconds)
        XCTAssertNotNil(own.footprint)
        let table = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var required = Set(rows.filter { $0.isAgent || $0.pid == own.pid }.map(\.pid))
        for pid in Array(required) {
            var parent = table[pid]?.parent, visited = Set<Int>()
            while let id = parent, visited.insert(id).inserted, let row = table[id] {
                required.insert(id); parent = row.parent
            }
        }
        XCTAssertEqual(Set(rows.map(\.pid)), required, "Unrelated processes need no health metadata or usage")
        for row in rows where !row.isAgent && row.pid != own.pid {
            XCTAssertNil(row.cpuNanoseconds)
            XCTAssertNil(row.footprint)
        }
    }
    func testSharedNameInventoryDoesNotCacheUsage() throws {
        let first = try XCTUnwrap(ProcessTable.read(agentUsageOnly: true)?.first { $0.pid == Int(getpid()) })
        let bytes = Data(repeating: 1, count: 262_144)
        XCTAssertEqual(bytes.reduce(0) { $0 + Int($1) }, bytes.count)
        let second = try XCTUnwrap(ProcessTable.read(agentUsageOnly: true)?.first { $0.pid == Int(getpid()) })
        XCTAssertEqual(second.identity, first.identity)
        XCTAssertGreaterThan(try XCTUnwrap(second.cpuNanoseconds), try XCTUnwrap(first.cpuNanoseconds),
            "Sharing executable-name selection must still read fresh CPU counters")
    }
    func testNoSubprocessesOrResidentSizeInHealthOrDiscovery() throws {
        let files = try FileManager.default.contentsOfDirectory(at: sourceRoot.appendingPathComponent("SystemHealth"), includingPropertiesForKeys: nil) + [sourceRoot.appendingPathComponent("Sessions/SessionProcessDiscovery.swift")]
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(source.range(of: #"\bProcess\s*\(|/bin/ps|/usr/bin/top|CodexProbe\.output|ri_resident_size"#, options: .regularExpression), file.lastPathComponent)
        }
    }
    func testUsageCacheIsPerAccountAndExpiresWithoutReadingAuth() {
        let cache = HealthUsageCache(), date = Date(timeIntervalSince1970: 1000)
        cache.record(ClaudeCLIStatus(loggedIn: true, subscription: "Sample plan", usage: "Available", verifiedAt: date, account: ClaudeAccount("work")!))
        XCTAssertTrue(cache.lines(accounts: ["default", "work"], now: date).contains("Claude · default · unknown"))
        XCTAssertTrue(cache.lines(accounts: ["work"], now: date)[0].contains("Sample plan"))
        XCTAssertEqual(cache.lines(accounts: ["work"], now: date.addingTimeInterval(300)), ["Claude · work · unknown", "Codex · unknown"])
    }
    func testHiddenHealthSamplerDoesNoReadsAndResumesWhenVisible() async throws {
        let sampler = SystemHealthSampler()
        await sampler.configure(.hidden) { _ in }
        try await SafeSleep.sleep(.milliseconds(1100))
        let hidden = await sampler.current()
        XCTAssertEqual(hidden.sampleCount, 0)
        await sampler.configure(.visible) { _ in }
        try await SafeSleep.sleep(.milliseconds(100))
        await sampler.configure(.hidden) { _ in }
        let visible = await sampler.current()
        XCTAssertGreaterThan(visible.sampleCount, 0)
        try await SafeSleep.sleep(.milliseconds(2100))
        let stopped = await sampler.current()
        XCTAssertEqual(stopped.sampleCount, visible.sampleCount)
    }
    func testVisibleSamplerOwnCPUUnderOnePercentForThirtySeconds() async throws {
        let sampler = SystemHealthSampler()
        let before = try XCTUnwrap(ProcessTable.read(pid: getpid())?.cpuNanoseconds)
        let start = ProcessInfo.processInfo.systemUptime
        await sampler.configure(.visible) { _ in }
        try await SafeSleep.sleep(nanoseconds: 30_100_000_000)
        await sampler.configure(.stopped) { _ in }
        let wall = ProcessInfo.processInfo.systemUptime - start
        let after = try XCTUnwrap(ProcessTable.read(pid: getpid())?.cpuNanoseconds)
        let percentage = Double(after - before) / 1_000_000_000 / wall * 100
        let result = await sampler.current()
        print(String(format: "SYSTEM HEALTH OVERHEAD: %.4f%% process CPU / %.3fs wall; %d real visible-mode samples", percentage, wall, result.sampleCount))
        XCTAssertGreaterThanOrEqual(result.sampleCount, 6)
        XCTAssertEqual(HealthSamplingMode.visible.interval, 5_000_000_000)
        XCTAssertLessThan(percentage, 1)
        let count = result.sampleCount
        try await SafeSleep.sleep(nanoseconds: 2_100_000_000)
        let stopped = await sampler.current()
        XCTAssertEqual(stopped.sampleCount, count)
        XCTAssertNil(HealthSamplingMode.hidden.interval)
        XCTAssertNil(HealthSamplingMode.stopped.interval)
    }
    @MainActor
    func testHealthModuleMigratesAndSupportsAllModuleActions() {
        var old = ModuleLayout.preset(.default)
        old.columns[2].removeAll { $0 == .systemHealth }; old.hidden = [.slack]
        let migrated = old.addingHealthIfNeeded
        XCTAssertTrue(migrated.isValid); XCTAssertTrue(migrated.hidden.contains(.systemHealth)); XCTAssertTrue(migrated.hidden.contains(.slack))
        let name = "PulsarTests.health." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults)
        store.reveal(.systemHealth); store.drop(.systemHealth, at: .insert(column: 0, before: .missions))
        XCTAssertEqual(store.layout.location(.systemHealth)?.column, 0)
        store.expand(.systemHealth); XCTAssertEqual(store.expanded, .systemHealth)
        store.hide(.systemHealth); XCTAssertNil(store.expanded)
        store.restore(.systemHealth); store.savePreset("Health")
        XCTAssertNotNil(store.savedPresets["Health"])
    }

    @MainActor
    func testReviewRevealsHiddenCollapsedHealthWithoutRearrangingAndHighlightsEachSection() async throws {
        _ = NSApplication.shared
        let name = "PulsarTests.health-review." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults), model = SystemHealthModel()
        store.drop(.systemHealth, at: .insert(column: 0, before: .missions))
        store.hide(.systemHealth); store.toggleCollapse(.systemHealth)
        store.hide(.slack); store.resizeRows(.missions, .cast, firstHeight: 500, secondHeight: 100)
        let before = store.layout
        let window = OffscreenTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        let workspace = ModuleWorkspaceView(store: store) { id, _ in
            if id == .systemHealth { return NSHostingView(rootView: SystemHealthView(model: model, fixture: true)) }
            return NSTextField(labelWithString: id.title)
        }
        window.contentView = workspace; window.orderBack(nil); workspace.frame.size = CGSize(width: 1280, height: 900)
        workspace.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil); window.contentView = nil }
        for section in HealthReviewSection.allCases {
            store.hide(.systemHealth)
            if !store.layout.collapsed.contains(.systemHealth) { store.toggleCollapse(.systemHealth) }
            let start = Date()
            model.review("Pulsar \(section.rawValue) needs review", store: store)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.1, "Review must acknowledge synchronously")
            XCTAssertEqual(model.reviewSection, section)
            XCTAssertEqual(store.focused, .systemHealth)
            XCTAssertFalse(model.reviewSheet)
            XCTAssertFalse(store.layout.hidden.contains(.systemHealth))
            XCTAssertFalse(store.layout.collapsed.contains(.systemHealth))
            XCTAssertFalse(try XCTUnwrap(workspace.modules[.systemHealth]).isHidden)
            XCTAssertEqual(store.layout.columns, before.columns)
            XCTAssertEqual(store.layout.widths, before.widths)
            XCTAssertEqual(store.layout.weights, before.weights)
            XCTAssertTrue(store.layout.hidden.contains(.slack))
            XCTAssertFalse(window.isOnAnyScreen)
        }
        try await SafeSleep.sleep(nanoseconds: 2_100_000_000)
        XCTAssertNil(model.reviewSection)
    }

    @MainActor
    func testReviewFallsBackToSheetWhenHealthHasNoUsableWorkspace() {
        let name = "PulsarTests.health-sheet." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults), model = SystemHealthModel()
        model.review("Pulsar footprint", store: store)
        XCTAssertTrue(model.reviewSheet)
        XCTAssertEqual(model.reviewSection, .memory)
    }
}
