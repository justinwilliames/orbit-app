import XCTest
import UserNotifications
@testable import Pulsar

@MainActor
final class SetupStatusTests: XCTestCase {
    func testExistingSeatsNeverRotate() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".claude/command-centre.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(#"{"chiefOfStaffSessionId":"local_team","commandCentreSessionId":"router"}"#.utf8)
        try data.write(to: config)
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/account/scope")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for id in ["local_team", "router"] {
            try Data("{}".utf8).write(to: root.appendingPathComponent("\(id).json"))
        }
        let before = try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted()
        for _ in 0..<2 {
            XCTAssertEqual(SetupStatus.workspaceSetup(home: home), .reuse("local_team"))
            XCTAssertEqual(SetupStatus.workspaceSetup(home: home, replacing: .orchestrator), .reuse("local_team"))
            XCTAssertTrue(SetupStatus.readFiles(home: home).seatsReady)
            XCTAssertEqual(SetupStatus.seatIDs(home: home), ["chiefOfStaffSessionId": "local_team", "commandCentreSessionId": "router"])
            let prompt = ClaudeAddOns.workspacePrefill(home: home, sections: [])
            XCTAssertTrue(prompt.contains("Configured seats are permanent"))
        }
        XCTAssertEqual(try Data(contentsOf: config), data)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted(), before)
        try FileManager.default.removeItem(at: root.appendingPathComponent("local_team.json"))
        XCTAssertEqual(SetupStatus.workspaceSetup(home: home), .reuse("router"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("router.json"))
        XCTAssertEqual(SetupStatus.workspaceSetup(home: home), .missingSession)
        try Data("invalid".utf8).write(to: config)
        XCTAssertEqual(SetupStatus.workspaceSetup(home: home), .missingSession)
        try FileManager.default.removeItem(at: config)
        XCTAssertEqual(SetupStatus.workspaceSetup(home: home), .create)
    }

    func testReplacePreservesOtherConfigKeys() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent(".claude/command-centre.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original: [String: Any] = ["chiefOfStaffSessionId": "local_team", "commandCentreSessionId": "router",
            "retiredSessionIds": ["older"], "regions": ["test-region"], "unknown": ["nested": 42], "enabled": true]
        let data = try JSONSerialization.data(withJSONObject: original)
        for seat in SetupStatus.Seat.allCases {
            try data.write(to: config)
            let replacement = try SetupStatus.replacing(seat, in: Data(contentsOf: config))
            try replacement.write(to: config, options: .atomic)
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
            var expected = original
            expected.removeValue(forKey: seat.rawValue)
            expected["retiredSessionIds"] = ["older", original[seat.rawValue] as! String]
            XCTAssertEqual(raw as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(try SetupStatus.replacing(seat, in: replacement), replacement)
            XCTAssertEqual(SetupStatus.workspaceSetup(home: home, replacing: seat), .create)
            let prompt = ClaudeAddOns.workspacePrefill(home: home, sections: [], replacing: seat)
            XCTAssertTrue(prompt.contains("Create only the missing \(seat.title) seat"))
            XCTAssertTrue(prompt.contains("Reuse the other seat; do not create or replace it"))
        }
        XCTAssertThrowsError(try SetupStatus.replacing(.orchestrator, in: Data("invalid".utf8)))
        XCTAssertThrowsError(try SetupStatus.replacing(.orchestrator, in: Data(#"{"retiredSessionIds":42}"#.utf8)))
    }

    func testWorkspaceSkillNeverRotatesSeats() {
        let skill = ClaudeAddOns.workspaceSkill
        XCTAssertTrue(skill.contains("that seat is permanent"))
        XCTAssertTrue(skill.contains("Never rotate or"))
        XCTAssertTrue(skill.contains("auto-summary or `/compact`"))
        XCTAssertTrue(skill.contains("~/.claude/handovers/"))
        let standingRule = skill.components(separatedBy: "7. Give both seats").last ?? ""
        XCTAssertTrue(standingRule.contains("Never rotate or create"))
        XCTAssertTrue(standingRule.contains("compact in place"))
        XCTAssertTrue(standingRule.contains("~/.claude/handovers/"))
    }

    func testSetupReadersAndWorkspacePrefill() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        var checks = 0
        func check(_ condition: Bool, _ message: String) {
            XCTAssertTrue(condition, message)
            checks += 1
        }
        func write(_ path: String, _ value: String) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try value.write(to: url, atomically: true, encoding: .utf8)
        }
        let config = ".claude/command-centre.json"
        check(!SetupStatus.readFiles(home: home).seatsReady, "Empty HOME")
        try write(config, "invalid")
        check(SetupStatus.seatIDs(home: home).isEmpty, "Malformed config")
        try write(config, #"{"chiefOfStaffSessionId":"local_team","commandCentreSessionId":"router"}"#)
        let root = "Library/Application Support/Claude/claude-code-sessions"
        try write("\(root)/account-a/scope/local_team.json", "{}")
        check(SetupStatus.readFiles(home: home).orchestratorExists, "One existing Orchestrator routes internally")
        check(!SetupStatus.readFiles(home: home).seatsReady, "Missing router")
        try write("\(root)/account-b/other/router.json", "{}")
        check(SetupStatus.readFiles(home: home).seatsReady, "Discover both seats across accounts")
        try write(config, #"{"chiefOfStaffSessionId":"local_team","commandCentreSessionId":"local_team"}"#)
        check(!SetupStatus.readFiles(home: home).seatsReady, "Seats must be distinct")
        try write(config, #"{"chiefOfStaffSessionId":"local_team","commandCentreSessionId":"router"}"#)
        check(!SetupStatus.readFiles(home: home).hooksAndSkillsReady, "Missing integration")
        try write(".claude/settings.json", #"{"hooks":{"Stop":"skills/pulsar/scripts/stop-hook.sh","SubagentStart":"skills/pulsar/scripts/subagent-start.sh"}}"#)
        for skill in ["pulsar", "orbit-team", "orbit-workspace"] {
            try write(".claude/skills/\(skill)/SKILL.md", "name: \(skill)")
        }
        let installer = ClaudeIntegrationInstaller(claudeDir: home.appendingPathComponent(".claude"))
        for name in ["pulsar-spawn", "pulsar-events", "pulsar-events.py", "pulsar-needs", "spawn-guard.sh"] {
            try write(".claude/skills/pulsar/scripts/" + name, "#!/bin/sh\n")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent(".claude/skills/pulsar/scripts/" + name).path)
        }
        try FileManager.default.createDirectory(at: installer.spawnLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: installer.spawnLink.path, withDestinationPath: installer.spawnExecutable.path)
        try FileManager.default.createSymbolicLink(atPath: installer.needsLink.path, withDestinationPath: installer.needsExecutable.path)
        try FileManager.default.createSymbolicLink(atPath: installer.eventsLink.path, withDestinationPath: installer.eventsExecutable.path)
        let settings = ["hooks": ["Stop": "skills/pulsar/scripts/stop-hook.sh",
            "SubagentStart": "skills/pulsar/scripts/subagent-start.sh",
            "PreToolUse": [["matcher": "Bash", "hooks": [["type": "command",
                "command": home.appendingPathComponent(".claude/skills/pulsar/scripts/spawn-guard.sh").path]]]]] as [String: Any]]
        try JSONSerialization.data(withJSONObject: settings).write(to: home.appendingPathComponent(".claude/settings.json"))
        check(SetupStatus.readFiles(home: home).hooksAndSkillsReady, "Read installed hooks, launcher and skills")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/skills/orbit-team/SKILL.md"))
        check(!SetupStatus.readFiles(home: home).hooksAndSkillsReady, "Missing team skill")
        try write(".claude/skills/orbit-team/SKILL.md", "name: orbit-team")
        func read(_ authorization: UNAuthorizationStatus, installed: Bool = false,
                  available: Bool = false, signedIn: Bool = true) async -> SetupStatus {
            var status = await SetupStatus.read(home: home, claudeAppFound: true, claudeCLIFound: true, claudeLoggedIn: true,
                pluginInstalled: { await Task.yield(); return installed }, pluginAvailable: { available },
                notifications: { await Task.yield(); return authorization }, microphone: { true },
                team: { await Task.yield(); return signedIn },
                slack: { await Task.yield(); return signedIn })
            status.voiceReady = true
            return status
        }
        let provisional = await read(.provisional)
        check(provisional.notificationsGranted, "Provisional notification permission counts")
        check(provisional.microphoneGranted, "Microphone authorization counts without a toggle")
        check(provisional.teamSignedIn && provisional.slackSignedIn, "Await both fake cookie readers")
        check(provisional.plugin == .unavailable && provisional.requiredDone, "Unavailable plugin does not block")
        let authorized = await read(.authorized, installed: true)
        check(authorized.notificationsGranted && authorized.plugin == .installed, "Installed plugin wins over unavailable source")
        let missing = await read(.denied, available: true)
        check(!missing.notificationsGranted && !missing.requiredDone, "Available missing plugin blocks")
        let signedOut = await read(.notDetermined, signedIn: false)
        check(!signedOut.teamSignedIn && !signedOut.slackSignedIn && !signedOut.requiredDone, "Read signed-out cookies")
        var optional = provisional
        optional.notificationsGranted = false
        optional.microphoneGranted = false
        optional.slackSignedIn = false
        check(optional.requiredDone, "Optional checks never block launch")
        var missingClaude = provisional
        missingClaude.claudeCLIFound = false
        check(!missingClaude.requiredDone, "CLI is required")
        missingClaude.claudeCLIFound = true
        missingClaude.claudeAppFound = false
        check(missingClaude.requiredDone, "Signed-in standalone CLI is sufficient")
        missingClaude.claudeLoggedIn = false
        check(!missingClaude.requiredDone, "Login is required even with an installed CLI")
        let prompt = ClaudeAddOns.workspacePrefill(home: home, sections: ["Research & design", "📚"])
        check(!prompt.hasPrefix("/") && prompt.hasPrefix("Set up my Orbit workspace using the orbit-workspace skill."), "Plain-word prompt")
        check(prompt.contains("local_team") && prompt.contains("router") && prompt.contains("Research & design"), "Include only discovered context")
        let url = ClaudeAddOns.workspaceURL(prompt: prompt)!
        check(url.absoluteString.hasPrefix("claude://code/new?q=") && !url.absoluteString.contains(" ") && url.absoluteString.contains("%26"), "URL-encode query")
        check(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == prompt, "Query round-trip")
        print("SetupStatus tests: \(checks) checks passed")
    }

    func testStaleInstalledSkillFilesAreCountedUntilSetupRefreshesThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appendingPathComponent("payload"), claude = root.appendingPathComponent(".claude")
        let installed = claude.appendingPathComponent("skills/pulsar")
        for dir in [payload.appendingPathComponent("scripts"), installed.appendingPathComponent("scripts")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let installer = ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: payload)
        XCTAssertEqual(ClaudeIntegrationInstaller(claudeDir: root.appendingPathComponent("none"), payloadDir: payload).staleSkillFileCount(), 0)
        // Mirror every shipped file, then make the installed say.sh an older copy.
        for name in ["SKILL.md", "CANON.md", "ORCHESTRATOR.md", "voices.json"] {
            try Data(name.utf8).write(to: payload.appendingPathComponent(name))
            try Data(name.utf8).write(to: installed.appendingPathComponent(name))
        }
        for name in ["pulsar-routing.py", "pulsar-worker.py", "codex_bridge.sh", "pulsar-spawn", "pulsar-events", "pulsar-events.py", "pulsar-needs", "spawn-guard.sh", "pulsar-permissions", "pulsar-permissions.py", "pulsar-layout", "pulsar-layout.py", "say.sh", "session-start-voice.sh", "stop-hook.sh", "live-hook.sh", "codex.sh", "chime.sh", "turn-start.sh", "statusline.sh", "usage-record.sh", "statusline-usage.sh",
                     "subagent-start.sh", "subagent-stop.sh", "runtime-python.sh", "session-ref.sh", "cast-data.py", "propose-brain-edit.py", "uninstall-hooks.sh",
                     "intelligent-delegation-primer.sh", "subagent-delegation-primer.sh"] {
            try Data(name.utf8).write(to: payload.appendingPathComponent("scripts/\(name)"))
            try Data(name.utf8).write(to: installed.appendingPathComponent("scripts/\(name)"))
        }
        try Data(contentsOf: PulsarResources.url(forResource: "cast", withExtension: "json")!).write(to: installed.appendingPathComponent("cast.json"))
        XCTAssertEqual(installer.staleSkillFileCount(), 0)
        try Data("old say.sh".utf8).write(to: installed.appendingPathComponent("scripts/say.sh"))
        XCTAssertEqual(installer.staleSkillFileCount(), 1)
    }

    /// The Orchestrator rules ship in the app and Setup installs them beside the pulsar
    /// skill, byte-identical to the repo copy that the SessionStart hook points at.
    func testInstalledOrchestratorRulesMatchRepoCopy() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent() // Tests
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let payload = repo.appendingPathComponent("macos/Pulsar/Sources/Resources/claude-integration")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let installer = ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: payload)
        try installer.install()
        let installed = try Data(contentsOf: claude.appendingPathComponent("skills/pulsar/ORCHESTRATOR.md"))
        let source = try Data(contentsOf: repo.appendingPathComponent("ORCHESTRATOR.md"))
        XCTAssertEqual(installed, source, "Installed ORCHESTRATOR.md drifted from the repo copy")
        XCTAssertTrue(String(decoding: source, as: UTF8.self).contains("\nVersion: "), "ORCHESTRATOR.md needs a Version line")
        XCTAssertEqual(installer.staleSkillFileCount(), 0)
        let hook = try String(contentsOf: claude.appendingPathComponent("skills/pulsar/scripts/session-start-voice.sh"), encoding: .utf8)
        XCTAssertTrue(hook.contains("ORCHESTRATOR.md"), "SessionStart hook must point the Orchestrator at its rules")
        for text in [hook, String(decoding: installed, as: UTF8.self),
                     try String(contentsOf: claude.appendingPathComponent("skills/orbit-spawn/SKILL.md")),
                     try String(contentsOf: claude.appendingPathComponent("skills/orbit-delegation/SKILL.md"))] {
            XCTAssertTrue(text.lowercased().contains("sub-agent-first"))
            XCTAssertTrue(text.contains("Agent tool"))
            XCTAssertTrue(text.contains("worktree isolation"))
            XCTAssertTrue(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains("Never start_session over Remote Control"))
        }
    }
}
