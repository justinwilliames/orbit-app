import XCTest
import UserNotifications
@testable import Pulsar

@MainActor
final class SetupStatusTests: XCTestCase {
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
        for skill in ["pulsar", "pulsar-team", "pulsar-workspace"] {
            try write(".claude/skills/\(skill)/SKILL.md", "name: \(skill)")
        }
        check(SetupStatus.readFiles(home: home).hooksAndSkillsReady, "Read installed hooks and skills")
        try FileManager.default.removeItem(at: home.appendingPathComponent(".claude/skills/pulsar-team/SKILL.md"))
        check(!SetupStatus.readFiles(home: home).hooksAndSkillsReady, "Missing team skill")
        try write(".claude/skills/pulsar-team/SKILL.md", "name: pulsar-team")
        func read(_ authorization: UNAuthorizationStatus, installed: Bool = false,
                  available: Bool = false, signedIn: Bool = true) async -> SetupStatus {
            await SetupStatus.read(home: home, claudeAppFound: true, claudeCLIFound: true,
                pluginInstalled: { await Task.yield(); return installed }, pluginAvailable: { available },
                notifications: { await Task.yield(); return authorization }, microphone: { true },
                team: { await Task.yield(); return signedIn },
                slack: { await Task.yield(); return signedIn })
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
        check(!missingClaude.requiredDone, "Desktop app is required")
        let prompt = ClaudeAddOns.workspacePrefill(home: home, sections: ["Research & design", "📚"])
        check(!prompt.hasPrefix("/") && prompt.hasPrefix("Set up my Pulsar workspace using the pulsar-workspace skill."), "Plain-word prompt")
        check(prompt.contains("local_team") && prompt.contains("router") && prompt.contains("Research & design"), "Include only discovered context")
        let url = ClaudeAddOns.workspaceURL(prompt: prompt)!
        check(url.absoluteString.hasPrefix("claude://code/new?q=") && !url.absoluteString.contains(" ") && url.absoluteString.contains("%26"), "URL-encode query")
        check(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == prompt, "Query round-trip")
        print("SetupStatus tests: \(checks) checks passed")
    }
}
