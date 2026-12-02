import AppKit
import AVFoundation
import UserNotifications

struct SetupStatus {
    enum Seat: String, CaseIterable, Identifiable {
        case orchestrator = "chiefOfStaffSessionId"
        case commandCentre = "commandCentreSessionId"

        var id: String { rawValue }
        var title: String { self == .orchestrator ? "Orchestrator" : "Command Centre" }
    }

    enum WorkspaceSetup: Equatable {
        case reuse(String), create, missingSession
    }

    static func workspaceSetup(home: URL, replacing seat: Seat? = nil) -> WorkspaceSetup {
        if UISnapshotMode.enabled { return .create }
        let config = home.appendingPathComponent(".claude/command-centre.json")
        if FileManager.default.fileExists(atPath: config.path) {
            guard let data = try? Data(contentsOf: config),
                  (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return .missingSession }
        }
        let ids = seatIDs(home: home)
        if let seat, ids[seat.rawValue] == nil { return .create }
        let found = sessionIDs(home: home)
        for seat in Seat.allCases {
            if let id = ids[seat.rawValue], found.contains(id) { return .reuse(id) }
        }
        return ids.isEmpty ? .create : .missingSession
    }

    static func replacing(_ seat: Seat, in data: Data) throws -> Data {
        guard var raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              raw["retiredSessionIds"] == nil || raw["retiredSessionIds"] is [String] else {
            throw NSError(domain: "Pulsar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Repair command-centre.json before replacing a seat."])
        }
        if let id = raw[seat.rawValue] as? String, !id.isEmpty {
            var retired = raw["retiredSessionIds"] as? [String] ?? []
            if !retired.contains(id) { retired.append(id) }
            raw["retiredSessionIds"] = retired
        }
        raw.removeValue(forKey: seat.rawValue)
        return try JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted, .sortedKeys])
    }

    enum PluginState { case installed, missing, unavailable }

    var voiceReady = false
    var claudeAppFound = false
    var claudeCLIFound = false
    var claudeLoggedIn = false
    var orchestratorExists = false
    var seatsReady = false
    var hooksAndSkillsReady = false
    /// Installed Pulsar skill files that differ from this build's; setup refreshes them.
    var staleSkillFiles = 0
    var plugin: PluginState = .missing
    var notificationsGranted = false
    var microphoneGranted = false
    var teamSignedIn = false
    var slackSignedIn = false

    var claudeReady: Bool { claudeCLIFound && claudeLoggedIn }
    var integrationReady: Bool { hooksAndSkillsReady && plugin != .missing }
    var requiredDone: Bool { claudeReady && seatsReady && integrationReady && voiceReady && teamSignedIn }

    /// Supplied only by the opt-in XCTest harness; no CLI, cookies or permission probes.
    @MainActor static var snapshotValue = SetupStatus()

    @MainActor
    static func read(slack: SlackWebModel? = nil) async -> SetupStatus {
        if UISnapshotMode.enabled { return snapshotValue }
        let slack = slack ?? SlackWebModel()
        var status = await read(home: FileManager.default.homeDirectoryForCurrentUser,
            claudeAppFound: NSWorkspace.shared.urlForApplication(withBundleIdentifier: ClaudeApp.bundleID) != nil,
            claudeCLIFound: ClaudeConnection.shared.status.path != nil,
            claudeLoggedIn: ClaudeConnection.shared.connected,
            pluginInstalled: { await ClaudeAddOns.isPluginInstalled() },
            pluginAvailable: {
                if ClaudeAddOns.bundledPlugin != nil { return true }
                return await ClaudeAddOns.pluginSourceAvailable()
            },
            notifications: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
            microphone: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            team: { await ChiefOfStaffWebModel.shared.refreshSignIn(); return ChiefOfStaffWebModel.shared.signedIn },
            slack: { await slack.refreshSignIn(); return slack.signedIn })
        status.voiceReady = KokoroVoiceClient.isSupported && KokoroVoiceClient.isInstalled()
        return status
    }

    @MainActor
    static func read(home: URL, claudeAppFound: Bool, claudeCLIFound: Bool, claudeLoggedIn: Bool = false,
                     pluginInstalled: () async -> Bool, pluginAvailable: () async -> Bool,
                     notifications: () async -> UNAuthorizationStatus, microphone: () -> Bool,
                     team: () async -> Bool, slack: () async -> Bool) async -> SetupStatus {
        var status = readFiles(home: home)
        status.claudeAppFound = claudeAppFound
        status.claudeCLIFound = claudeCLIFound
        status.claudeLoggedIn = claudeLoggedIn
        if await pluginInstalled() { status.plugin = .installed }
        else { status.plugin = await pluginAvailable() ? .missing : .unavailable }
        let authorization = await notifications()
        status.notificationsGranted = authorization == .authorized || authorization == .provisional
        status.microphoneGranted = microphone()
        status.teamSignedIn = await team()
        status.slackSignedIn = await slack()
        return status
    }

    static func seatIDs(home: URL) -> [String: String] {
        if UISnapshotMode.enabled { return [:] }
        let config = home.appendingPathComponent(".claude/command-centre.json")
        guard let data = try? Data(contentsOf: config),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var ids: [String: String] = [:]
        for key in Seat.allCases.map(\.rawValue) {
            if let id = raw[key] as? String, !id.isEmpty { ids[key] = id }
        }
        return ids
    }

    private static func sessionIDs(home: URL) -> Set<String> {
        let fm = FileManager.default
        let root = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        var found = Set<String>()
        for account in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for scope in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                let files = (try? fm.contentsOfDirectory(at: scope, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
                found.formUnion(files.filter {
                    $0.pathExtension == "json" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }.map { $0.deletingPathExtension().lastPathComponent })
            }
        }
        return found
    }

    static func readFiles(home: URL) -> SetupStatus {
        var status = SetupStatus()
        let ids = seatIDs(home: home)
        let found = sessionIDs(home: home)
        let fm = FileManager.default
        if let team = ids["chiefOfStaffSessionId"] { status.orchestratorExists = found.contains(team) }
        if let team = ids["chiefOfStaffSessionId"], let router = ids["commandCentreSessionId"] {
            status.seatsReady = team != router && found.contains(team) && found.contains(router)
        }
        let claudeDir = home.appendingPathComponent(".claude")
        let installer = ClaudeIntegrationInstaller(claudeDir: claudeDir)
        status.staleSkillFiles = installer.staleSkillFileCount()
        status.hooksAndSkillsReady = installer.installedGroups().isSuperset(of: [.voice, .drones])
            && status.staleSkillFiles == 0
            && installer.spawnInstallationReady()
            && ClaudeAddOns.isWorkspaceSkillInstalled(claudeDir: claudeDir)
            && ["skills/pulsar/SKILL.md", "skills/pulsar-team/SKILL.md"].allSatisfy {
                fm.fileExists(atPath: claudeDir.appendingPathComponent($0).path)
            }
        return status
    }
}
