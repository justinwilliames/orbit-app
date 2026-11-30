import AppKit
import Foundation

/// The two Claude add-ons the Command Centre's setup installs besides hooks:
/// the "Pulsar: Chief of Staff" plugin (through Claude's own plugin CLI, never by
/// editing Claude's files) and the one-time workspace starter skill.
enum ClaudeAddOns {

    // MARK: - Claude CLI

    /// The `claude` CLI: the one Claude desktop ships (newest version), else a
    /// user-installed one. nil when neither exists.
    static func claudeCLI(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let fm = FileManager.default
        let base = home.appendingPathComponent("Library/Application Support/Claude/claude-code")
        var best: (URL, Date)?
        for v in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] {
            for b in (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent(v).path)) ?? [] {
                let c = base.appendingPathComponent("\(v)/\(b)/claude.app/Contents/MacOS/claude")
                guard fm.isExecutableFile(atPath: c.path) else { continue }
                let m = (try? fm.attributesOfItem(atPath: c.path)[.modificationDate] as? Date) ?? .distantPast
                if best == nil || m > best!.1 { best = (c, m) }
            }
        }
        if let best { return best.0 }
        for p in [".local/bin/claude", ".claude/local/claude"] {
            let u = home.appendingPathComponent(p)
            if fm.isExecutableFile(atPath: u.path) { return u }
        }
        for p in ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"] where fm.isExecutableFile(atPath: p) {
            return URL(fileURLWithPath: p)
        }
        return nil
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

    /// Where the plugin comes from. `commandCentrePluginSource` in
    /// ~/.claude/command-centre.json overrides it (a local path or owner/repo).
    static var pluginSource: String {
        let raw = (try? Data(contentsOf: CommandCentreConfig.url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (raw?["commandCentrePluginSource"] as? String) ?? "justinwilliames/pulsar-chief-of-staff"
    }

    static func isPluginInstalled() async -> Bool {
        let r = await run(["plugin", "list"], timeout: 30)
        return r.status == 0 && r.output.contains(pluginRef)
    }

    /// Add the marketplace (no-op if already added) and install the plugin.
    static func installPlugin() async -> (ok: Bool, message: String) {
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

    static let workspaceSkillName = "pulsar-workspace"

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
        let dir = workspaceSkillDir(claudeDir: claudeDir)
        let f = dir.appendingPathComponent("SKILL.md")
        if FileManager.default.fileExists(atPath: f.path) && !isWorkspaceSkillInstalled(claudeDir: claudeDir) {
            throw NSError(domain: "Pulsar", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "You already have a skill called \(workspaceSkillName); Pulsar left it alone."])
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
        markManifest(claudeDir: claudeDir) { $0.workspaceSkill = false }
    }

    /// The one-time skill. Generic for any user and any kind of work; it only
    /// uses the Claude desktop app's own session and sidebar tools, so it keeps
    /// working when Claude updates (no hand-edited app config).
    static let workspaceSkill = """
    ---
    name: pulsar-workspace
    description: One-time setup for Pulsar's Command Centre. Makes this session the pinned Chief of Staff, asks the user which areas of work they want, and creates a sidebar section for each (plus an optional lead session per area). Use when the user runs /pulsar-workspace or asks to set up their Pulsar workspace.
    ---

    # Set up the Pulsar workspace

    The only structure Pulsar needs is one pinned **Chief of Staff** session. Everything
    else is the user's choice. Never assume their areas, team or company.

    Use only the Claude desktop app's own tools (session, sidebar and window tools).
    Never edit the Claude app's configuration files by hand. If a tool you need is
    only listed as deferred, load it first.

    1. **Chief of Staff.** Make this session the Chief of Staff:
       - Rename it "🧭 Chief of Staff" (the session title tool).
       - Pin it in the sidebar (the sidebar pin tool).
       - Record its id so Pulsar finds it: read `~/.claude/command-centre.json` if it
         exists, set `chiefOfStaffSessionId` to this session's id (the
         `CLAUDE_CODE_HOST_SESSION_ID` environment variable, keeping its `local_`
         prefix), keep every other key, and write it back.
       If the user already has a different session they want as Chief of Staff, ask
       and use that one instead.
    2. **Areas.** Ask the user, in one short question, which areas of work they want
       as sidebar sections (for example the teams, clients, products or projects they
       look after). Offer "none for now" as a valid answer. Do not suggest a set of
       your own.
    3. **Sections.** Create one sidebar section per area with the sidebar section tool,
       using the user's exact names. Skip any that already exist.
    4. **Lead sessions (optional).** Ask once whether they want a lead session started
       in each area. If yes, start each one with a one-line brief naming its area, and
       move it into that area's section.
    5. **Report** in two or three sentences: what was created, and that Pulsar's
       Command Centre (menu bar → Open Command Centre) now shows it.

    Running this again only adds what is missing.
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
