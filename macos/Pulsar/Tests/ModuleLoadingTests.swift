import XCTest
import SwiftUI
@testable import Pulsar

/// Every module shows the shared loader until its first real data, never a zero or an
/// empty state in the meantime, and a plain error once it times out.
@MainActor
final class ModuleLoadingTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

    // MARK: Timing

    func testFastDataNeverShowsTheLoader() {
        let ready = t0.addingTimeInterval(0.1)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: nil, now: t0.addingTimeInterval(0.05)), .nothing)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: ready, now: ready), .content)
        XCTAssertEqual(ModuleLoadPolicy.changes(started: t0, readyAt: ready), [])
    }

    func testLoaderAppearsAfterTheDelayAndStaysItsMinimum() {
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: nil, now: t0.addingTimeInterval(0.149)), .nothing)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: nil, now: t0.addingTimeInterval(0.15)), .loader)
        // Data lands 50 ms after the loader appeared: the loader holds until 300 ms have passed.
        let ready = t0.addingTimeInterval(0.2)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: ready, now: t0.addingTimeInterval(0.4)), .loader)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: ready, now: t0.addingTimeInterval(0.45)), .content)
        let release = ModuleLoadPolicy.changes(started: t0, readyAt: ready)
        XCTAssertEqual(release.count, 1)
        XCTAssertEqual(release.first?.timeIntervalSince(t0) ?? 0, 0.45, accuracy: 0.0001)
        // Slow data shows as soon as it lands.
        let late = t0.addingTimeInterval(3)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: late, now: late), .content)
    }

    func testTimeoutReachesTheErrorAndLateDataStillWins() {
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: nil, now: t0.addingTimeInterval(19.9)), .loader)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: nil, now: t0.addingTimeInterval(20)), .timedOut)
        XCTAssertEqual(ModuleLoadPolicy.changes(started: t0, readyAt: nil), [t0.addingTimeInterval(0.15), t0.addingTimeInterval(20)])
        let late = t0.addingTimeInterval(25)
        XCTAssertEqual(ModuleLoadPolicy.display(started: t0, readyAt: late, now: late), .content)
    }

    // MARK: Rendering

    private func mount<V: View>(_ view: V, size: CGSize = CGSize(width: 360, height: 600)) -> (OffscreenTestWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        window.contentView = host; window.orderBack(nil)
        return (window, host)
    }
    private func settle(_ host: NSView, for seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        repeat { host.layoutSubtreeIfNeeded(); host.window?.displayIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) } while Date() < end
    }
    private func shown(_ host: NSView) -> [String] {
        let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous, forAttribute: enhanced) }
        func walk(_ value: AnyObject, _ depth: Int = 0) -> [String] {
            guard depth < 40 else { return [] }
            var found = [value.accessibilityLabel?()].compactMap { $0 }
            if let object = value as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")),
               let text = object.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String { found.append(text) }
            return found + (value.accessibilityChildren?() ?? []).flatMap { walk($0 as AnyObject, depth + 1) }
        }
        return walk(host)
    }
    /// A number standing alone or leading a count ("0", "0 sessions", "0.0%") reads as current data.
    private func assertNoZeros(_ texts: [String], _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        for text in texts {
            XCTAssertNil(text.range(of: #"(^|\s)0(\.0+)?(%|\s|$)"#, options: .regularExpression), "\(context) showed \"\(text)\" while loading", file: file, line: line)
        }
    }

    func testGateShowsTheLoaderThenTheTimeoutError() {
        let (window, host) = mount(ModuleLoadingGate(ready: false, fetching: "Reading fixture data…", timedOut: "Fixture data didn’t load.", timeout: 0.6) {
            Text("0 items")
        })
        defer { window.orderOut(nil); window.contentView = nil }
        settle(host, for: 0.35)
        var texts = shown(host)
        XCTAssertTrue(texts.contains("Reading fixture data…"), texts.joined(separator: " | "))
        assertNoZeros(texts, "gate")
        settle(host, for: 0.5)
        texts = shown(host)
        XCTAssertTrue(texts.contains("Fixture data didn’t load."), texts.joined(separator: " | "))
        XCTAssertFalse(texts.contains("0 items"))
    }

    func testAgentsCountWaitsForTheFirstScan() {
        let defaults = TestDefaults.suite("PulsarTests.loading." + UUID().uuidString)!
        let sessions = LiveSessionStore()
        XCTAssertFalse(sessions.scanned)
        let (window, host) = mount(AgentBar(viewModel: DashboardViewModel(), sessions: sessions, embedded: true).defaultAppStorage(defaults))
        defer { window.orderOut(nil); window.contentView = nil }
        settle(host, for: 0.3)
        let texts = shown(host)
        XCTAssertTrue(texts.contains("Finding live sessions…"), texts.joined(separator: " | "))
        assertNoZeros(texts, "Agents")
        sessions.apply(LiveSessionsSnapshot())
        XCTAssertTrue(sessions.scanned)
        settle(host, for: 0.5)
        XCTAssertTrue(shown(host).contains(CountLabel.work(sessions: 0, agents: 0)), "after a real scan a zero is the truth")
    }

    func testAgentsTranscriptWaitsForTheSpokenHistory() {
        let playback = PlaybackState(spokenHistoryURL: URL(fileURLWithPath: "/nonexistent/speech.jsonl"))
        XCTAssertFalse(playback.historyLoaded)
        let expectation = expectation(description: "history read")
        Task { await playback.loadSpokenHistory(from: URL(fileURLWithPath: "/nonexistent/speech.jsonl")); expectation.fulfill() }
        wait(for: [expectation], timeout: 5)
        XCTAssertTrue(playback.historyLoaded, "a missing history is read, and then empty is real")
    }

    func testMissionsShowNoEmptyStateBeforeTheFirstRead() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("loading-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = WorkLogStore(home: home)
        let (window, host) = mount(WorkLogView(store: store, fixedNow: Date()))
        defer { window.orderOut(nil); window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(shown(host).contains { $0.contains("No work log yet") }, "an unread log is not an empty one")
        settle(host, for: 1.0)
        XCTAssertTrue(store.loaded)
        XCTAssertTrue(shown(host).contains { $0.contains("No work log yet") }, "a missing file read once is the empty state")
    }

    func testSystemHealthShowsTheLoaderUntilTheFirstSample() {
        XCTAssertFalse(SystemHealthView.ready(HealthSnapshot(), fixture: false))
        var sampled = HealthSnapshot(); sampled.sampleCount = 1
        XCTAssertTrue(SystemHealthView.ready(sampled, fixture: false))
        let (window, host) = mount(SystemHealthView(model: SystemHealthModel(), embedded: true))
        defer { window.orderOut(nil); window.contentView = nil }
        settle(host, for: 0.3)
        let texts = shown(host)
        XCTAssertTrue(texts.contains("Measuring Orbit and the Mac…"), texts.joined(separator: " | "))
        XCTAssertFalse(texts.contains("No matching processes"))
        assertNoZeros(texts, "System Health")
    }
}
