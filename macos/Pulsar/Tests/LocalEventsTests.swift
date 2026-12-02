import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

final class LocalEventsTests: XCTestCase {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-events-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func read(_ directory: URL, file: String = "events.jsonl") throws -> [[String: Any]] {
        try Data(contentsOf: directory.appendingPathComponent(file)).split(separator: 10).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }
    @MainActor func testFixtureButtonWritesExactlyOneStableAction() async throws {
        let directory = try temporary(), events = LocalEvents(directory: directory, mirror: false)
        NativeEventActions.install()
        let previousEvents = NativeEventActions.events; NativeEventActions.events = events
        defer { NativeEventActions.events = previousEvents }
        var presses = 0
        let button = EventButton(id: "fixture.retry", surface: "fixture", "Retry", events: events) { presses += 1 }
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.orderOut(nil) }
        let host = NSHostingView(rootView: button.eventTarget("fixture-target"))
        window.contentView = host; window.orderFront(nil)
        try await SafeSleep.sleep(.milliseconds(120)); host.layoutSubtreeIfNeeded()
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func find(_ object: AnyObject, depth: Int = 0) -> AnyObject? {
            guard depth < 30 else { return nil }
            if object.accessibilityRole?() == .button { return object }
            for child in object.accessibilityChildren?() ?? [] {
                if let button = find(child as AnyObject, depth: depth + 1) { return button }
            }
            return nil
        }
        let control = try XCTUnwrap(find(host))
        XCTAssertEqual(control.accessibilityPerformPress?(), true)
        events.flush()
        let rows = try read(directory)
        XCTAssertEqual(presses, 1); XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["name"] as? String, "action")
        XCTAssertEqual(rows[0]["target"] as? String, "fixture-target")
        XCTAssertEqual((rows[0]["props"] as? [String: String])?["action_id"], "fixture.retry")
    }
    func testSynchronousExceptionRecordContainsReasonBeforeReturning() throws {
        let directory = try temporary()
        let capture = ExceptionCapture(directory: directory)
        capture.capture(NSException(name: .init("FixtureLayoutException"), reason: "Fixture layout reason", userInfo: nil))
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(row["name"] as? String, "FixtureLayoutException")
        XCTAssertEqual(row["reason"] as? String, "Fixture layout reason")
        XCTAssertNotNil(row["callStackSymbols"]); XCTAssertNotNil(row["buildCommit"])
        XCTAssertNotNil(row["frontWindowID"]); XCTAssertNotNil(row["frontModuleID"])
    }
    func testExceptionReplayRetriesFailedWritesAndImportsOnce() throws {
        let root = try temporary(), directory = root.appendingPathComponent("crashes")
        let capture = ExceptionCapture(directory: directory)
        capture.capture(NSException(name: .init("FixtureException"), reason: "Fixture reason", userInfo: nil))
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let marker = file.appendingPathExtension("reported")
        let invalid = root.appendingPathComponent("file-instead-of-directory")
        try Data().write(to: invalid)
        capture.replay(events: LocalEvents(directory: invalid, mirror: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        let destination = root.appendingPathComponent("events"), events = LocalEvents(directory: root.appendingPathComponent("events"), mirror: false)
        capture.replay(events: events); capture.replay(events: events)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try read(destination).count, 1)
        XCTAssertEqual(try read(destination)[0]["name"] as? String, "crash.exception")
    }
    func testSettingsBeforeAfterAndSecretPreferenceAreRedacted() throws {
        let directory = try temporary(), events = LocalEvents(directory: directory, mirror: false)
        let suite = "Pulsar.EventsFixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("light", forKey: "appearance.mode")
        defaults.set("fixture-private-before", forKey: "routing.token")
        let monitor = SettingsEvents(defaults: defaults, events: events); monitor.start()
        defaults.set("dark", forKey: "appearance.mode")
        defaults.set("fixture-private-after", forKey: "routing.token")
        monitor.changed(); events.flush()
        let rows = try read(directory)
        let theme = try XCTUnwrap(rows.first { $0["target"] as? String == "appearance.mode" }?["props"] as? [String: String])
        XCTAssertEqual(theme["before"], "light"); XCTAssertEqual(theme["after"], "dark")
        let text = try String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        XCTAssertFalse(text.contains("fixture-private"))
    }
    func testPendingCLIEventsPreserveOccurrenceTimeAndAreImportedOnce() throws {
        let home = try temporary(), events = LocalEvents(directory: home.appendingPathComponent("events"), mirror: false)
        let pending = home.appendingPathComponent(".claude/pulsar/events-pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        let object: [String: Any] = ["ts": 1000, "build": "fixture-commit", "name": "spawn.outcome", "surface": "launcher", "target": "fixture-request", "props": ["status": "started", "transcript": "private"]]
        try JSONSerialization.data(withJSONObject: object).write(to: pending.appendingPathComponent("fixture.event.json"))
        EventInbox.collect(home: home, events: events); EventInbox.collect(home: home, events: events)
        let rows = try read(home.appendingPathComponent("events"))
        XCTAssertEqual(rows.count, 1); XCTAssertEqual(rows[0]["ts"] as? Int, 1000)
        XCTAssertEqual(rows[0]["build"] as? String, "fixture-commit")
        XCTAssertNil((rows[0]["props"] as? [String: Any])?["transcript"])
    }
    func testSecretsAndNestedPrivatePayloadsAreRedacted() throws {
        let directory = try temporary(), events = LocalEvents(directory: directory, mirror: false)
        events.record("fixture", surface: "test", props: ["token": "private", "api_key": "private", "apiKey": "private", "nested": ["AUTHORIZATION": "private", "password": "private", "cookie": "private", "secret": "private", "transcript": "private", "filename": "private", "url": "private"], "long": String(repeating: "a", count: 2000)])
        events.flush()
        let data = try String(contentsOf: directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        XCTAssertFalse(data.contains("private"))
        let props = try XCTUnwrap(try read(directory)[0]["props"] as? [String: Any])
        XCTAssertEqual(props["token"] as? String, "[redacted]")
        XCTAssertEqual((props["long"] as? String)?.count, 256)
    }
    func testDailyRotationKeepsFourteenDaysAndDoesNotTouchNeighbors() throws {
        let directory = try temporary()
        let start = Date(timeIntervalSince1970: 1_735_689_600)
        var now = start
        let events = LocalEvents(directory: directory, mirror: false, clock: { now })
        try Data("neighbor".utf8).write(to: directory.appendingPathComponent("other.jsonl"))
        for day in 0..<20 {
            now = start.addingTimeInterval(Double(day) * 86400)
            events.record("fixture", surface: "test", props: ["day": day]); events.flush()
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("events") }
        XCTAssertEqual(files.count, 14)
        XCTAssertFalse(files.contains("events-2025-01-01.jsonl"))
        XCTAssertEqual(try read(directory).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("other.jsonl").path))
    }
    func testRestartRotatesPreviousDayAndFileIsBounded() throws {
        let directory = try temporary(), start = Date(timeIntervalSince1970: 1_735_689_600)
        let first = LocalEvents(directory: directory, mirror: false, clock: { start })
        first.record("first", surface: "test"); first.flush()
        try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: directory.appendingPathComponent("events.jsonl").path)
        let second = LocalEvents(directory: directory, maximumBytes: 1024, mirror: false, clock: { start.addingTimeInterval(86400) })
        for _ in 0..<100 { second.record("second", surface: "test") }; second.flush()
        XCTAssertEqual(try read(directory, file: "events-2025-01-01.jsonl").count, 1)
        XCTAssertLessThanOrEqual(try Data(contentsOf: directory.appendingPathComponent("events.jsonl")).count, 1024)
    }
    @MainActor func testSyntheticMainThreadBlockFiresAtTwoPointFiveSecondsOnce() throws {
        let home = try temporary()
        var clock: UInt64 = 0, durations: [Double] = []
        let detector = MainThreadWatchdog(home: home, commit: "fixture", clock: { clock }, onHang: { seconds, _ in durations.append(seconds) })
        // No main queue acknowledgement can run during this synchronous main
        // actor scope. Advance the injected monotonic clock through a 2.5 s block.
        detector.tick(); clock = 2_000_000_000; detector.tick()
        XCTAssertTrue(durations.isEmpty)
        clock = 2_500_000_000; detector.tick(); detector.tick()
        XCTAssertEqual(durations, [2.5])
        let files = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".claude/pulsar/crashes").path)
        XCTAssertEqual(files.filter { $0.hasSuffix("-hang.json") }.count, 1)
    }
    func testSamplingIsAtMostOncePerSecond() throws {
        let directory = try temporary(); var now = Date(timeIntervalSince1970: 1000)
        let events = LocalEvents(directory: directory, mirror: false, clock: { now })
        for _ in 0..<10 { events.record("map.scroll", surface: "map", sampleEvery: 1) }
        now = now.addingTimeInterval(0.99); events.record("map.scroll", surface: "map", sampleEvery: 1)
        now = now.addingTimeInterval(0.01); events.record("map.scroll", surface: "map", sampleEvery: 1)
        events.flush(); XCTAssertEqual(try read(directory).count, 2)
    }
    func testCLIQueryFiltersAcrossRotationAndIgnoresPartialLine() async throws {
        let directory = try temporary()
        let events = LocalEvents(directory: directory, mirror: false, clock: { Date(timeIntervalSince1970: 1000) })
        events.record("map.scroll", surface: "map"); events.record("action", surface: "settings"); events.flush()
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/pulsar-events")
        let result = directory.appendingPathComponent("stdout")
        FileManager.default.createFile(atPath: result.path, contents: nil)
        let output = try FileHandle(forWritingTo: result); defer { try? output.close() }
        let process = Process(); process.executableURL = script
        process.arguments = ["query", "--since", "1970-01-01T00:16:39Z", "--name", "map.*", "--surface", "map", "--json"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PULSAR_EVENTS_DIR": directory.path]) { _, b in b }
        process.standardOutput = output; process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { try await SafeSleep.sleep(.milliseconds(20)) }
        if process.isRunning { process.terminate(); XCTFail("CLI timeout"); return }
        XCTAssertEqual(process.terminationStatus, 0)
        let lines = try Data(contentsOf: result).split(separator: 10)
        XCTAssertEqual(lines.count, 1)
        let row = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
        XCTAssertEqual(row["name"] as? String, "map.scroll")
    }

}
