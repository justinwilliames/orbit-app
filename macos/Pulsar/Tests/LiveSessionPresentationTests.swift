import XCTest
@testable import Pulsar

final class LiveSessionPresentationTests: XCTestCase {
    func testToolTargets() {
        for (tool, input, expected) in [
            ("Read", ["file_path": "/project/Map.swift"], "Reading Map.swift"),
            ("Edit", ["file_path": "/project/Map.swift"], "Editing Map.swift"),
            ("Write", ["path": "/project/Map.swift"], "Editing Map.swift"),
            ("MultiEdit", ["path": "/project/Map.swift"], "Editing Map.swift"),
            ("Grep", ["pattern": "zoom"], "Searching for zoom"),
            ("Glob", ["pattern": "**/*.swift"], "Finding **/*.swift"),
            ("SendMessage", ["to": "reviewer"], "Messaging reviewer"),
            ("SendMessage", ["to": "session-identifier-too-long"], "Messaging another session"),
            ("WebFetch", ["url": "https://example.org/docs"], "Reading example.org"),
            ("WebSearch", ["query": "Swift maps"], "Searching the web for Swift maps"),
            ("Agent", ["description": "Review map layout"], "Review map layout"),
            ("Task", ["description": "Review map layout"], "Review map layout"),
            ("mcp__service__search", [:], "Searching Service"),
            ("Bash", ["command": "swift test --filter MapZoomTests"], "Running tests: MapZoomTests"),
            ("Bash", ["command": "swift test --filter=MapZoomTests"], "Running tests: MapZoomTests"),
            ("Bash", ["command": "pytest tests/test_map.py"], "Running tests: test_map.py"),
            ("Bash", ["command": "xcodebuild test -only-testing:MapZoomTests"], "Running tests: MapZoomTests")
        ] {
            XCTAssertEqual(SessionStatusSentence.make(tool: tool, input: input), expected)
        }
        XCTAssertEqual(SessionStatusSentence.make(tool: "SendMessage", input: ["to": ["id": "long-session-identifier", "name": "Reviewer"]]), "Messaging Reviewer")
        XCTAssertTrue(SessionStatusSentence.make(tool: "Grep", input: ["pattern": String(repeating: "zoom ", count: 40)]).count <= 81)
    }

    func testBashPrefixDoesNotExposeArguments() {
        for (command, expected) in [
            ("curl -H \"Authorization: Bearer abc\" https://x", "Running curl"),
            ("MODE=fast /opt/bin/git status --short", "Running git status"),
            ("curl https://example.org", "Running curl"),
            ("tool token=abc", "Running tool"),
            ("tool secret-value", "Running tool"),
            ("tool password", "Running tool"),
            ("tool --key value", "Running tool"),
            ("tool 'quoted value'", "Running tool"),
            ("tool abcdefghijklmnopqrstuvwxyz", "Running tool")
        ] {
            XCTAssertEqual(SessionStatusSentence.make(tool: "Bash", input: ["command": command]), expected)
        }
    }

    func testLastActionAndTitleFallbackAgreeWithActivity() {
        let now = Date()
        var row = LiveSession(id: "fixture", title: "Build map zoom", startedAt: now, lastActivityAt: now)
        for tool in ["Bash", "Read", "Edit", "Write", "MultiEdit", "Grep", "Glob", "Task", "Agent", "WebFetch", "WebSearch"] {
            XCTAssertEqual(SessionStatusSentence.make(tool: tool, fallback: row.displayTitle), row.displayTitle)
        }
        row.runsCommand = true
        XCTAssertEqual(row.activity(now: now), .working)
        XCTAssertEqual(row.mapLabel(.working), "Build map zoom")
        XCTAssertEqual(LiveSession.workingWords(row, now: now), "Build map zoom")
        row.state = .waiting_on_user
        XCTAssertEqual(LiveSession.waitingOn(row, agents: 0), "Build map zoom")
        row.lastAction = "Running tests: MapZoomTests"
        row.waitingOn = LiveSession.waitingOn(row, agents: 0)
        XCTAssertEqual(row.waitingOn, row.lastAction)
        XCTAssertEqual(row.mapLabel(row.activity(now: now)), row.lastAction)
        XCTAssertEqual(LiveSession.workingWords(row, now: now), row.lastAction)
        XCTAssertEqual(row.activityLine(row.activity(now: now), now: now), row.lastAction)
        row.runsCommand = false; row.waitingOn = nil; row.state = .idle
        XCTAssertEqual(row.activity(now: now), .idle)
        XCTAssertEqual(row.activityLine(row.activity(now: now), now: now), MapPresence.noReason, "Justin, 8 Dec 2026: no bare Idle")
        XCTAssertNil(LiveSession.workingWords(row, now: now))
    }

    func testModelNamesAndUnknownHidden() {
        for (identifier, expected) in [
            ("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"),
            ("claude-haiku-5-5", "Haiku 5.5"), ("claude-fable-5-2", "Fable 5.2"),
            ("claude-future", "future"), ("other-model", "other-model")
        ] { XCTAssertEqual(LiveSession.modelName(identifier), expected) }
        let now = Date()
        var row = LiveSession(id: "fixture", title: "Build map", startedAt: now, lastActivityAt: now)
        XCTAssertNil(row.routeLine)
        row.model = "claude-haiku-5-5"
        XCTAssertEqual(row.routeLine, "Haiku 5.5")
        row.modelRoute = ModelRoute(provider: .claude, model: "claude-opus-5-5", label: "Route", effort: "high", why: "Internal note")
        XCTAssertEqual(row.routeLine, "Opus 5.5")
        row.modelRoute = ModelRoute(provider: .codex, model: "external-model", label: "External model", effort: "high", why: "Reviewed route")
        XCTAssertEqual(row.routeLine, "External model: Reviewed route")
    }

    @MainActor func testAccountTagOnlyWithMultipleAccounts() {
        XCTAssertNil(AccountNameTag.text(name: nil, accountCount: 1))
        XCTAssertEqual(AccountNameTag.text(name: nil, accountCount: 2), "Account: Main")
        XCTAssertEqual(AccountNameTag.text(name: "secondary", accountCount: 2), "Account: secondary")
    }

    func testSourcesNeverRenderUnknownModelNote() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        for file in ["Sessions/LiveSessions.swift", "CommandCentre/WorkloadBoard.swift", "CommandCentre/CommandCentreConstellation.swift"] {
            XCTAssertFalse(try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8).contains("Model " + "unknown"))
        }
    }
}
