import AppKit
import XCTest
@testable import Pulsar

final class SessionNamingTests: XCTestCase {
    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func transcript(home: URL, id: String, entries: [[String: Any]]) throws -> URL {
        let url = home.appendingPathComponent(".claude/projects/project/\(id).jsonl")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        for entry in entries { data.append(try JSONSerialization.data(withJSONObject: entry)); data.append(10) }
        try data.write(to: url)
        return url
    }
    func testFirstPromptThenNewestTranscriptTitleAndAppendedRename() async throws {
        let home = try home(), id = UUID().uuidString.lowercased()
        let url = try transcript(home: home, id: id, entries: [["type": "user", "message": ["role": "user", "content": "Please repair the session launcher and check everything works"]]])
        let live = LiveSessions(home: home)
        // A session with no desktop record becomes a candidate through its hooks.
        await live.hook("SessionStart", body: ["session_id": id])
        await live.refresh()
        var snapshot = await live.snapshot()
        var row = try XCTUnwrap(snapshot.live.first)
        XCTAssertEqual(row.displayTitle, "Please repair the session launcher and")
        let file = try FileHandle(forWritingTo: url); try file.seekToEnd()
        for entry in [["type": "ai-title", "aiTitle": "🔧 Initial repair"], ["type": "agent-name", "agentName": "Launcher audit"], ["type": "summary", "summary": "Final launcher checks"]] {
            try file.write(contentsOf: JSONSerialization.data(withJSONObject: entry) + Data([10]))
        }
        try file.close()
        await live.refresh()
        snapshot = await live.snapshot()
        row = try XCTUnwrap(snapshot.live.first)
        XCTAssertEqual(row.displayTitle, "Final launcher checks")
        let fresh = LiveSessions(home: home)
        await fresh.hook("SessionStart", body: ["session_id": id])
        await fresh.refresh()
        snapshot = await fresh.snapshot()
        row = try XCTUnwrap(snapshot.live.first)
        XCTAssertEqual(row.displayTitle, "Final launcher checks", "Reopening the transcript preserves the newest title")
        XCTAssertEqual(snapshot.applying(to: RoutingFlowSnapshot()).sources[id]?.title, "Final launcher checks")
    }

    func testLaunchedTitleSurvivesRelaunchAndLabelsAreMeaningful() async throws {
        let home = try home(), id = UUID().uuidString.lowercased(), date = Date()
        let record = LaunchedSession(requestId: "fixture", sessionId: id, title: "Fix request processing", startedAt: date)
        let directory = home.appendingPathComponent(".claude/pulsar/session-requests")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([record]).write(to: directory.appendingPathComponent("launches.json"))
        let live = LiveSessions(home: home)
        await live.refresh()
        let snapshot = await live.snapshot()
        let row = try XCTUnwrap(snapshot.live.first)
        XCTAssertEqual(row.displayTitle, record.title)
        for generic in ["CLI session", "claude", "Untitled", "Session", id, String(repeating: "a", count: 32)] {
            XCTAssertFalse(SessionTitle.isMeaningful(generic))
            let label = SessionTitle.display(generic, prompt: "Repair startup window persistence for everyone")
            XCTAssertTrue(SessionTitle.isMeaningful(label)); XCTAssertLessThanOrEqual(label.split(separator: " ").count, 6)
        }
        XCTAssertEqual(SessionTitle.plain("Fix 🔧 launcher 🚀 startup"), "Fix  launcher  startup")
    }

    @MainActor
    func testRelaunchRestoresOnlyPreviouslyOpenWindowWithoutActivation() throws {
        final class Presenter: WindowPresenting {
            var calls: [String] = []
            func preload() { calls.append("preload") }
            func show(activate: Bool) { calls.append(activate ? "activate" : "show") }
            func restoreInBackground() { calls.append("orderBack") }
        }
        for wasOpen in [false, true] {
            for launch in [
                LaunchPresentation(cleanExit: false, firstLaunch: false, launchedByService: false, headless: false, wasOpen: wasOpen),
                LaunchPresentation(cleanExit: true, firstLaunch: false, launchedByService: true, headless: false, wasOpen: wasOpen),
                LaunchPresentation(cleanExit: true, firstLaunch: true, launchedByService: false, headless: true, wasOpen: wasOpen)
            ] {
                let presenter = Presenter(); launch.present(using: presenter)
                XCTAssertEqual(presenter.calls, wasOpen ? ["preload", "orderBack"] : ["preload"])
                XCTAssertFalse(presenter.calls.contains("activate"))
            }
        }
        let name = UUID().uuidString, defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let state = CommandCentreWindowState(defaults: defaults)
        let frame = NSRect(x: 20, y: 30, width: 1100, height: 750)
        state.save(open: true, frame: frame)
        let reopened = CommandCentreWindowState(defaults: UserDefaults(suiteName: name)!)
        XCTAssertTrue(reopened.wasOpen); XCTAssertEqual(reopened.frame, frame)
        state.save(open: false, frame: frame)
        XCTAssertFalse(reopened.wasOpen)
    }

    /// The Dock icon follows the window: present whenever it is open (shown or restored in
    /// the background after a relaunch), absent only when it is closed.
    func testDockIconWhenWindowOpenIncludingBackgroundRestore() throws {
        XCTAssertEqual(DockPresence.policy(windowOpen: true), .regular)
        XCTAssertEqual(DockPresence.policy(windowOpen: false), .accessory)
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/CommandCentre/CommandCentreView.swift"), encoding: .utf8)
        for name in ["func show(activate: Bool = true)", "func restoreInBackground()"] {
            let body = try XCTUnwrap(source.range(of: name)).upperBound
            let next = source[body...].prefix(900)
            XCTAssertTrue(next.contains("DockPresence.policy(windowOpen: true)"), "\(name) must make Pulsar a regular app")
        }
        XCTAssertFalse(source.contains("setActivationPolicy(.regular)") || source.contains("setActivationPolicy(.accessory)"),
                       "Activation policy goes through DockPresence only")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Info.plist")))
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true, "Closed-window state is menu-bar only by design")
    }
}
