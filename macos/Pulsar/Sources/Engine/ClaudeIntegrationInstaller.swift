import Foundation

/// Installs Pulsar's Claude Code voice integration — the skill, the hooks, and
/// the `say.sh` CLI it leans on — into the user's `~/.claude`, for a user who
/// downloaded only the DMG and has neither the repo nor a shell script to run.
///
/// Everything ships inside the app bundle (Contents/Resources/claude-integration,
/// populated by build-pulsar-app.sh). This type copies those files into a
/// stable location under `~/.claude/skills/pulsar/` and wires the hooks into
/// `~/.claude/settings.json`, mirroring the manual `scripts/install-hooks.sh`.
///
/// SAFETY IS PARAMOUNT — this edits the user's Claude config:
///   • The settings.json is BACKED UP (timestamped) before any write.
///   • The JSON is parsed and validated BEFORE and AFTER editing.
///   • Edits are IDEMPOTENT: an existing Pulsar hook is updated in place, never
///     duplicated, and no other hook or top-level key is ever touched.
///   • The write is ATOMIC (temp file in the same dir, then rename).
///   • Any failure aborts cleanly with a clear message and leaves the original
///     settings.json untouched.
final class ClaudeIntegrationInstaller {

    // MARK: - Result types

    struct InstallResult {
        let skillPath: String
        let scriptsPath: String
        let settingsPath: String
        let backupPath: String?
        /// Human-readable per-hook outcome, e.g. "Stop (voice): added".
        let hookOutcomes: [String]
    }

    struct UninstallResult {
        let settingsPath: String
        let backupPath: String?
        let skillRemoved: Bool
        /// Human-readable per-hook outcome, e.g. "Stop (voice): removed".
        let hookOutcomes: [String]
    }

    enum InstallError: LocalizedError {
        case claudeNotFound(String)
        case bundlePayloadMissing(String)
        case fileCopyFailed(String)
        case settingsUnreadable(String)
        case settingsInvalidJSON(String)
        case settingsWriteFailed(String)
        case validationFailed(String)

        var errorDescription: String? {
            switch self {
            case .claudeNotFound(let m),
                 .bundlePayloadMissing(let m),
                 .fileCopyFailed(let m),
                 .settingsUnreadable(let m),
                 .settingsInvalidJSON(let m),
                 .settingsWriteFailed(let m),
                 .validationFailed(let m):
                return m
            }
        }
    }

    // MARK: - Configuration

    /// The base `.claude` directory. Defaults to `~/.claude`; tests override it
    /// to a throwaway temp dir so the real config is never touched.
    let claudeDir: URL

    /// Where the bundled payload lives. Defaults to
    /// `Bundle.main.resourceURL/claude-integration`; tests point it at a fixture.
    let payloadDir: URL?

    init(claudeDir: URL? = nil, payloadDir: URL? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.claudeDir = claudeDir ?? Self.defaultClaudeDir(environment: environment)
        self.payloadDir = payloadDir
            ?? Bundle.main.resourceURL?
                .appendingPathComponent("claude-integration", isDirectory: true)
    }

    /// `CLAUDE_CONFIG_DIR` when it is set and is not one of Pulsar's own account
    /// folders (those share the main settings.json); otherwise `~/.claude`.
    static func defaultClaudeDir(environment: [String: String],
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty,
           !(configured.hasSuffix("/") ? configured : configured + "/").contains("/Pulsar/accounts/") {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath, isDirectory: true)
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }

    // Files that make up the payload. Kept in lockstep with
    // build-pulsar-app.sh's sync list.
    private static let scriptNames = [
        "pulsar-spawn", "pulsar-events", "pulsar-events.py", "pulsar-needs", "spawn-guard.sh", "pulsar-permissions", "pulsar-permissions.py", "pulsar-layout", "pulsar-layout.py",
        "pulsar-routing.py", "pulsar-worker.py", "codex_bridge.sh",
        "say.sh", "session-start-voice.sh", "stop-hook.sh", "live-hook.sh", "codex.sh",
        "chime.sh", "turn-start.sh", "statusline.sh", "usage-record.sh", "statusline-usage.sh",
        "subagent-start.sh", "subagent-stop.sh",
        "runtime-python.sh", "session-ref.sh", "cast-data.py", "propose-brain-edit.py",
        "intelligent-delegation-primer.sh", "subagent-delegation-primer.sh",
        // Shipped so a user who wants to reverse the wiring by hand has the
        // script locally (the in-app "Remove Pulsar" button is the primary path).
        "uninstall-hooks.sh",
    ]
    private static let rootFiles = ["SKILL.md", "CANON.md", "ORCHESTRATOR.md", "voices.json"]

    /// Markdown files in `<directory>/reference/`. A short core doc (ORCHESTRATOR.md, a
    /// SKILL.md) names each one and when to read it, so the detail stays out of context
    /// until it is needed. They install beside the doc that names them.
    static func referenceFiles(in directory: URL) -> [String] {
        let folder = directory.appendingPathComponent("reference", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".md") }.sorted()
    }

    /// (bundled, installed) pairs for every reference file in `source/reference/`.
    private func referencePairs(from source: URL, to dest: URL) -> [(URL, URL)] {
        Self.referenceFiles(in: source).map {
            (source.appendingPathComponent("reference/" + $0), dest.appendingPathComponent("reference/" + $0))
        }
    }

    /// Built-in skills that ship with the app. Each installs twice: a private copy
    /// at `skills/pulsar/builtin/<name>/` (the only copy the delegation primer reads)
    /// and a discoverable `skills/<name>/` unless the user already has their own
    /// skill of that name. Ownership of the discoverable copy is the marker line.
    static let builtInSkills = ["intelligent-delegation", "subagent-brief"]
    static let builtInMarker = "orbit-built-in"
    /// Sibling skills discovered one level below `~/.claude/skills`.
    static let siblingSkills = ["orbit-team", "orbit-spawn", "orbit-delegation"]
    /// Names the sibling skills shipped under before the Orbit rename, mapped to
    /// their new names. Install and update migrate owned folders; uninstall
    /// sweeps them. A folder is owned only when `isOwnedLegacySkill` says so.
    static let legacySkillNames = [
        "pulsar-team": "orbit-team", "pulsar-spawn": "orbit-spawn",
        "pulsar-delegation": "orbit-delegation", "pulsar-workspace": ClaudeAddOns.workspaceSkillName,
    ]
    /// Hooks that are part of core setup, wired whatever groups are chosen.
    static let delegationHookScripts: Set<String> = ["intelligent-delegation-primer.sh", "subagent-delegation-primer.sh"]

    // MARK: - Public entry

    @discardableResult
    func install() throws -> InstallResult {
        var eventOK = false
        defer { LocalEvents.shared.record("install.result", surface: "claude", props: ["ok": eventOK]) }
        LocalEvents.shared.record("install.start", surface: "setup")
        let fm = FileManager.default

        // (a) Claude Code must be present. We treat an existing ~/.claude as the
        //     signal. If it's absent, we do NOTHING and tell the user.
        guard fm.fileExists(atPath: claudeDir.path) else {
            throw InstallError.claudeNotFound(
                "Claude Code not found — install it first, then retry. "
                + "(Looked for \(claudeDir.path).)")
        }

        // The bundled payload must exist or there is nothing to install.
        guard let payloadDir, fm.fileExists(atPath: payloadDir.path) else {
            throw InstallError.bundlePayloadMissing(
                "Orbit's Claude integration files are missing from the app bundle. "
                + "Reinstall Orbit and try again.")
        }

        let skillDir = claudeDir
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("pulsar", isDirectory: true)
        let scriptsDir = skillDir.appendingPathComponent("scripts", isDirectory: true)

        // (b) + (c) Copy the skill + supporting files + scripts into place.
        try copyPayload(from: payloadDir, skillDir: skillDir, scriptsDir: scriptsDir)
        try installSpawnLink()
        try installNeedsLink()
        try installEventsLink()

        // (d) Wire the hooks into settings.json — backed up, idempotent, atomic.
        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        let wiring = try wireHooks(settingsPath: settingsPath, scriptsDir: scriptsDir)

        eventOK = true
        return InstallResult(
            skillPath: skillDir.path,
            scriptsPath: scriptsDir.path,
            settingsPath: settingsPath.path,
            backupPath: wiring.backupPath,
            hookOutcomes: wiring.outcomes)
    }

    /// Symmetric inverse of `install()`. Reuses the same timestamped-backup +
    /// validate + atomic-write machinery. Removes ONLY Pulsar-owned entries:
    ///   • the managed hooks (matched by the installed
    ///     `skills/pulsar/scripts/<name>` path suffix — same ownership check the
    ///     installer uses), leaving every other user hook intact;
    ///   • the `statusLine` IF it points at Pulsar's installed statusline.sh;
    ///   • the `~/.claude/skills/pulsar` payload dir (best-effort).
    /// Never touches a foreign hook, a custom statusLine, or any other top-level
    /// key. Safe to run when nothing is installed (all outcomes "not present").
    @discardableResult
    func uninstall() throws -> UninstallResult {
        LocalEvents.shared.record("install.uninstall", surface: "setup")
        let fm = FileManager.default

        guard fm.fileExists(atPath: claudeDir.path) else {
            throw InstallError.claudeNotFound(
                "Claude Code not found — nothing to remove. "
                + "(Looked for \(claudeDir.path).)")
        }

        let skillDir = claudeDir
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent("pulsar", isDirectory: true)

        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        let wiring = try unwireHooks(settingsPath: settingsPath)
        // Links Orbit made in its own account folders go too; the user's files never.
        _ = accountFolderSetup()?.undoAll()

        if (try? fm.destinationOfSymbolicLink(atPath: eventsLink.path)) == eventsExecutable.path {
            try? fm.removeItem(at: eventsLink)
        }
        if (try? fm.destinationOfSymbolicLink(atPath: needsLink.path)) == needsExecutable.path {
            try? fm.removeItem(at: needsLink)
        }
        if (try? fm.destinationOfSymbolicLink(atPath: spawnLink.path)) == spawnExecutable.path {
            try? fm.removeItem(at: spawnLink)
        }
        // Remove the installed payload dir (best-effort, non-fatal).
        var skillRemoved = false
        if fm.fileExists(atPath: skillDir.path) {
            do {
                try fm.removeItem(at: skillDir)
                skillRemoved = true
            } catch {
                skillRemoved = false   // leave it; hooks are already unwired
            }
        }

        // The sibling skills, same ownership discipline as install:
        // only remove a dir whose SKILL.md is ours. A user's hand-authored skill
        // of that name survives an uninstall untouched. Pre-rename folders go too.
        for name in Self.legacySkillNames.keys.sorted()
        where Self.isOwnedLegacySkill(claudeDir.appendingPathComponent("skills/" + name), name: name) {
            try? fm.removeItem(at: claudeDir.appendingPathComponent("skills/" + name))
        }
        for name in Self.siblingSkills {
            let directory = claudeDir.appendingPathComponent("skills/" + name)
            let body = (try? String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8)) ?? ""
            if body.contains("name: " + name) { try? fm.removeItem(at: directory) }
        }
        for name in Self.builtInSkills {
            let directory = claudeDir.appendingPathComponent("skills/" + name)
            let body = (try? String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8)) ?? ""
            if body.contains(Self.builtInMarker) { try? fm.removeItem(at: directory) }
        }

        // settings.json didn't exist before Pulsar and is empty again: remove it,
        // so the profile is exactly as it was.
        let manifest = SetupManifest.load(claudeDir: claudeDir)
        if manifest?.createdSettings == true,
           let left = try? loadSettings(settingsPath), left.isEmpty {
            try? fm.removeItem(at: settingsPath)
            // The safety backup only holds what Pulsar itself wrote.
            if let b = wiring.backupPath { try? fm.removeItem(atPath: b) }
        }
        let skillsDir = claudeDir.appendingPathComponent("skills")
        if manifest?.createdSkillsDir == true,
           ((try? fm.contentsOfDirectory(atPath: skillsDir.path)) ?? ["x"]).filter({ $0 != ".DS_Store" }).isEmpty {
            try? fm.removeItem(at: skillsDir)
        }
        SetupManifest.remove(claudeDir: claudeDir)

        return UninstallResult(
            settingsPath: settingsPath.path,
            backupPath: wiring.backupPath,
            skillRemoved: skillRemoved,
            hookOutcomes: wiring.outcomes)
    }

    // MARK: - File copy

    /// Files the last copy actually wrote (unchanged files are skipped).
    private var copiedFiles: [String] = []

    private func copyPayload(from payloadDir: URL, skillDir: URL, scriptsDir: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
            try refreshManagedDelegationRules(from: payloadDir)

            // Skill + CANON.md + voices.json sit at the skill root. say.sh resolves
            // REPO_ROOT as scripts/.., i.e. the skill root, where it looks for an
            // optional .env (absent → harmless) and where CANON/voices live for
            // parity with the repo layout.
            for name in Self.rootFiles {
                try copyReplacing(payloadDir.appendingPathComponent(name),
                                  to: skillDir.appendingPathComponent(name))
            }

            for (source, dest) in referencePairs(from: payloadDir, to: skillDir) {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try copyReplacing(source, to: dest)
            }

            try copyReplacing(PulsarResources.url(forResource: "cast", withExtension: "json")!,
                              to: skillDir.appendingPathComponent("cast.json"))

            // Scripts → skills/pulsar/scripts/, made executable. The hooks compute
            // SAY="$SCRIPT_DIR/say.sh", so co-locating all scripts keeps every
            // relative path resolving against the installed dir, never ~/code/...
            let execPerms: [FileAttributeKey: Any] = [.posixPermissions: 0o755]
            for name in Self.scriptNames {
                let dest = scriptsDir.appendingPathComponent(name)
                try copyReplacing(payloadDir.appendingPathComponent("scripts").appendingPathComponent(name),
                                  to: dest)
                try fm.setAttributes(execPerms, ofItemAtPath: dest.path)
            }

            let metadata = scriptsDir.appendingPathComponent("events-build.txt")
            let commit = Data(LocalEvents.build.utf8)
            if (try? Data(contentsOf: metadata)) != commit { try commit.write(to: metadata, options: .atomic) }

            // Retire the old advisory script as well as its hook registration.
            let retired = scriptsDir.appendingPathComponent("spawn-routing-hint.sh")
            if fm.fileExists(atPath: retired.path) { try fm.removeItem(at: retired) }

            // Sibling skills are discovered one level below ~/.claude/skills.
            // Preserve any directory whose SKILL.md is not Pulsar-owned.
            for name in Self.siblingSkills {
                let approved = claudeDir.appendingPathComponent("pulsar/delegation")
                let source = name == "orbit-delegation" && fm.fileExists(atPath: approved.appendingPathComponent("policy.json").path)
                    ? approved : payloadDir.appendingPathComponent("skills/" + name)
                guard fm.fileExists(atPath: source.path) else { continue }
                let dest = skillDir.deletingLastPathComponent().appendingPathComponent(name)
                let marker = dest.appendingPathComponent("SKILL.md")
                if fm.fileExists(atPath: dest.path) {
                    let existing = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
                    guard existing.contains("name: " + name) else { continue }
                }
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                try copyReplacing(source.appendingPathComponent("SKILL.md"), to: marker)
                let policy = source.appendingPathComponent("policy.json")
                if fm.fileExists(atPath: policy.path) {
                    try copyReplacing(policy, to: dest.appendingPathComponent("policy.json"))
                }
                // Reference files always come from the bundle: an approved delegation copy has none.
                for (reference, target) in referencePairs(from: payloadDir.appendingPathComponent("skills/" + name), to: dest) {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try copyReplacing(reference, to: target)
                }
                let sourceScripts = source.appendingPathComponent("scripts")
                for file in (try? fm.contentsOfDirectory(atPath: sourceScripts.path)) ?? [] where file.hasSuffix(".sh") {
                    let scripts = dest.appendingPathComponent("scripts")
                    try fm.createDirectory(at: scripts, withIntermediateDirectories: true)
                    let target = scripts.appendingPathComponent(file)
                    try copyReplacing(sourceScripts.appendingPathComponent(file), to: target)
                    try fm.setAttributes(execPerms, ofItemAtPath: target.path)
                }
            }

            for (source, dest) in builtInSkillPairs(payloadDir: payloadDir, skillDir: skillDir) {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try copyReplacing(source, to: dest)
            }

            migrateLegacySkills()

            // Drone context: the first-use questions cast-data.py adds to an empty
            // brain's brief. The user's own context lives in Application Support.
            let questions = payloadDir.appendingPathComponent("context/questions.json")
            if fm.fileExists(atPath: questions.path) {
                let dest = skillDir.appendingPathComponent("context", isDirectory: true)
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                try copyReplacing(questions, to: dest.appendingPathComponent("questions.json"))
            }

            // Drone toolkits: the declarations and each drone's skill pack, so
            // cast-data.py can add a toolkit's line to that drone's brief and the
            // drone can read its pack. Replaced whole, so a removed pack goes too.
            let toolkits = payloadDir.appendingPathComponent("toolkits", isDirectory: true)
            if fm.fileExists(atPath: toolkits.appendingPathComponent("toolkits.json").path) {
                let dest = skillDir.appendingPathComponent("toolkits", isDirectory: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.copyItem(at: toolkits, to: dest)
            }
        } catch let e as InstallError {
            throw e
        } catch {
            throw InstallError.fileCopyFailed(
                "Couldn't copy Orbit's integration files into \(skillDir.path): "
                + error.localizedDescription)
        }
    }

    /// Preserve approved routing tables while upgrading the mandatory interaction rule.
    private func refreshManagedDelegationRules(from payloadDir: URL) throws {
        let approved = claudeDir.appendingPathComponent("pulsar/delegation")
        // The approved copy predates the Orbit rename on older installs. It is the
        // source for skills/orbit-delegation, so its name line must follow.
        let managedSkill = approved.appendingPathComponent("SKILL.md")
        if let body = try? String(contentsOf: managedSkill, encoding: .utf8), body.contains("\nname: pulsar-delegation\n") {
            try body.replacingOccurrences(of: "\nname: pulsar-delegation\n", with: "\nname: orbit-delegation\n")
                .write(to: managedSkill, atomically: true, encoding: .utf8)
        }
        let policy = approved.appendingPathComponent("policy.json")
        guard FileManager.default.fileExists(atPath: policy.path),
              var existing = try JSONSerialization.jsonObject(with: Data(contentsOf: policy)) as? [String: Any],
              let bundled = try JSONSerialization.jsonObject(with: Data(contentsOf: payloadDir.appendingPathComponent("skills/orbit-delegation/policy.json"))) as? [String: Any]
        else { return }
        if !NSDictionary(dictionary: existing["delegation"] as? [String: Any] ?? [:])
            .isEqual(to: bundled["delegation"] as? [String: Any] ?? [:]) {
            existing["delegation"] = bundled["delegation"]
            try JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys])
                .write(to: policy, options: .atomic)
        }
        let skill = approved.appendingPathComponent("SKILL.md")
        if var body = try? String(contentsOf: skill, encoding: .utf8), !body.lowercased().contains("sub-agent-first") {
            let bundledSkill = try String(contentsOf: payloadDir.appendingPathComponent("skills/orbit-delegation/SKILL.md"), encoding: .utf8)
            if let start = bundledSkill.range(of: "Sub-agent-first:"),
               let end = bundledSkill.range(of: "\n\nThis is the public policy", range: start.lowerBound..<bundledSkill.endIndex) {
                body += "\n\n" + String(bundledSkill[start.lowerBound..<end.lowerBound]) + "\n"
                try body.write(to: skill, atomically: true, encoding: .utf8)
            }
        }
    }

    /// (bundled SKILL.md, installed SKILL.md) for every built-in skill copy this
    /// install owns: always the private copy, plus the discoverable copy when it is
    /// absent or carries the Orbit marker. A user's own skill of the same name is
    /// never overwritten.
    private func builtInSkillPairs(payloadDir: URL, skillDir: URL) -> [(URL, URL)] {
        let fm = FileManager.default
        var pairs: [(URL, URL)] = []
        for name in Self.builtInSkills {
            let source = payloadDir.appendingPathComponent("skills/\(name)/SKILL.md")
            guard fm.fileExists(atPath: source.path) else { continue }
            let bundled = source.deletingLastPathComponent()
            let builtin = skillDir.appendingPathComponent("builtin/\(name)", isDirectory: true)
            pairs.append((source, builtin.appendingPathComponent("SKILL.md")))
            pairs += referencePairs(from: bundled, to: builtin)
            let visible = skillDir.deletingLastPathComponent().appendingPathComponent("\(name)/SKILL.md")
            let existing = (try? String(contentsOf: visible, encoding: .utf8)) ?? ""
            if !fm.fileExists(atPath: visible.deletingLastPathComponent().path) || existing.contains(Self.builtInMarker) {
                pairs.append((source, visible))
                pairs += referencePairs(from: bundled, to: visible.deletingLastPathComponent())
            }
        }
        return pairs
    }

    /// Moves each owned pre-rename skill folder to `~/.pulsar/skill-backups/<stamp>/`
    /// once its Orbit-named replacement is in place and ours. A folder the user made
    /// (or added files to) is left alone, and so is a legacy folder whose new name
    /// is taken by the user's own skill, so the skill never vanishes.
    /// Best-effort: a failed move leaves the old folder where it was.
    @discardableResult
    func migrateLegacySkills(now: Date = Date()) -> [String] {
        let fm = FileManager.default
        let skills = claudeDir.appendingPathComponent("skills", isDirectory: true)
        let backupRoot = claudeDir.deletingLastPathComponent()
            .appendingPathComponent(".pulsar/skill-backups/\(Int(now.timeIntervalSince1970))", isDirectory: true)
        var moved: [String] = []
        for (old, new) in Self.legacySkillNames.sorted(by: { $0.key < $1.key }) {
            let legacy = skills.appendingPathComponent(old, isDirectory: true)
            guard Self.isOwnedLegacySkill(legacy, name: old) else { continue }
            if old == "pulsar-workspace", !ClaudeAddOns.isWorkspaceSkillInstalled(claudeDir: claudeDir) {
                // The workspace skill is written on request; carry the request over.
                guard (try? ClaudeAddOns.writeWorkspaceSkill(claudeDir: claudeDir)) != nil else { continue }
            }
            let replacement = (try? String(contentsOf: skills.appendingPathComponent(new + "/SKILL.md"), encoding: .utf8)) ?? ""
            guard replacement.contains("name: " + new) else { continue }
            guard fm.fileExists(atPath: legacy.path) else { moved.append(old); continue }
            do {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
                let backup = backupRoot.appendingPathComponent(old, isDirectory: true)
                if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
                try fm.moveItem(at: legacy, to: backup)
                moved.append(old)
            } catch {
                continue
            }
        }
        return moved
    }

    /// A pre-rename folder is Pulsar's only when its SKILL.md front matter declares
    /// exactly the old name and every entry is one the old installer could have
    /// written: SKILL.md, policy.json, scripts/*.sh and `.pulsar-bak.` copies.
    static func isOwnedLegacySkill(_ directory: URL, name: String) -> Bool {
        let fm = FileManager.default
        guard legacySkillNames[name] != nil,
              let body = try? String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8),
              body.hasPrefix("---\n"),
              body.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
                .prefix(while: { $0 != "---" }).contains(where: { $0 == "name: " + name })
        else { return false }
        func incidental(_ entry: String) -> Bool { entry == ".DS_Store" || entry.contains(".pulsar-bak.") }
        for entry in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] where !incidental(entry) {
            switch entry {
            case "SKILL.md", "policy.json":
                continue
            case "scripts" where name == "pulsar-team":
                let scripts = directory.appendingPathComponent("scripts")
                for file in (try? fm.contentsOfDirectory(atPath: scripts.path)) ?? []
                where !incidental(file) && !file.hasSuffix(".sh") { return false }
            default:
                return false
            }
        }
        return true
    }


    private func copyReplacing(_ src: URL, to dest: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else {
            throw InstallError.bundlePayloadMissing(
                "Missing bundled file: \(src.lastPathComponent)")
        }
        if fm.fileExists(atPath: dest.path) {
            if fm.contentsEqual(atPath: src.path, andPath: dest.path) { return }
            // A hand-edited installed file is never lost: move it aside first.
            let backup = URL(fileURLWithPath: dest.path + ".pulsar-bak.\(Int(Date().timeIntervalSince1970))")
            if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
            try fm.moveItem(at: dest, to: backup)
        }
        try fm.copyItem(at: src, to: dest)
        copiedFiles.append(dest.path)
    }

    /// The only convenience link we own. Never replace a file or another tool's link.
    var spawnLink: URL { claudeDir.deletingLastPathComponent().appendingPathComponent(".local/bin/pulsar-spawn") }
    var spawnExecutable: URL { claudeDir.appendingPathComponent("skills/pulsar/scripts/pulsar-spawn") }

    func spawnInstallationReady() -> Bool {
        guard let settings = try? loadSettings(claudeDir.appendingPathComponent("settings.json")),
              let hooks = settings["hooks"] as? [String: Any],
              let groups = hooks["PreToolUse"] as? [[String: Any]],
              groups.contains(where: { group in
                  (group["matcher"] as? String) == "Bash" &&
                  (group["hooks"] as? [[String: Any]] ?? []).contains(where: {
                      ($0["command"] as? String) == claudeDir.appendingPathComponent("skills/pulsar/scripts/spawn-guard.sh").path
                  })
              }) else { return false }
        return FileManager.default.isExecutableFile(atPath: spawnExecutable.path)
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: spawnLink.path)) == spawnExecutable.path
            && FileManager.default.isExecutableFile(atPath: claudeDir.appendingPathComponent("skills/pulsar/scripts/spawn-guard.sh").path)
            && FileManager.default.isExecutableFile(atPath: needsExecutable.path)
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: needsLink.path)) == needsExecutable.path
            && FileManager.default.isExecutableFile(atPath: eventsExecutable.path)
            && FileManager.default.isExecutableFile(atPath: eventsExecutable.deletingLastPathComponent().appendingPathComponent("pulsar-events.py").path)
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: eventsLink.path)) == eventsExecutable.path
    }

    var needsLink: URL { claudeDir.deletingLastPathComponent().appendingPathComponent(".local/bin/pulsar-needs") }
    var needsExecutable: URL { claudeDir.appendingPathComponent("skills/pulsar/scripts/pulsar-needs") }
    var eventsLink: URL { claudeDir.deletingLastPathComponent().appendingPathComponent(".local/bin/pulsar-events") }
    var eventsExecutable: URL { claudeDir.appendingPathComponent("skills/pulsar/scripts/pulsar-events") }
    private func installEventsLink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: eventsLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try? fm.destinationOfSymbolicLink(atPath: eventsLink.path) {
            if existing == eventsExecutable.path { return }
            guard existing.hasSuffix("/skills/pulsar/scripts/pulsar-events") else {
                throw InstallError.fileCopyFailed("The pulsar-events command belongs to another tool.")
            }
            try fm.removeItem(at: eventsLink)
        } else if fm.fileExists(atPath: eventsLink.path) {
            throw InstallError.fileCopyFailed("The pulsar-events command belongs to another tool.")
        }
        try fm.createSymbolicLink(atPath: eventsLink.path, withDestinationPath: eventsExecutable.path)
        copiedFiles.append(eventsLink.path)
    }


    private func installNeedsLink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: needsLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try? fm.destinationOfSymbolicLink(atPath: needsLink.path) {
            if existing == needsExecutable.path { return }
            guard existing.hasSuffix("/skills/pulsar/scripts/pulsar-needs") else {
                throw InstallError.fileCopyFailed("The pulsar-needs command belongs to another tool.")
            }
            try fm.removeItem(at: needsLink)
        } else if fm.fileExists(atPath: needsLink.path) {
            throw InstallError.fileCopyFailed("The pulsar-needs command belongs to another tool.")
        }
        try fm.createSymbolicLink(atPath: needsLink.path, withDestinationPath: needsExecutable.path)
        copiedFiles.append(needsLink.path)
    }

    private func installSpawnLink() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: spawnLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let existing = try? fm.destinationOfSymbolicLink(atPath: spawnLink.path) {
            if existing == spawnExecutable.path { return }
            // Older Pulsar links may be repaired; foreign links are never touched.
            guard existing.hasSuffix("/skills/pulsar/scripts/pulsar-spawn") else {
                throw InstallError.fileCopyFailed("Leave your existing \(spawnLink.path) in place; it is not Orbit-owned. The canonical launcher is \(spawnExecutable.path).")
            }
            try fm.removeItem(at: spawnLink)
        } else if fm.fileExists(atPath: spawnLink.path) {
            throw InstallError.fileCopyFailed("Cannot install Orbit's convenience link: \(spawnLink.path) belongs to another tool. The canonical launcher is \(spawnExecutable.path).")
        }
        try fm.createSymbolicLink(atPath: spawnLink.path, withDestinationPath: spawnExecutable.path)
        copiedFiles.append(spawnLink.path)
    }

    // MARK: - Hook wiring

    private struct WiringResult {
        let backupPath: String?
        let outcomes: [String]
        var changed = true
        var previousStatusLine: [String: Any]? = nil
    }

    /// The hook entries Pulsar manages, mirroring scripts/install-hooks.sh.
    private struct ManagedHook {
        let event: String          // SessionStart / Stop / UserPromptSubmit
        let scriptName: String     // file under scripts/
        let label: String          // for the outcome string
        let timeout: Int
        let group: SetupGroup
        var matcher: String = ""
    }

    private let managedHooks: [ManagedHook] = [
        .init(event: "PreToolUse", scriptName: "spawn-guard.sh", label: "PreToolUse (managed spawning)", timeout: 5, group: .voice, matcher: "Bash"),
        .init(event: "PreToolUse", scriptName: "live-hook.sh", label: "PreToolUse (activity)", timeout: 2, group: .voice),
        .init(event: "PostToolUse", scriptName: "live-hook.sh", label: "PostToolUse (activity)", timeout: 2, group: .voice),
        .init(event: "PostToolUseFailure", scriptName: "live-hook.sh", label: "PostToolUseFailure (activity)", timeout: 2, group: .voice),
        .init(event: "PermissionRequest", scriptName: "live-hook.sh", label: "PermissionRequest (needs you)", timeout: 2, group: .voice),
        .init(event: "Notification", scriptName: "live-hook.sh", label: "Notification (needs you)", timeout: 2, group: .voice),
        .init(event: "SessionEnd", scriptName: "live-hook.sh", label: "SessionEnd (activity)", timeout: 2, group: .voice),
        .init(event: "Stop", scriptName: "stop-hook.sh", label: "Stop (voice)", timeout: 5, group: .voice),
        .init(event: "Stop", scriptName: "chime.sh", label: "Stop (chime)", timeout: 5, group: .voice),
        .init(event: "SessionStart", scriptName: "session-start-voice.sh", label: "SessionStart (voice directive + persona)", timeout: 5, group: .persona),
        .init(event: "UserPromptSubmit", scriptName: "turn-start.sh", label: "UserPromptSubmit", timeout: 5, group: .voice),
        .init(event: "SubagentStart", scriptName: "subagent-start.sh", label: "SubagentStart (drones)", timeout: 5, group: .drones),
        .init(event: "SubagentStop", scriptName: "subagent-stop.sh", label: "SubagentStop (drones)", timeout: 5, group: .drones),
        .init(event: "SessionStart", scriptName: "intelligent-delegation-primer.sh", label: "Delegation triage (SessionStart)", timeout: 5, group: .voice),
        .init(event: "SubagentStart", scriptName: "subagent-delegation-primer.sh", label: "Delegation triage (SubagentStart)", timeout: 5, group: .voice),
    ]

    private func wireHooks(settingsPath: URL, scriptsDir: URL) throws -> WiringResult {
        try wireHooks(settingsPath: settingsPath, scriptsDir: scriptsDir, options: .everything, dryRun: false)
    }

    /// Read settings.json, or nil when there isn't one. Throws (and changes
    /// nothing) when it exists but isn't a JSON object — Pulsar never edits a
    /// file it can't parse.
    private func loadSettings(_ settingsPath: URL) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: settingsPath.path) else { return nil }
        let data: Data
        do { data = try Data(contentsOf: settingsPath) } catch {
            throw InstallError.settingsUnreadable("Couldn't read \(settingsPath.path): \(error.localizedDescription)")
        }
        let parsed: Any
        do { parsed = try JSONSerialization.jsonObject(with: data) } catch {
            throw InstallError.settingsInvalidJSON(
                "\(settingsPath.lastPathComponent) is not valid JSON, so Orbit won't touch it. "
                + "Fix or remove it, then retry. (\(error.localizedDescription))")
        }
        guard let obj = parsed as? [String: Any] else {
            throw InstallError.settingsInvalidJSON("\(settingsPath.lastPathComponent) isn't a JSON object — Orbit won't touch it.")
        }
        return obj
    }

    /// Merge the selected groups into settings.json. Never removes or rewrites a
    /// hook Pulsar doesn't own; never replaces a status line it didn't write
    /// (legacy chain wrappers can still be removed on uninstall). With
    /// `dryRun`, or when the merge changes nothing, nothing is written and no
    /// backup is made — so a second run is a true no-op.
    private func wireHooks(settingsPath: URL, scriptsDir: URL, options: SetupOptions, dryRun: Bool) throws -> WiringResult {
        let fm = FileManager.default
        let original = try loadSettings(settingsPath)
        var root = original ?? [:]
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        var outcomes: [String] = []
        var previousStatusLine: [String: Any]? = nil

        _ = removeHook(from: &hooks, event: "PreToolUse", scriptName: "spawn-routing-hint.sh")
        for managed in managedHooks where options.groups.contains(managed.group) || managed.scriptName == "spawn-guard.sh"
            || Self.delegationHookScripts.contains(managed.scriptName) {
            let command = scriptsDir.appendingPathComponent(managed.scriptName).path
            // The user's own copy of a delegation primer already does this job:
            // never add a second one beside it.
            if Self.delegationHookScripts.contains(managed.scriptName),
               hookCommands(in: hooks, event: managed.event).contains(where: {
                   $0.hasSuffix("/" + managed.scriptName) && !$0.hasSuffix("skills/pulsar/scripts/" + managed.scriptName) }) {
                outcomes.append("\(managed.label): left as-is (yours)")
                continue
            }
            let outcome = upsertHook(into: &hooks, event: managed.event, command: command,
                                     scriptName: managed.scriptName, timeout: managed.timeout, matcher: managed.matcher)
            outcomes.append("\(managed.label): \(outcome)")
        }
        if !hooks.isEmpty || root["hooks"] != nil { root["hooks"] = hooks }

        // Status line. Ours is identified by its installed path (Orbit's own
        // line, the usage wrapper, or a legacy chain wrapper). A status line of
        // the user's own is wrapped, never rewritten: the wrapper records usage,
        // then runs their command unchanged and prints only its output. The
        // original object is kept so uninstall puts it back exactly.
        let ours = scriptsDir.appendingPathComponent("statusline.sh").path
        let wrapper = scriptsDir.appendingPathComponent("statusline-usage.sh").path
        let chain = scriptsDir.appendingPathComponent("statusline-chain.sh").path
        let existingLine = root["statusLine"] as? [String: Any]
        let existing = existingLine?["command"] as? String
        let isOurs = existing.map { command in
            [ours, wrapper, chain].contains { statusLineCommand(command, matches: URL(fileURLWithPath: $0)) }
        } ?? false
        switch options.statusLine {
        case .skip:
            outcomes.append("statusLine: not requested")
        case .add, .chain:
            if root["statusLine"] == nil {
                root["statusLine"] = ["type": "command", "command": ours, "refreshInterval": 30, "padding": 0]
                outcomes.append("statusLine: added")
            } else if isOurs {
                outcomes.append("statusLine: already present")
            } else if var wrapped = existingLine, let command = existing,
                      !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                previousStatusLine = existingLine
                wrapped["command"] = wrapper
                root["statusLine"] = wrapped
                outcomes.append("statusLine: yours kept, wrapped to record usage")
            } else {
                outcomes.append("statusLine: left as-is (yours)")
            }
        }

        let changed = original.map { !NSDictionary(dictionary: $0).isEqual(to: root) } ?? true
        if dryRun || !changed {
            return WiringResult(backupPath: nil, outcomes: outcomes, changed: changed, previousStatusLine: previousStatusLine)
        }

        // Back up the file we're about to change.
        var backupPath: String? = nil
        if original != nil {
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = settingsPath.deletingLastPathComponent().appendingPathComponent("settings.json.pulsar-bak.\(stamp)")
            do {
                if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
                try fm.copyItem(at: settingsPath, to: backup)
                backupPath = backup.path
            } catch {
                throw InstallError.settingsWriteFailed(
                    "Couldn't back up settings.json before editing — aborting to be safe. (\(error.localizedDescription))")
            }
        } else {
            try? fm.createDirectory(at: settingsPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        if let previousStatusLine, let cmd = previousStatusLine["command"] as? String {
            try writeChainScript(at: URL(fileURLWithPath: wrapper), originalCommand: cmd, original: previousStatusLine)
        }
        try writeSettings(root, to: settingsPath, backupPath: backupPath)
        return WiringResult(backupPath: backupPath, outcomes: outcomes, changed: true, previousStatusLine: previousStatusLine)
    }

    /// Side files for the usage wrapper (`statusline-usage.sh`, shipped in the
    /// payload): the user's original command, kept as-is so it is never
    /// re-quoted, and their whole original statusLine object, so uninstall can
    /// restore it exactly even when no setup manifest was written.
    private func writeChainScript(at wrapper: URL, originalCommand: String, original: [String: Any]) throws {
        let dir = wrapper.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try originalCommand.write(to: dir.appendingPathComponent("statusline-usage.cmd"), atomically: true, encoding: .utf8)
        let object = try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys, .withoutEscapingSlashes])
        try object.write(to: dir.appendingPathComponent("statusline-usage.orig.json"), options: .atomic)
    }

    /// Serialize, re-parse, atomic write, re-read. Shared by install and uninstall.
    private func writeSettings(_ root: [String: Any], to settingsPath: URL, backupPath: String?) throws {
        let fm = FileManager.default
        let outData: Data
        do {
            outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            _ = try JSONSerialization.jsonObject(with: outData)
        } catch {
            throw InstallError.validationFailed("Internal error: produced invalid JSON. Your settings.json was NOT modified"
                + (backupPath.map { " (backup at \($0))" } ?? "") + ".")
        }
        let tmp = settingsPath.deletingLastPathComponent().appendingPathComponent(".settings.json.pulsar-tmp.\(UUID().uuidString)")
        do {
            try outData.write(to: tmp, options: .atomic)
            if fm.fileExists(atPath: settingsPath.path) {
                _ = try fm.replaceItemAt(settingsPath, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: settingsPath)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw InstallError.settingsWriteFailed("Couldn't write settings.json: \(error.localizedDescription). Your original is unchanged"
                + (backupPath.map { " (backup at \($0))" } ?? "") + ".")
        }
        do { _ = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsPath)) } catch {
            throw InstallError.validationFailed("settings.json failed its post-write validation. "
                + (backupPath.map { "Restore from \($0) if needed." } ?? ""))
        }
    }

    /// The statusLine part of uninstall: Orbit's own line is removed; a wrapper (usage
    /// or legacy chain) gives back the user's original object exactly.
    private func unwrapStatusLine(_ root: inout [String: Any]) -> String {
        let scriptsDir = claudeDir.appendingPathComponent("skills/pulsar/scripts", isDirectory: true)
        if let sl = root["statusLine"] as? [String: Any],
           let existing = sl["command"] as? String,
           ["statusline-usage.sh", "statusline-chain.sh"].contains(where: {
               statusLineCommand(existing, matches: scriptsDir.appendingPathComponent($0)) }) {
            let sideFile = (try? Data(contentsOf: scriptsDir.appendingPathComponent("statusline-usage.orig.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if let previous = sideFile ?? SetupManifest.load(claudeDir: claudeDir)?.previousStatusLine {
                root["statusLine"] = previous
                return "statusLine: your original restored"
            } else {
                root.removeValue(forKey: "statusLine")
                return "statusLine: removed (original not recorded)"
            }
        } else if let sl = root["statusLine"] as? [String: Any],
           let existing = sl["command"] as? String,
           statusLineCommand(existing, matches: scriptsDir.appendingPathComponent("statusline.sh")) {
            root.removeValue(forKey: "statusLine")
            return "statusLine: removed"
        } else if root["statusLine"] != nil {
            return "statusLine: left as-is (not Orbit's)"
        } else {
            return "statusLine: not present"
        }
    }

    /// Settings → Undo: removes the account-folder links Orbit made and puts the user's
    /// original status line back. Hooks, skills and everything else stay as they are.
    func undoAccountSetup(folders: AccountFolderSetup) throws -> [String] {
        var lines = folders.undoAll().lines
        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        guard var root = try loadSettings(settingsPath) else { return lines + ["statusLine: not present"] }
        let before = root
        let outcome = unwrapStatusLine(&root)
        lines.append(outcome)
        guard !NSDictionary(dictionary: before).isEqual(to: root) else { return lines }
        let backup = settingsPath.deletingLastPathComponent().appendingPathComponent("settings.json.pulsar-bak.\(Int(Date().timeIntervalSince1970))")
        if !FileManager.default.fileExists(atPath: backup.path) { try FileManager.default.copyItem(at: settingsPath, to: backup) }
        try writeSettings(root, to: settingsPath, backupPath: backup.path)
        return lines
    }

    /// Account folders follow the main setup this installer targets. Only for a real
    /// `<home>/.claude` (or CLAUDE_CONFIG_DIR) target: a test's temp dir never reaches
    /// the user's real account folders.
    func accountFolderSetup() -> AccountFolderSetup? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let main = AccountFolderSetup(home: home, environment: env).mainDirectory.standardizedFileURL
        guard claudeDir.standardizedFileURL == main else { return nil }
        return AccountFolderSetup(home: home, environment: env)
    }

    private func statusLineCommand(_ command: String, matches script: URL) -> Bool {
        URL(fileURLWithPath: command).resolvingSymlinksInPath().standardizedFileURL
            == script.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Inverse of `wireHooks`: strip every Pulsar-owned hook + statusLine from an
    /// existing settings.json, reusing the same backup / validate / atomic-write
    /// path. If settings.json is absent there is nothing to remove — returns a
    /// clean "not present" result without creating a file.
    private func unwireHooks(settingsPath: URL) throws -> WiringResult {
        let fm = FileManager.default

        guard fm.fileExists(atPath: settingsPath.path) else {
            return WiringResult(backupPath: nil,
                                outcomes: ["settings.json: not present — nothing to remove"])
        }

        let data: Data
        do {
            data = try Data(contentsOf: settingsPath)
        } catch {
            throw InstallError.settingsUnreadable(
                "Couldn't read \(settingsPath.path): \(error.localizedDescription)")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw InstallError.settingsInvalidJSON(
                "\(settingsPath.lastPathComponent) is not valid JSON, so Orbit won't touch it. "
                + "Fix or remove it, then retry. (\(error.localizedDescription))")
        }
        guard var root = parsed as? [String: Any] else {
            throw InstallError.settingsInvalidJSON(
                "\(settingsPath.lastPathComponent) isn't a JSON object — Orbit won't touch it.")
        }

        // Back up before any write (timestamped), same as install.
        var backupPath: String? = nil
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = settingsPath
            .deletingLastPathComponent()
            .appendingPathComponent("settings.json.pulsar-bak.\(stamp)")
        do {
            if fm.fileExists(atPath: backup.path) { try fm.removeItem(at: backup) }
            try fm.copyItem(at: settingsPath, to: backup)
            backupPath = backup.path
        } catch {
            throw InstallError.settingsWriteFailed(
                "Couldn't back up settings.json before editing — aborting to be safe. "
                + "(\(error.localizedDescription))")
        }

        var hooks = (root["hooks"] as? [String: Any]) ?? [:]
        var outcomes: [String] = []

        _ = removeHook(from: &hooks, event: "PreToolUse", scriptName: "spawn-routing-hint.sh")
        for managed in managedHooks {
            let outcome = removeHook(from: &hooks,
                                     event: managed.event,
                                     scriptName: managed.scriptName)
            outcomes.append("\(managed.label): \(outcome)")
        }
        // Prune the hooks object entirely if we emptied it, to keep settings tidy.
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        outcomes.append(unwrapStatusLine(&root))

        // Serialize + validate + atomic-write, identical to install.
        let outData: Data
        do {
            outData = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        } catch {
            throw InstallError.settingsWriteFailed(
                "Couldn't serialize the updated settings.json: \(error.localizedDescription)")
        }
        do {
            _ = try JSONSerialization.jsonObject(with: outData)
        } catch {
            throw InstallError.validationFailed(
                "Internal error: produced invalid JSON. Your settings.json was NOT modified"
                + (backupPath.map { " (backup at \($0))" } ?? "") + ".")
        }

        let tmp = settingsPath.deletingLastPathComponent()
            .appendingPathComponent(".settings.json.pulsar-tmp.\(UUID().uuidString)")
        do {
            try outData.write(to: tmp, options: .atomic)
            _ = try fm.replaceItemAt(settingsPath, withItemAt: tmp)
        } catch {
            try? fm.removeItem(at: tmp)
            throw InstallError.settingsWriteFailed(
                "Couldn't write settings.json: \(error.localizedDescription). "
                + "Your original is unchanged"
                + (backupPath.map { " (backup at \($0))" } ?? "") + ".")
        }

        do {
            let check = try Data(contentsOf: settingsPath)
            _ = try JSONSerialization.jsonObject(with: check)
        } catch {
            throw InstallError.validationFailed(
                "settings.json failed its post-write validation. "
                + (backupPath.map { "Restore from \($0) if needed." } ?? ""))
        }

        return WiringResult(backupPath: backupPath, outcomes: outcomes)
    }

    /// Remove the Pulsar-owned hook for `scriptName` from an event array, matched
    /// by the installed path suffix (same ownership test as `upsertHook`). Prunes
    /// emptied hook-groups and the emptied event key so no dangling shells remain.
    /// Foreign hooks in the same group/event are untouched.
    /// Returns "removed" | "not present".
    private func removeHook(from hooks: inout [String: Any],
                            event: String,
                            scriptName: String) -> String {
        let suffix = "skills/pulsar/scripts/\(scriptName)"

        guard var groups = hooks[event] as? [[String: Any]] else { return "not present" }

        var removedAny = false
        for gi in groups.indices {
            guard var inner = groups[gi]["hooks"] as? [[String: Any]] else { continue }
            let before = inner.count
            inner.removeAll { entry in
                (entry["command"] as? String)?.hasSuffix(suffix) == true
            }
            if inner.count != before {
                removedAny = true
                groups[gi]["hooks"] = inner
            }
        }

        // Drop any group whose hooks array is now empty (and had no other keys of
        // value). Keep groups that still carry hooks.
        groups.removeAll { group in
            (group["hooks"] as? [[String: Any]])?.isEmpty ?? false
        }

        if groups.isEmpty {
            hooks.removeValue(forKey: event)
        } else {
            hooks[event] = groups
        }

        return removedAny ? "removed" : "not present"
    }

    /// Add or update a single Pulsar hook in an event array. Idempotent: an
    /// existing Pulsar hook for the same script (matched by the installed path
    /// suffix) is updated in place; no duplicate is appended; OTHER hooks in the
    /// same event are never touched. Returns "added" | "updated" | "already present".
    private func upsertHook(into hooks: inout [String: Any],
                            event: String,
                            command: String,
                            scriptName: String,
                            timeout: Int, matcher: String = "") -> String {
        // The installed-path suffix is what identifies a Pulsar-owned hook even
        // if an older install used a slightly different absolute prefix.
        let suffix = "skills/pulsar/scripts/\(scriptName)"

        var groups = (hooks[event] as? [[String: Any]]) ?? []

        for gi in groups.indices {
            guard var inner = groups[gi]["hooks"] as? [[String: Any]] else { continue }
            for hi in inner.indices {
                guard let cmd = inner[hi]["command"] as? String else { continue }
                if cmd.hasSuffix(suffix) {
                    // A managed Bash guard cannot inherit an old shared matcher.
                    // Remove only our entry, preserving foreign hooks and their order.
                    if scriptName == "spawn-guard.sh", inner.count > 1,
                       (groups[gi]["matcher"] as? String ?? "") != matcher {
                        inner.remove(at: hi)
                        groups[gi]["hooks"] = inner
                        groups.append(["matcher": matcher, "hooks": [[
                            "type": "command", "command": command, "timeout": timeout]]])
                        hooks[event] = groups
                        return "updated"
                    }
                    // Found a Pulsar hook for this script. Update in place.
                    if cmd == command && (inner[hi]["timeout"] as? Int) == timeout && (groups[gi]["matcher"] as? String ?? "") == matcher {
                        return "already present"
                    }
                    inner[hi]["command"] = command
                    inner[hi]["timeout"] = timeout
                    inner[hi]["type"] = "command"
                    // Keep foreign entries and their matcher untouched if a group is shared.
                    if inner.count == 1 { groups[gi]["matcher"] = matcher }
                    groups[gi]["hooks"] = inner
                    hooks[event] = groups
                    return "updated"
                }
            }
        }

        // Not present anywhere — append a fresh group, leaving others intact.
        let newGroup: [String: Any] = [
            "matcher": matcher,
            "hooks": [[
                "type": "command",
                "command": command,
                "timeout": timeout,
            ]],
        ]
        groups.append(newGroup)
        hooks[event] = groups
        return "added"
    }
}

// MARK: - Full removal of Pulsar's own state

/// Everything Pulsar leaves on the machine that `uninstall()` does NOT touch.
///
/// `uninstall()` unwires `~/.claude` and stops there, which left 318MB of Kokoro
/// weights, a live 256-bit daemon token, a 502KB transcript of everything the
/// machine has ever said, and — worst — a registered LaunchAgent with
/// `RunAtLoad=true` still pointing at `/Applications/Orbit.app` (`Pulsar.app` before the rename). Trash the app and
/// launchd keeps trying to start a binary that is not there, at every login,
/// forever. Leftover files are untidy; leftover state that keeps ACTING is a bug.
enum PulsarStateRemover {
    /// What a full removal would delete, for confirmation before doing it.
    static func inventory() -> [(label: String, path: URL, bytes: Int64)] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates: [(String, URL)] = [
            ("Voice model + caches", PulsarConfig.shared.storageRoot),
            ("Daemon token + speech log", home.appendingPathComponent(".pulsar")),
            ("Launch agent", launchAgentPlist),
        ]
        return candidates.compactMap { label, url in
            guard fm.fileExists(atPath: url.path) else { return nil }
            return (label, url, directorySize(url))
        }
    }

    static var launchAgentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/team.yourorbit.Pulsar.plist")
    }

    /// Unregister the agent FIRST, then delete state. Order matters: removing the
    /// plist without a bootout leaves the job registered until the next login.
    static func removeAll() {
        let fm = FileManager.default
        let uid = getuid()
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", "gui/\(uid)/team.yourorbit.Pulsar"]
        bootout.standardOutput = FileHandle.nullDevice
        bootout.standardError = FileHandle.nullDevice
        try? bootout.run()
        bootout.waitUntilExit()

        for entry in inventory() {
            do {
                try fm.removeItem(at: entry.path)
                NSLog("[PulsarState] removed \(entry.label) at \(entry.path.path)")
            } catch {
                NSLog("[PulsarState] could not remove \(entry.path.path): \(error)")
            }
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value ?? 0
        }
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}


// MARK: - Grouped, previewable setup (Command Centre onboarding)

extension ClaudeIntegrationInstaller {
    /// What one setup run would change (`dryRun`) or did change, grouped for the
    /// preview list. A second run with the same options reports no changes and
    /// writes nothing.
    struct SetupReport {
        var changes: [SetupChange] = []
        var backupPath: String?
        var anyChange: Bool { changes.contains { $0.isChange } }
    }

    func apply(options: SetupOptions, dryRun: Bool) throws -> SetupReport {
        var eventOK = false
        if !dryRun { LocalEvents.shared.record("install.start", surface: "setup") }
        defer { if !dryRun { LocalEvents.shared.record("install.result", surface: "setup", props: ["ok": eventOK]) } }
        let fm = FileManager.default
        guard fm.fileExists(atPath: claudeDir.path) else {
            throw InstallError.claudeNotFound("Claude Code hasn't been set up on this Mac yet. Open the Claude app, sign in and start one Code session, then come back.")
        }
        guard let payloadDir, fm.fileExists(atPath: payloadDir.path) else {
            throw InstallError.bundlePayloadMissing("Orbit's Claude integration files are missing from the app bundle. Reinstall Orbit and try again.")
        }
        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        // Validate settings.json FIRST, so a broken file stops setup before any
        // file is copied.
        let hadSettings = try loadSettings(settingsPath) != nil
        let hadSkillsDir = fm.fileExists(atPath: claudeDir.appendingPathComponent("skills").path)

        let skillDir = claudeDir.appendingPathComponent("skills/pulsar", isDirectory: true)
        let scriptsDir = skillDir.appendingPathComponent("scripts", isDirectory: true)
        var report = SetupReport()

        // The launcher and spawn guard are core setup, independent of optional voice groups.
        do {
            let missing = !fm.fileExists(atPath: skillDir.path)
            if dryRun {
                let differing = payloadDifferences(payloadDir: payloadDir, skillDir: skillDir, scriptsDir: scriptsDir) + (spawnInstallationReady() ? 0 : 1)
                report.changes.append(SetupChange(group: .voice, text: missing
                    ? "Add the Pulsar skill and its scripts in \(skillDir.path)"
                    : differing == 0 ? "Pulsar skill files: already up to date"
                    : "Update \(differing) Pulsar skill file\(differing == 1 ? "" : "s") that changed", isChange: missing || differing > 0))
            } else {
                copiedFiles = []
                try copyPayload(from: payloadDir, skillDir: skillDir, scriptsDir: scriptsDir)
                try installSpawnLink()
                try installNeedsLink()
                try installEventsLink()
                report.changes.append(SetupChange(group: .voice, text: copiedFiles.isEmpty
                    ? "Pulsar skill files: already up to date"
                    : "Pulsar skill files: \(copiedFiles.count) written", isChange: !copiedFiles.isEmpty))
            }
        }

        let wiring = try wireHooks(settingsPath: settingsPath, scriptsDir: scriptsDir, options: options, dryRun: dryRun)
        report.backupPath = wiring.backupPath
        for o in wiring.outcomes {
            let group: SetupGroup = o.contains("drones") ? .drones : o.hasPrefix("SessionStart") ? .persona
                : o.hasPrefix("statusLine") ? .statusLine : .voice
            let isChange = !(o.contains("already present") || o.contains("left as-is") || o.contains("not requested"))
            report.changes.append(SetupChange(group: group, text: o, isChange: isChange && (wiring.changed || dryRun)))
        }

        if !dryRun && wiring.changed {
            var m = SetupManifest.load(claudeDir: claudeDir) ?? SetupManifest()
            m.installedAt = Date()
            m.groups = Array(Set(m.groups).union(options.groups.map(\.rawValue))).sorted()
            if let prev = wiring.previousStatusLine { m.previousStatusLine = prev }
            if !hadSettings { m.createdSettings = true }
            if !hadSkillsDir { m.createdSkillsDir = true }
            if let b = wiring.backupPath { m.backups.append(b) }
            m.save(claudeDir: claudeDir)
        }
        // Orbit account folders share this setup (individual links + session history).
        if let folders = accountFolderSetup() {
            let accounts = (try? ClaudeAccounts(home: folders.home).load().accounts) ?? []
            if dryRun {
                if !accounts.isEmpty {
                    report.changes.append(SetupChange(group: .voice, text: "Share your Claude setup and session history with \(accounts.count) Orbit account\(accounts.count == 1 ? "" : "s")", isChange: true))
                }
            } else {
                for result in folders.setUpAll() {
                    let changed = !result.added.isEmpty || result.error != nil
                    report.changes.append(SetupChange(group: .voice, text: result.account + ": " + result.lines.joined(separator: " · "), isChange: changed))
                }
            }
        }
        eventOK = true
        return report
    }

    /// After an app update, reinstall the shipped skill files so an installed copy
    /// never lags the app. Runs once per build, only when the skill is already
    /// installed, and never touches settings.json. Each changed file is moved to
    /// `<file>.pulsar-bak.<timestamp>` first (see `copyReplacing`).
    /// Returns true when it copied the payload.
    @discardableResult
    func refreshSkillsAfterUpdate(build: String = LocalEvents.build,
                                  defaults: UserDefaults = .standard) throws -> Bool {
        let key = "claudeIntegration.skillsRefreshedForBuild"
        guard defaults.string(forKey: key) != build else { return false }
        let skillDir = claudeDir.appendingPathComponent("skills/pulsar", isDirectory: true)
        guard let payloadDir, FileManager.default.fileExists(atPath: payloadDir.path),
              FileManager.default.fileExists(atPath: skillDir.path) else { return false }
        try copyPayload(from: payloadDir, skillDir: skillDir,
                        scriptsDir: skillDir.appendingPathComponent("scripts", isDirectory: true))
        defaults.set(build, forKey: key)
        return true
    }

    /// How many installed skill files differ from the ones this build of Pulsar ships.
    /// Non-zero after an app update until setup runs again, so a stale say.sh (for
    /// example one that predates `--agent` handling) shows up as setup work to do.
    /// Zero when the skill isn't installed or the bundle has no payload.
    func staleSkillFileCount() -> Int {
        let skillDir = claudeDir.appendingPathComponent("skills/pulsar", isDirectory: true)
        guard let payloadDir, FileManager.default.fileExists(atPath: payloadDir.path),
              FileManager.default.fileExists(atPath: skillDir.path) else { return 0 }
        let missingHooks = installedGroups().isEmpty ? 0 : missingDelegationHooks().count
        return payloadDifferences(payloadDir: payloadDir, skillDir: skillDir,
                                  scriptsDir: skillDir.appendingPathComponent("scripts", isDirectory: true)) + missingHooks
    }

    /// Delegation hook events with no primer wired, read from settings.json. A
    /// user's own primer of the same script name counts as present.
    func missingDelegationHooks() -> [String] {
        let root = (try? loadSettings(claudeDir.appendingPathComponent("settings.json"))) ?? nil
        let hooks = (root?["hooks"] as? [String: Any]) ?? [:]
        return managedHooks.filter { Self.delegationHookScripts.contains($0.scriptName) }.compactMap { managed in
            hookCommands(in: hooks, event: managed.event).contains { $0.hasSuffix("/" + managed.scriptName) } ? nil : managed.event
        }
    }

    private func hookCommands(in hooks: [String: Any], event: String) -> [String] {
        ((hooks[event] as? [[String: Any]]) ?? []).flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["command"] as? String }
    }

    /// How many payload files differ from (or are missing in) the installed skill.
    private func payloadDifferences(payloadDir: URL, skillDir: URL, scriptsDir: URL) -> Int {
        let fm = FileManager.default
        var pairs = Self.rootFiles.map { (payloadDir.appendingPathComponent($0), skillDir.appendingPathComponent($0)) }
        pairs += referencePairs(from: payloadDir, to: skillDir)
        pairs += Self.scriptNames.map { (payloadDir.appendingPathComponent("scripts/\($0)"), scriptsDir.appendingPathComponent($0)) }
        pairs.append((PulsarResources.url(forResource: "cast", withExtension: "json")!, skillDir.appendingPathComponent("cast.json")))
        for name in Self.siblingSkills {
            let approved = claudeDir.appendingPathComponent("pulsar/delegation")
            let source = name == "orbit-delegation" && fm.fileExists(atPath: approved.appendingPathComponent("policy.json").path)
                ? approved.appendingPathComponent("SKILL.md") : payloadDir.appendingPathComponent("skills/" + name + "/SKILL.md")
            let dest = skillDir.deletingLastPathComponent().appendingPathComponent(name + "/SKILL.md")
            let existing = (try? String(contentsOf: dest, encoding: .utf8)) ?? ""
            if fm.fileExists(atPath: source.path), !fm.fileExists(atPath: dest.path) || existing.contains("name: " + name) {
                pairs.append((source, dest))
                let policy = source.deletingLastPathComponent().appendingPathComponent("policy.json")
                if fm.fileExists(atPath: policy.path) {
                    pairs.append((policy, dest.deletingLastPathComponent().appendingPathComponent("policy.json")))
                }
                pairs += referencePairs(from: payloadDir.appendingPathComponent("skills/" + name),
                                        to: dest.deletingLastPathComponent())
            }
        }
        pairs += builtInSkillPairs(payloadDir: payloadDir, skillDir: skillDir)
        return pairs.filter { !fm.contentsEqual(atPath: $0.0.path, andPath: $0.1.path) }.count
    }

    /// Whether each group is wired right now, read from settings.json.
    func installedGroups() -> Set<SetupGroup> {
        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        guard let root = try? loadSettings(settingsPath) else { return [] }
        let blob = String(data: (try? JSONSerialization.data(withJSONObject: root, options: .withoutEscapingSlashes)) ?? Data(), encoding: .utf8) ?? ""
        var out = Set<SetupGroup>()
        if blob.contains("skills/pulsar/scripts/stop-hook.sh") { out.insert(.voice) }
        if blob.contains("skills/pulsar/scripts/subagent-start.sh") { out.insert(.drones) }
        if blob.contains("skills/pulsar/scripts/session-start-voice.sh") { out.insert(.persona) }
        if blob.contains("skills/pulsar/scripts/statusline") { out.insert(.statusLine) }
        return out
    }

    /// Whether settings.json has a status line that isn't Pulsar's.
    func hasForeignStatusLine() -> Bool {
        guard let root = try? loadSettings(claudeDir.appendingPathComponent("settings.json")),
              let cmd = (root["statusLine"] as? [String: Any])?["command"] as? String else { return false }
        return !cmd.contains("skills/pulsar/scripts/statusline")
    }
}
