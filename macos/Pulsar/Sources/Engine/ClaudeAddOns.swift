import AppKit
import Foundation

/// The two Claude add-ons the Command Centre's setup installs besides hooks:
/// the "Pulsar: Chief of Staff" plugin (through Claude's own plugin CLI, never by
/// editing Claude's files) and the one-time workspace starter skill.
enum ClaudeAddOns {

    // MARK: - Claude CLI

    static func claudeCLI(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        ClaudeCLIResolver(home: home).resolve()
    }

    struct CLIResult { let status: Int32; let output: String }

    /// Run the CLI with `args`, off the main thread, with a timeout.
    static func run(_ args: [String], home: URL? = nil, timeout: TimeInterval = 120) async -> CLIResult {
        guard let cli = claudeCLI(home: home ?? FileManager.default.homeDirectoryForCurrentUser) else {
            return CLIResult(status: 127, output: "Claude Code isn't installed yet.")
        }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = cli
                p.arguments = args
                var env = ProcessInfo.processInfo.environment
                if let home { env["HOME"] = home.path }
                p.environment = env
                p.currentDirectoryURL = FileManager.default.temporaryDirectory
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                do { try p.run() } catch {
                    cont.resume(returning: CLIResult(status: 126, output: error.localizedDescription)); return
                }
                let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                killer.cancel()
                cont.resume(returning: CLIResult(status: p.terminationStatus,
                                                 output: String(data: data, encoding: .utf8) ?? ""))
            }
        }
    }

    // MARK: - Pulsar: Chief of Staff plugin

    static let pluginName = "pulsar-chief-of-staff"
    static let pluginRef = "pulsar-chief-of-staff@pulsar-chief-of-staff"

    static var bundledPlugin: URL? {
        let roots = [Bundle.main.resourceURL, Bundle.module.resourceURL].compactMap { $0 }
        return roots.map { $0.appendingPathComponent("claude-integration/plugin", isDirectory: true) }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(".claude-plugin/marketplace.json").path) }
    }

    static var pluginSource: String {
        if let bundledPlugin { return bundledPlugin.path }
        let raw = (try? Data(contentsOf: CommandCentreConfig.url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (raw?["commandCentrePluginSource"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func pluginSourceAvailable() async -> Bool {
        let source = pluginSource
        guard !source.isEmpty else { return false }
        if source.hasPrefix("/") {
            return FileManager.default.fileExists(atPath: URL(fileURLWithPath: source)
                .appendingPathComponent(".claude-plugin/marketplace.json").path)
        }
        guard source.split(separator: "/").count == 2,
              let url = URL(string: "https://github.com/" + source) else { return false }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        do {
            let (_, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { return false }
            return (200..<400).contains(response.statusCode)
        } catch { return false }
    }

    static func isPluginInstalled() async -> Bool {
        let r = await run(["plugin", "list"], timeout: 30)
        return r.status == 0 && r.output.contains(pluginRef)
    }

    /// Add the marketplace (no-op if already added) and install the plugin.
    static func installPlugin() async -> (ok: Bool, message: String) {
        guard await pluginSourceAvailable() else {
            return (false, "Plugin source is missing or unreachable (including GitHub 404). Use a build with the bundled plugin, or set commandCentrePluginSource in ~/.claude/command-centre.json to an accessible marketplace path or owner/repo.")
        }
        let add = await run(["plugin", "marketplace", "add", pluginSource])
        let addOK = add.status == 0 || add.output.localizedCaseInsensitiveContains("already")
        guard addOK else {
            return (false, "Couldn't reach the plugin's source (\(pluginSource)). "
                    + firstLine(add.output, fallback: "The repository may not be public yet."))
        }
        let inst = await run(["plugin", "install", pluginRef])
        if inst.status == 0 || inst.output.localizedCaseInsensitiveContains("already") {
            markManifest { $0.commandCentrePlugin = true }
            return (true, "Installed. Run /reload-plugins in Claude, or start a new session.")
        }
        return (false, firstLine(inst.output, fallback: "Claude couldn't install the plugin."))
    }

    static func uninstallPlugin() async -> (ok: Bool, message: String) {
        let r = await run(["plugin", "uninstall", pluginRef])
        markManifest { $0.commandCentrePlugin = false }
        return (r.status == 0, r.status == 0 ? "Removed." : firstLine(r.output, fallback: "Claude couldn't remove the plugin."))
    }

    // MARK: - Workspace starter skill

    static func workspacePrefill(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                 sections: [String], replacing seat: SetupStatus.Seat? = nil) -> String {
        var lines = ["Set up my Orbit workspace using the orbit-workspace skill."]
        let ids = SetupStatus.seatIDs(home: home)
        for key in ["chiefOfStaffSessionId", "commandCentreSessionId"] {
            if let id = ids[key] { lines.append("Existing \(key): \(id)") }
        }
        if let seat {
            lines.append("Create only the missing \(seat.title) seat (\(seat.rawValue)). Reuse the other seat; do not create or replace it. Never reuse a retiredSessionIds session as a seat.")
        }
        lines.append("Configured seats are permanent. Never rotate or replace them; compact in place and keep durable state under ~/.claude/handovers/.")
        if !sections.isEmpty { lines.append("Existing sidebar sections: " + sections.joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }

    static func workspaceURL(prompt: String) -> URL? {
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "code"
        components.path = "/new"
        components.queryItems = [URLQueryItem(name: "q", value: prompt)]
        return components.url
    }

    static let workspaceSkillName = "orbit-workspace"

    static func workspaceSkillDir(claudeDir: URL = defaultClaudeDir) -> URL {
        claudeDir.appendingPathComponent("skills/\(workspaceSkillName)", isDirectory: true)
    }

    static var defaultClaudeDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }

    static func isWorkspaceSkillInstalled(claudeDir: URL = defaultClaudeDir) -> Bool {
        let f = workspaceSkillDir(claudeDir: claudeDir).appendingPathComponent("SKILL.md")
        return ((try? String(contentsOf: f, encoding: .utf8)) ?? "").contains("name: \(workspaceSkillName)")
    }

    /// Write the skill. Refuses to overwrite a same-named skill Pulsar didn't write.
    static func installWorkspaceSkill(claudeDir: URL = defaultClaudeDir) throws {
        try writeWorkspaceSkill(claudeDir: claudeDir)
        ClaudeIntegrationInstaller(claudeDir: claudeDir, payloadDir: nil).migrateLegacySkills()
    }

    /// The write alone, for the rename migration (which must not recurse into itself).
    static func writeWorkspaceSkill(claudeDir: URL = defaultClaudeDir) throws {
        let dir = workspaceSkillDir(claudeDir: claudeDir)
        let f = dir.appendingPathComponent("SKILL.md")
        if FileManager.default.fileExists(atPath: f.path) && !isWorkspaceSkillInstalled(claudeDir: claudeDir) {
            throw NSError(domain: "Pulsar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "You already have a skill called \(workspaceSkillName); Orbit left it alone."])
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? String(contentsOf: f, encoding: .utf8)) != workspaceSkill {
            try workspaceSkill.write(to: f, atomically: true, encoding: .utf8)
        }
        markManifest(claudeDir: claudeDir) { $0.workspaceSkill = true }
    }

    static func uninstallWorkspaceSkill(claudeDir: URL = defaultClaudeDir) {
        if isWorkspaceSkillInstalled(claudeDir: claudeDir) {
            try? FileManager.default.removeItem(at: workspaceSkillDir(claudeDir: claudeDir))
        }
        // The pre-rename copy, when Pulsar wrote it.
        let legacy = claudeDir.appendingPathComponent("skills/pulsar-workspace", isDirectory: true)
        if ClaudeIntegrationInstaller.isOwnedLegacySkill(legacy, name: "pulsar-workspace") {
            try? FileManager.default.removeItem(at: legacy)
        }
        markManifest(claudeDir: claudeDir) { $0.workspaceSkill = false }
    }

    static let workspaceSkill = """
    ---
    name: orbit-workspace
    description: Set up the two Orbit seats and optional work areas using Claude desktop tools. Use for /orbit-workspace (formerly /pulsar-workspace) or a request to set up the Orbit workspace.
    ---

    # Set up the Orbit workspace

    Open stays in Pulsar; the arrow icon is the only way out to the Claude app.
    Chat and Accept fill the Pulsar composer for review, never send.
    First-run seat creation opens Claude once.

    Discover the available desktop session and sidebar tools, loading deferred tools
    before use. Never assume session ids, accounts, Slack workspaces or identity
    provider hosts. Never edit Claude desktop's own configuration files.

    1. Discover the current session and existing sessions and sections. Read
       `~/.claude/command-centre.json` if present; invalid JSON must be repaired
       with the user, never replaced. Validate any configured seat ids against
       actual sessions. Once `chiefOfStaffSessionId` or `commandCentreSessionId`
       points at an existing session, that seat is permanent. Never rotate or
       replace it. When context fills, compact in place (auto-summary or `/compact`)
       and keep durable state in handover files under `~/.claude/handovers/`.
       Never create a replacement seat for context limits or a missing session
       file. Only the user's confirmed Replace Pulsar… or Replace Command
       Centre… action in Pulsar Settings may retire a configured seat and clear
       its key for replacement. Pulsar's own daily seat rotation may also replace
       the Orchestrator seat; the app does that, never a session. Never reuse
       `retiredSessionIds` as seats.
       Reuse existing seats; if multiple candidates exist, ask.
    Session titles are plain words, with no emoji or emoji prefixes.

    2. Create or reuse a section named "🛰️". Reuse configured seats; create
       sessions only for unconfigured seats. Keep two DISTINCT Code sessions
       in it, both UNPINNED (use the desktop sidebar/session tools):
       - "Pulsar": the user's voice and front door. It talks with the user
         and delegates routing to Command Centre. An existing seat titled
         "Orchestrator" is the same seat: reuse it, never create a second one.
       - "Command Centre": the router for work and agents.
       If the request limits setup to one seat, create only that seat. This setup
       session may become the Pulsar seat only if its key is absent, the request
       allows creating it, and this session is not already the router.
       Move both seats into the section and explicitly unpin them.
    3. In the Pulsar seat, use the desktop session tool `set_remote_control`
       on ITSELF to turn Remote Control on. If running in another seat, ask the
       Pulsar seat to do this and confirm the result. Do not claim success
       if the tool is unavailable or fails; explain the fix and allow a retry.
    4. Discover both actual desktop host session ids, preserving any `local_`
       prefix. Confirm their session records exist under
       `~/Library/Application Support/Claude/claude-code-sessions/` (discover the
       account and organization directories). Re-read the latest
       `~/.claude/command-centre.json`, merge `chiefOfStaffSessionId` (Pulsar)
       and `commandCentreSessionId` (Command Centre), preserve ALL other keys,
       and write atomically. Never change a configured seat id. If it changed
       during setup, reuse the latest configured seat instead. Create a new
       object only if the file is absent.
    5. Ask which additional work areas the user wants as sidebar sections; "none
       for now" is valid. Never invent their team, company or areas. Create only
       missing sections with their exact names; offer lead sessions optionally.
    6. Report the two seats, Remote Control outcome, and any fix needed. Ask the
       user to return to Pulsar; connection checks run automatically. Re-running repairs or
       adds only what is missing; never duplicate the seats.
    Drone speech prompt data (insert the matching full block in every drone seat or spawn prompt):
    \(DroneRegistry.drones.filter { $0.category != "pulsar" }.map { $0.name + "\n" + DroneRegistry.personalityPrompt(for: $0.category) }.joined(separator: "\n\n"))

    7. Give both seats this standing rule (state it in each seat once, so it
       stays in their context): your seat is permanent. Never rotate or create
       a replacement seat. When context fills, compact in place (auto-summary or
       `/compact`) and keep durable state in handover files under
       `~/.claude/handovers/`. Only Pulsar can retire your seat: a confirmed
       replacement in Pulsar Settings, or its daily Orchestrator seat rotation
       (the Seat rotation section of ORCHESTRATOR.md). Every session either seat starts is detached
       from it (the session detach tool) and filed into its work section (the
       sidebar move tool) in the same turn it is started, and reports back
       through the Command Centre. Pick the section from the user's own
       sidebar sections by the work's area; never invent or hardcode a name.
       If no section fits, file it under "🛰️" and say so. Nothing stays nested
       under a seat.

    8. Sub-agent-first: delegate as your own sub-agents with the Agent tool, using
       worktree isolation when work ends in a branch or PR. Keep previews,
       questions and results in the Pulsar chat. Never tell the user to go
       to another session to type, approve or check anything. Live outward steps
       (sends, CRM writes) happen in the Pulsar seat's own session on the user
       direct ask there. Only use pulsar-spawn for a long-lived owner the user
       approves once, such as a build or all-day campaign. To start a session,
       always use ~/.claude/skills/pulsar/scripts/pulsar-spawn with --name,
       --mission, --cwd, --worktree yes|no, --brief-file, --parent and --task-kind.
       Never start_session over Remote Control, never a raw claude -p or --bg.
       A start_session refusal points to pulsar-spawn. Brief contents are passed
       inline in the first work prompt. Starts are immediate by default; only
       Advanced “Ask before starting new sessions” enables the approval card.
       Provider health, routing, permissions, brief size, accounts and the cap
       still guard launches; queued requests show their reason. Never bypass
       permissions or credentials. Check interrupted launches before retrying.
       Fan-out by default: triage with the built-in `intelligent-delegation`
       skill (7 questions: scope, context, fresh window, parallelism, large
       surface, model fit, nesting; any of the first four yes means delegate).
       Working serially on divisible work needs a stated reason. Brief with the
       `subagent-brief` skill: every brief carries a NESTING line ("NESTING:
       none" or "NESTING: you may start up to N agents, 1 layer below you"), and
       children hand back file paths plus a one-line headline, not file dumps.
       A long work session hands off to a fresh session instead of bloating.
       The permanent-seat rule above still applies.

    9. Give the Pulsar seat its work log: Pulsar's Missions shows only
       `~/.claude/pulsar/work-log.json`, and the Pulsar seat writes it. Tell the
       seat to read `~/.claude/skills/pulsar/ORCHESTRATOR.md` now, write the first
       log with the §5 rules (an empty `rows` list is fine), and start the one
       recurring check-in in §7, about every 30 minutes, in its own session. Confirm
       the file exists before reporting setup done; if the check-in could not
       start, say so.
    """

    // MARK: - Helpers

    private static func firstLine(_ s: String, fallback: String) -> String {
        s.split(whereSeparator: \.isNewline).map(String.init).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix(200)) } ?? fallback
    }

    private static func markManifest(claudeDir: URL = defaultClaudeDir, _ f: (inout SetupManifest) -> Void) {
        var m = SetupManifest.load(claudeDir: claudeDir) ?? SetupManifest()
        f(&m)
        m.save(claudeDir: claudeDir)
    }
}
