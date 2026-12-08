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
        XCTAssertTrue(result.alerts.contains("Orbit is using 10.0% CPU"))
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
        XCTAssertEqual(row.confirmation, "Stop claude?")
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
        let sampler = SystemHealthSampler(usage: { ["Main · no usage seen yet"] })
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
        let sampler = SystemHealthSampler(usage: { ["Main · no usage seen yet"] })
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
    func testHealthModuleMigratesAndSupportsAllModuleActions() throws {
        var old = ModuleLayout.preset(.default)
        old.columns[2].removeAll { $0 == .systemHealth }; old.hidden = [.slack]
        old.narrow?.order.removeAll { $0 == .systemHealth }; old.narrow?.collapsed.remove(.systemHealth)
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(try JSONDecoder().decode(ModuleLayout.self, from: data).isValid)
        let migrated = try XCTUnwrap(ModuleLayoutReader.layout(data))
        XCTAssertTrue(migrated.isValid); XCTAssertTrue(migrated.hidden.contains(.systemHealth)); XCTAssertTrue(migrated.hidden.contains(.slack))
        let name = "PulsarTests.health." + UUID().uuidString
        let defaults = TestDefaults.suite( name)!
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
        let defaults = TestDefaults.suite( name)!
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
        let defaults = TestDefaults.suite( name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ModuleLayoutStore(defaults: defaults), model = SystemHealthModel()
        model.review("Pulsar footprint", store: store)
        XCTAssertTrue(model.reviewSheet)
        XCTAssertEqual(model.reviewSection, .memory)
    }
}

// MARK: - Usage recorder, status-line wrapper and System health usage lines

/// Shared helpers: the shipped payload and a bash runner with a temp HOME.
enum UsageFixture {
    static var payload: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/claude-integration")
    }
    static func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    static let input = Data(#"{"model":{"display_name":"Opus"},"session_id":"fixture-session","workspace":{"current_dir":"/fixture/project"},"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1796620200},"seven_day":{"used_percentage":18.4,"resets_at":"2026-12-10T09:00:00+10:00"}}}"#.utf8)
    @discardableResult
    static func run(_ script: URL, input: Data, home: URL, configDir: String? = nil, arguments: [String] = []) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path] + arguments
        var env = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        if let configDir { env["CLAUDE_CONFIG_DIR"] = configDir }
        process.environment = env
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: out, as: UTF8.self))
    }
    static func usageFile(_ home: URL, _ account: String) -> URL {
        AccountUsage.directory(home: home).appendingPathComponent(account + ".json")
    }
    static func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
    static func text(_ object: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }
}

final class UsageRecorderTests: XCTestCase {
    private var recorder: URL { UsageFixture.payload.appendingPathComponent("scripts/usage-record.sh") }

    func testRecordsOnlyPercentAndResetForEpochAndISOResets() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let before = Int(Date().timeIntervalSince1970)
        let result = try UsageFixture.run(recorder, input: UsageFixture.input, home: home)
        XCTAssertEqual(result.status, 0); XCTAssertEqual(result.output, "")
        let file = UsageFixture.usageFile(home, "default")
        let raw = try String(contentsOf: file, encoding: .utf8)
        print("USAGE-PROOF usage file default.json: " + raw.trimmingCharacters(in: .newlines))
        let record = try UsageFixture.json(file)
        XCTAssertEqual(Set(record.keys), ["account", "five_hour", "seven_day", "seen_at"])
        XCTAssertEqual(record["account"] as? String, "default")
        let five = try XCTUnwrap(record["five_hour"] as? [String: Any]), seven = try XCTUnwrap(record["seven_day"] as? [String: Any])
        XCTAssertEqual(Set(five.keys), ["used_percentage", "resets_at"])
        XCTAssertEqual(five["used_percentage"] as? Double, 42)
        XCTAssertEqual(five["resets_at"] as? Double, 1796620200)
        XCTAssertEqual(seven["used_percentage"] as? Double, 18.4)
        let iso = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T09:00:00+10:00"))
        XCTAssertEqual(seven["resets_at"] as? Double, iso.timeIntervalSince1970)
        XCTAssertGreaterThanOrEqual(record["seen_at"] as? Int ?? 0, before)
        XCTAssertFalse(raw.contains("fixture-session") || raw.contains("Opus") || raw.contains("/fixture"), "Nothing else from the input")
        let decoded = try JSONDecoder().decode(AccountUsageRecord.self, from: Data(contentsOf: file))
        XCTAssertEqual(decoded.fiveHour?.usedPercentage, 42)
        let dirMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: AccountUsage.directory(home: home).path)[.posixPermissions] as? NSNumber)
        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(dirMode.intValue, 0o700); XCTAssertEqual(fileMode.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: AccountUsage.directory(home: home).path), ["default.json"], "No temp file left behind")

        // A file argument works as well as stdin; ISO with fractional seconds and Z.
        let fixture = home.appendingPathComponent("input.json")
        try Data(#"{"rate_limits":{"five_hour":{"used_percentage":"7","resets_at":"2026-12-07T05:10:00.000Z"}}}"#.utf8).write(to: fixture)
        XCTAssertEqual(try UsageFixture.run(recorder, input: Data(), home: home, arguments: [fixture.path]).status, 0)
        let second = try UsageFixture.json(UsageFixture.usageFile(home, "default"))
        XCTAssertEqual((second["five_hour"] as? [String: Any])?["resets_at"] as? Double, 1796620200)
        XCTAssertEqual((second["five_hour"] as? [String: Any])?["used_percentage"] as? Double, 7)
        XCTAssertTrue(second["seven_day"] is NSNull)
    }

    func testMissingRateLimitsWritesNothingAndNeverFails() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        for input in [#"{"model":{"display_name":"Opus"}}"#, "not json", "", #"{"rate_limits":null}"#] {
            let result = try UsageFixture.run(recorder, input: Data(input.utf8), home: home)
            XCTAssertEqual(result.status, 0); XCTAssertEqual(result.output, "")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: AccountUsage.directory(home: home).path))
    }

    func testAccountComesFromPulsarAccountConfigDir() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let accounts = home.appendingPathComponent("Library/Application Support/Pulsar/accounts").path
        try UsageFixture.run(recorder, input: UsageFixture.input, home: home, configDir: accounts + "/work")
        try UsageFixture.run(recorder, input: UsageFixture.input, home: home, configDir: accounts + "/side-2/")
        try UsageFixture.run(recorder, input: UsageFixture.input, home: home, configDir: home.appendingPathComponent("custom-claude").path)
        try UsageFixture.run(recorder, input: UsageFixture.input, home: home, configDir: accounts + "/../escape")
        let names = try FileManager.default.contentsOfDirectory(atPath: AccountUsage.directory(home: home).path).sorted()
        XCTAssertEqual(names, ["default.json", "side-2.json", "work.json"])
        XCTAssertEqual(try UsageFixture.json(UsageFixture.usageFile(home, "work"))["account"] as? String, "work")
    }

    func testOrbitStatusLineRecordsAndShowsOrbitMark() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let result = try UsageFixture.run(UsageFixture.payload.appendingPathComponent("scripts/statusline.sh"), input: UsageFixture.input, home: home)
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("◆ Orbit"), result.output)
        XCTAssertFalse(result.output.contains("Pulsar"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: UsageFixture.usageFile(home, "default").path))
    }
}

final class StatusLineChainTests: XCTestCase {
    private func installer(_ root: URL) throws -> ClaudeIntegrationInstaller {
        let claude = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        return ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: UsageFixture.payload)
    }
    private func settings(_ installer: ClaudeIntegrationInstaller) -> URL { installer.claudeDir.appendingPathComponent("settings.json") }
    private func scripts(_ installer: ClaudeIntegrationInstaller) -> URL { installer.claudeDir.appendingPathComponent("skills/pulsar/scripts") }

    func testCleanHomeAddsOrbitStatusLineAndSecondRunChangesNothing() throws {
        let root = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = try installer(root)
        print("USAGE-PROOF clean before: (no settings.json)")
        let first = try installer.apply(options: .recommended, dryRun: false)
        XCTAssertTrue(first.changes.contains { $0.text == "statusLine: added" && $0.isChange })
        let after = try UsageFixture.json(settings(installer))
        let line = try XCTUnwrap(after["statusLine"] as? [String: Any])
        print("USAGE-PROOF clean after statusLine: " + UsageFixture.text(line))
        XCTAssertEqual(line as NSDictionary, ["type": "command", "command": scripts(installer).appendingPathComponent("statusline.sh").path,
                                              "refreshInterval": 30, "padding": 0] as NSDictionary)
        let bytes = try Data(contentsOf: settings(installer))
        let second = try installer.apply(options: .recommended, dryRun: false)
        XCTAssertFalse(second.anyChange, second.changes.filter(\.isChange).map(\.text).joined(separator: "; "))
        XCTAssertTrue(second.changes.contains { $0.text == "statusLine: already present" })
        XCTAssertEqual(try Data(contentsOf: settings(installer)), bytes, "Re-running install changes nothing")
        try installer.uninstall()
        XCTAssertFalse(FileManager.default.fileExists(atPath: settings(installer).path), "settings.json Orbit created is removed again")
    }

    func testForeignStatusLineIsWrappedRecordedAndRestoredExactly() throws {
        for useApply in [true, false] {
            let root = try UsageFixture.tempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let installer = try installer(root)
            let command = #"input=$(cat); printf 'mine %s | %s' "$(printf '%s' "$input" | /usr/bin/jq -r .model.display_name)" "it's \"quoted\"""#
            let original: [String: Any] = ["type": "command", "command": command, "padding": 2, "refreshInterval": 5]
            let before: [String: Any] = ["statusLine": original, "theme": "dark", "env": ["KEEP": "1"]]
            try JSONSerialization.data(withJSONObject: before, options: [.prettyPrinted, .sortedKeys]).write(to: settings(installer))
            if useApply { print("USAGE-PROOF foreign before: " + UsageFixture.text(before)) }

            let home = root.appendingPathComponent("home")
            let originalScript = root.appendingPathComponent("original.sh")
            try command.write(to: originalScript, atomically: true, encoding: .utf8)
            let expected = try UsageFixture.run(originalScript, input: UsageFixture.input, home: home).output
            XCTAssertEqual(expected, #"mine Opus | it's "quoted""#)

            if useApply {
                let report = try installer.apply(options: .recommended, dryRun: false)
                XCTAssertTrue(report.changes.contains { $0.text == "statusLine: yours kept, wrapped to record usage" && $0.isChange })
                XCTAssertEqual(SetupManifest.load(claudeDir: installer.claudeDir)?.previousStatusLine as NSDictionary?, original as NSDictionary)
            } else {
                try installer.install()
            }
            let after = try UsageFixture.json(settings(installer))
            if useApply { print("USAGE-PROOF foreign after statusLine: " + UsageFixture.text(after["statusLine"]!)) }
            let wrapper = scripts(installer).appendingPathComponent("statusline-usage.sh")
            var wrapped = original; wrapped["command"] = wrapper.path
            XCTAssertEqual(after["statusLine"] as? NSDictionary, wrapped as NSDictionary)
            XCTAssertEqual(after["theme"] as? String, "dark")
            XCTAssertEqual(try String(contentsOf: scripts(installer).appendingPathComponent("statusline-usage.cmd"), encoding: .utf8), command)

            let shown = try UsageFixture.run(wrapper, input: UsageFixture.input, home: home)
            XCTAssertEqual(shown.output, expected, "The wrapper prints only the original status line's output")
            XCTAssertTrue(FileManager.default.fileExists(atPath: UsageFixture.usageFile(home, "default").path), "The wrapper recorded usage")

            let bytes = try Data(contentsOf: settings(installer))
            if useApply {
                XCTAssertFalse(try installer.apply(options: .recommended, dryRun: false).anyChange)
            } else {
                try installer.install()
            }
            XCTAssertEqual(try Data(contentsOf: settings(installer)), bytes, "Re-running install changes nothing")
            XCTAssertTrue(installer.installedGroups().contains(.statusLine))
            XCTAssertFalse(installer.hasForeignStatusLine())

            let result = try installer.uninstall()
            XCTAssertTrue(result.hookOutcomes.contains("statusLine: your original restored"), result.hookOutcomes.joined(separator: "; "))
            let restored = try UsageFixture.json(settings(installer))
            if useApply { print("USAGE-PROOF foreign after uninstall: " + UsageFixture.text(restored)) }
            XCTAssertEqual(restored as NSDictionary, before as NSDictionary, "Uninstall restores the exact original")
        }
    }

    func testAlreadyOrbitStatusLineIsNotChanged() throws {
        let root = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = try installer(root)
        for script in ["statusline.sh", "statusline-usage.sh"] {
            let line: [String: Any] = ["type": "command", "command": scripts(installer).appendingPathComponent(script).path, "padding": 1]
            try JSONSerialization.data(withJSONObject: ["statusLine": line]).write(to: settings(installer))
            let report = try installer.apply(options: .recommended, dryRun: false)
            XCTAssertTrue(report.changes.contains { $0.text == "statusLine: already present" })
            XCTAssertEqual(try UsageFixture.json(settings(installer))["statusLine"] as? NSDictionary, line as NSDictionary)
        }
        XCTAssertNil(SetupManifest.load(claudeDir: installer.claudeDir)?.previousStatusLine)
    }

    func testDefaultClaudeDirRespectsConfigDirExceptPulsarAccounts() {
        let home = URL(fileURLWithPath: "/fixture-home")
        XCTAssertEqual(ClaudeIntegrationInstaller.defaultClaudeDir(environment: [:], home: home).path, "/fixture-home/.claude")
        XCTAssertEqual(ClaudeIntegrationInstaller.defaultClaudeDir(environment: ["CLAUDE_CONFIG_DIR": ""], home: home).path, "/fixture-home/.claude")
        XCTAssertEqual(ClaudeIntegrationInstaller.defaultClaudeDir(environment: ["CLAUDE_CONFIG_DIR": "/fixture-home/claude-alt"], home: home).path, "/fixture-home/claude-alt")
        XCTAssertEqual(ClaudeIntegrationInstaller.defaultClaudeDir(
            environment: ["CLAUDE_CONFIG_DIR": "/fixture-home/Library/Application Support/Pulsar/accounts/work"], home: home).path, "/fixture-home/.claude")
        XCTAssertEqual(ClaudeIntegrationInstaller(claudeDir: home, environment: ["CLAUDE_CONFIG_DIR": "/elsewhere"]).claudeDir, home)
    }
}

final class SystemHealthUsageTests: XCTestCase {
    private let zone = TimeZone(identifier: "Australia/Brisbane")!
    private let now = Date(timeIntervalSince1970: 1796612880) // Mon 7 Dec 2026 1:08 pm Brisbane

    private func write(_ home: URL, _ account: String, seen: Double) throws {
        let dir = AccountUsage.directory(home: home)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let body = #"{"account":"\#(account)","five_hour":{"used_percentage":42,"resets_at":1796620200},"seven_day":{"used_percentage":18,"resets_at":1796857200},"seen_at":\#(Int(seen))}"#
        try Data(body.utf8).write(to: dir.appendingPathComponent(account + ".json"))
    }

    func testLinesForEveryAccountWithFixedDatesAndZone() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, "default", seen: now.timeIntervalSince1970 - 120)
        try write(home, "work", seen: now.timeIntervalSince1970 - 7 * 3600)
        let lines = AccountUsage.lines(accounts: ["work", "side"], home: home, now: now, timeZone: zone)
        print("USAGE-PROOF health lines: " + lines.joined(separator: " | "))
        XCTAssertEqual(lines, [
            "Main · Session 42% · resets 3:10 pm · Weekly 18% · resets Thu 9:00 am · seen 2 min ago",
            "work · Session 42% · resets 3:10 pm · Weekly 18% · resets Thu 9:00 am · seen 7 h ago",
            "side · no usage seen yet",
        ])
        let later = now.addingTimeInterval(86_400)
        XCTAssertEqual(AccountUsage.lines(accounts: [], home: home, now: later, timeZone: zone),
                       ["Main · Session 42% · reset Mon 3:10 pm · Weekly 18% · resets Thu 9:00 am · seen 1 d ago"])
        XCTAssertEqual(AccountUsage.age(30), "just now")
        for line in lines { XCTAssertEqual(UserFacingText.line(line), line, "Lines pass the presentation filter unchanged") }
    }

    func testHealthLinesReadAccountsFileAndKeepCodexLine() throws {
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        let state = home.appendingPathComponent("Library/Application Support/Pulsar/workspace-account.json")
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"accounts":["work"],"selected":"default"}"#.utf8).write(to: state)
        try write(home, "work", seen: now.timeIntervalSince1970 - 60)
        let lines = SystemHealthSampler.usageLines(home: home, now: now)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "Main · no usage seen yet")
        XCTAssertTrue(lines[1].hasPrefix("work · Session 42%"), lines[1])
        XCTAssertTrue(lines[2].hasPrefix("Codex · "), lines[2])
        XCTAssertNil(AccountUsage.read(account: "../escape", home: home))
    }

    @MainActor
    func testUsageSectionRendersLightAndDarkOffscreen() async throws {
        _ = NSApplication.shared
        let home = try UsageFixture.tempRoot()
        defer { try? FileManager.default.removeItem(at: home) }
        try write(home, "default", seen: now.timeIntervalSince1970 - 120)
        try write(home, "work", seen: now.timeIntervalSince1970 - 7 * 3600)
        let lines = AccountUsage.lines(accounts: ["work", "side"], home: home, now: now, timeZone: zone) + ["Codex · unknown"]
        XCTAssertEqual(UsageHeadroomSection.subtitle, "From Claude Code's status line · every account")
        let proof = ProcessInfo.processInfo.environment["PULSAR_USAGE_PROOF"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            let size = CGSize(width: 640, height: 200)
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: UsageHeadroomSection(lines: lines).padding(16)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .environment(\.colorScheme, dark ? .dark : .light).background(DesignTokens.surface))
            host.frame = CGRect(origin: .zero, size: size)
            window.contentView = host; window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            try await SafeSleep.sleep(.milliseconds(150))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertFalse(window.isOnAnyScreen)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 2000)
            if let proof {
                try FileManager.default.createDirectory(at: proof, withIntermediateDirectories: true)
                try png.write(to: proof.appendingPathComponent("usage-\(dark ? "dark" : "light").png"))
            }
        }
    }
}
