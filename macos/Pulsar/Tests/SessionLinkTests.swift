import XCTest
@testable import Pulsar

final class SessionLinkTests: XCTestCase {
    func testRoutingRequiresExplicitRemoteControl() {
        XCTAssertEqual(SessionLink.panelURL(remoteControl: true, bridge: "session_bridge", id: "local_test")?.absoluteString,
                       "https://claude.ai/code/session_bridge")
        XCTAssertEqual(SessionLink.panelURL(remoteControl: true, bridge: nil, id: "local_test")?.lastPathComponent, "local_test")
        for enabled: Bool? in [false, nil] {
            XCTAssertNil(SessionLink.panelURL(remoteControl: enabled, bridge: "session_stale", id: "local_test"))
        }
        XCTAssertNil(SessionLink.panelURL(remoteControl: true, bridge: "../bad", id: "local_test"))
    }

    func testSessionReaderCarriesRemoteControlAndRealSuggestions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/org")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        for (id, enabled) in [("local_on", true), ("local_off", false), ("local_unknown", nil)] as [(String, Bool?)] {
            var record: [String: Any] = ["sessionId": id, "title": "Example", "bridgeSessionIds": ["session_bridge"],
                "postTurnSummary": ["needs_action": "Choose an approach"],
                "backgroundTaskSuggestions": [["id": "proposal", "title": "Proposed approach", "createdAt": 1]]]
            if let enabled { record["remoteControlUserEnabled"] = enabled }
            try JSONSerialization.data(withJSONObject: record).write(to: sessions.appendingPathComponent(id + ".json"))
        }
        let snapshot = AgentMapReader(home: home).build()
        XCTAssertNil(snapshot.error)
        for node in snapshot.workloadNodes {
            XCTAssertEqual(SessionLink.panelURL(remoteControl: node.remoteControl, bridge: node.bridgeSessionId, id: node.id) != nil,
                           node.id == "local_on")
            XCTAssertEqual(node.context.ask, "Choose an approach")
            XCTAssertEqual(node.context.suggestedReply, "Proposed approach")
        }
        XCTAssertEqual(snapshot.workloadNodes.count, 3)
    }

    func testContextBlock() {
        let context = SessionContext(id: "local_test", title: "Example", ask: "Review the change", suggestedReply: "Use the proposed approach", section: "Work")
        XCTAssertEqual(context.block(), """
            [Pulsar session]
            Title: Example
            Local id: local_test
            Section: Work
            Ask: Review the change
            Suggested reply: Use the proposed approach
            [/Pulsar session]
            """)
        XCTAssertTrue(context.block(remoteControlRequest: true).contains("turn on Remote Control for local_test"))
        XCTAssertFalse(context.block().contains("turn on Remote Control"))
    }

    func testClaudeSchemeOnlyExistsAtExplicitExitAndFirstRun() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var schemeFiles = Set<String>()
        for case let file as URL in files where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            if lines.contains(where: { $0.contains("claude://") || $0.contains("components.scheme = \"claude\"") }) {
                schemeFiles.insert(file.lastPathComponent)
            }
        }
        XCTAssertEqual(schemeFiles, ["SessionLink.swift", "ClaudeAddOns.swift"])
        let route = try String(contentsOf: sources.appendingPathComponent("Support/SessionLink.swift"), encoding: .utf8)
        XCTAssertEqual(route.components(separatedBy: "NSWorkspace.shared.open(").count - 1, 1)
        XCTAssertTrue(route.contains("cause: \"pulsar-explicit\""))
        let setup = try String(contentsOf: sources.appendingPathComponent("CommandCentre/SetupView.swift"), encoding: .utf8)
        XCTAssertTrue(setup.contains("else if let url = ClaudeAddOns.workspaceURL(prompt: prompt)"))
    }
}
