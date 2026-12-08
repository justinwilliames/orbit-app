import XCTest
import CryptoKit
@testable import Pulsar

/// The built-in delegation skills and their two primer hooks: installed with the
/// rest of the payload, merged into settings.json without duplicates, removed on
/// uninstall without touching the user's own hooks or skills.
@MainActor
final class DelegationInstallTests: XCTestCase {
    private var root: URL!
    private var claude: URL { root.appendingPathComponent(".claude") }
    private var settings: URL { claude.appendingPathComponent("settings.json") }

    private var payload: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/claude-integration")
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func installer() -> ClaudeIntegrationInstaller {
        ClaudeIntegrationInstaller(claudeDir: claude, payloadDir: payload)
    }

    private func commands(_ event: String) throws -> [String] {
        let rootJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any] ?? [:]
        let groups = (rootJSON["hooks"] as? [String: Any])?[event] as? [[String: Any]] ?? []
        return groups.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }.compactMap { $0["command"] as? String }
    }

    private func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func run(_ script: URL, env extra: [String: String] = [:]) throws -> (out: String, err: String) {
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path]
        process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin"].merging(extra) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return (String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    private func context(_ json: String, event: String) throws -> String {
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let specific = obj?["hookSpecificOutput"] as? [String: Any]
        XCTAssertEqual(specific?["hookEventName"] as? String, event)
        return specific?["additionalContext"] as? String ?? ""
    }

    func testCleanInstallWiresBothHooksOnceAndSecondRunAddsNothing() throws {
        print("DELEGATION-PROOF settings before: \(FileManager.default.fileExists(atPath: settings.path) ? "present" : "none")")
        let first = try installer().install()
        print("DELEGATION-PROOF first outcomes: \(first.hookOutcomes.filter { $0.hasPrefix("Delegation") })")
        print("DELEGATION-PROOF settings after:\n" + (try String(contentsOf: settings, encoding: .utf8)))
        XCTAssertEqual(try commands("SessionStart").filter { $0.hasSuffix("skills/pulsar/scripts/intelligent-delegation-primer.sh") }.count, 1)
        XCTAssertEqual(try commands("SubagentStart").filter { $0.hasSuffix("skills/pulsar/scripts/subagent-delegation-primer.sh") }.count, 1)
        XCTAssertTrue(first.hookOutcomes.contains("Delegation triage (SessionStart): added"))
        XCTAssertTrue(first.hookOutcomes.contains("Delegation triage (SubagentStart): added"))
        for name in ClaudeIntegrationInstaller.builtInSkills {
            for path in ["skills/pulsar/builtin/\(name)/SKILL.md", "skills/\(name)/SKILL.md"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: claude.appendingPathComponent(path).path), path)
            }
        }
        XCTAssertEqual(installer().missingDelegationHooks(), [])
        XCTAssertEqual(installer().staleSkillFileCount(), 0)

        let hash = try sha(settings)
        let second = try installer().install()
        print("DELEGATION-PROOF second outcomes: \(second.hookOutcomes.filter { $0.hasPrefix("Delegation") })")
        print("DELEGATION-PROOF settings sha256 first=\(hash) second=\(try sha(settings))")
        XCTAssertTrue(second.hookOutcomes.contains("Delegation triage (SessionStart): already present"))
        XCTAssertTrue(second.hookOutcomes.contains("Delegation triage (SubagentStart): already present"))
        XCTAssertNil(second.backupPath, "A no-op install must not write or back up settings.json")
        XCTAssertEqual(try sha(settings), hash)
        let report = try installer().apply(options: .recommended, dryRun: true)
        XCTAssertFalse(report.anyChange, report.changes.filter(\.isChange).map(\.text).joined(separator: "; "))
    }

    func testUninstallRemovesOnlyOurEntriesBesideUserHooks() throws {
        let user = #"{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"/opt/user/session-hook.sh"}]}],"SubagentStart":[{"matcher":"","hooks":[{"type":"command","command":"/opt/user/agent-hook.sh"}]}]},"model":"x"}"#
        try Data(user.utf8).write(to: settings)
        try installer().install()
        XCTAssertEqual(try commands("SessionStart").count, 3, "user hook + voice directive + primer")
        XCTAssertTrue(try commands("SubagentStart").contains("/opt/user/agent-hook.sh"))
        let result = try installer().uninstall()
        print("DELEGATION-PROOF uninstall outcomes: \(result.hookOutcomes.filter { $0.hasPrefix("Delegation") })")
        print("DELEGATION-PROOF settings after uninstall:\n" + (try String(contentsOf: settings, encoding: .utf8)))
        XCTAssertEqual(try commands("SessionStart"), ["/opt/user/session-hook.sh"])
        XCTAssertEqual(try commands("SubagentStart"), ["/opt/user/agent-hook.sh"])
        for name in ClaudeIntegrationInstaller.builtInSkills {
            XCTAssertFalse(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/\(name)").path))
        }
    }

    func testUsersOwnPrimerAndSkillAreNeitherDuplicatedNorOverwritten() throws {
        let own = #"{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"/opt/user/hooks/intelligent-delegation-primer.sh"}]}]}}"#
        try Data(own.utf8).write(to: settings)
        let mine = claude.appendingPathComponent("skills/intelligent-delegation/SKILL.md")
        try FileManager.default.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("---\nname: intelligent-delegation\n---\nmy own copy\n".utf8).write(to: mine)

        let result = try installer().install()
        XCTAssertTrue(result.hookOutcomes.contains("Delegation triage (SessionStart): left as-is (yours)"))
        XCTAssertEqual(try commands("SessionStart").filter { $0.hasSuffix("intelligent-delegation-primer.sh") }, ["/opt/user/hooks/intelligent-delegation-primer.sh"])
        XCTAssertEqual(installer().missingDelegationHooks(), [])
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "---\nname: intelligent-delegation\n---\nmy own copy\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/pulsar/builtin/intelligent-delegation/SKILL.md").path))
        XCTAssertEqual(installer().staleSkillFileCount(), 0)

        try installer().uninstall()
        XCTAssertEqual(try String(contentsOf: mine, encoding: .utf8), "---\nname: intelligent-delegation\n---\nmy own copy\n")
        XCTAssertEqual(try commands("SessionStart"), ["/opt/user/hooks/intelligent-delegation-primer.sh"])
    }

    func testPrimerReadsOnlyTheBuiltInSkillAndStaysUnderTheCap() throws {
        try installer().install()
        // A user's own skill at the shared name must never feed the primer.
        let mine = claude.appendingPathComponent("skills/intelligent-delegation/SKILL.md")
        try Data("**The seven questions:**\nDECOY QUESTION\n**The decision rule:**\nDECOY RULE\n".utf8).write(to: mine)

        let script = claude.appendingPathComponent("skills/pulsar/scripts/intelligent-delegation-primer.sh")
        let (out, err) = try run(script, env: ["ORBIT_PRIMER_TRACE": "1"])
        let ctx = try context(out, event: "SessionStart")
        print("DELEGATION-PROOF primer stderr: \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
        print("DELEGATION-PROOF primer characters: \(ctx.count)")
        print("DELEGATION-PROOF primer output:\n\(out)")
        XCTAssertTrue(err.hasSuffix("skills/pulsar/scripts/../builtin/intelligent-delegation/SKILL.md\n"), err)
        XCTAssertFalse(ctx.contains("DECOY"))
        for needle in ["1. **Scope**", "4. **Parallelism**", "7. **Nesting**", "Default is FAN-OUT, not serial",
                       "Working serially on divisible work needs a stated reason", "Decision rule:", "Any of 1–4 yes",
                       "NESTING", "Re-triage when:", "- Context just compressed"] {
            XCTAssertTrue(ctx.contains(needle), needle)
        }
        XCTAssertLessThan(ctx.count, 10_000)
    }

    func testSubagentPrimerOutput() throws {
        try installer().install()
        let (out, _) = try run(claude.appendingPathComponent("skills/pulsar/scripts/subagent-delegation-primer.sh"))
        print("DELEGATION-PROOF subagent primer output:\n\(out)")
        let ctx = try context(out, event: "SubagentStart")
        XCTAssertTrue(ctx.contains("NESTING"))
        XCTAssertTrue(ctx.contains("needs a stated reason"))
    }

    func testSelfCheckReportsAMissingDelegationHook() throws {
        try installer().install()
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as! [String: Any]
        var hooks = json["hooks"] as! [String: Any]
        hooks["SubagentStart"] = (hooks["SubagentStart"] as! [[String: Any]]).filter {
            !(($0["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String ?? "").hasSuffix("subagent-delegation-primer.sh") }
        }
        json["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: json).write(to: settings)
        XCTAssertEqual(installer().missingDelegationHooks(), ["SubagentStart"])
        XCTAssertEqual(installer().staleSkillFileCount(), 1)
        try installer().install()
        XCTAssertEqual(installer().missingDelegationHooks(), [])
        XCTAssertEqual(installer().staleSkillFileCount(), 0)
    }

    /// A hand-edited installed file is moved to `<file>.pulsar-bak.<timestamp>`
    /// before the installer replaces it; an unchanged file is left alone.
    func testReinstallBacksUpHandEditedFileBeforeReplacingIt() throws {
        try installer().install()
        let installed = claude.appendingPathComponent("skills/pulsar/CANON.md")
        let original = try Data(contentsOf: installed)
        let edited = Data("my hand edit\n".utf8)
        try edited.write(to: installed)

        try installer().install()

        XCTAssertEqual(try Data(contentsOf: installed), original, "payload version restored")
        let names = try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
        let backups = names.filter { $0.hasPrefix("CANON.md.pulsar-bak.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: installed.deletingLastPathComponent().appendingPathComponent(backups[0])), edited)

        try installer().install()
        let again = try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)
        XCTAssertEqual(again.filter { $0.contains(".pulsar-bak.") }, backups, "unchanged files make no backup")
    }

    /// One cast: the installer copies Resources/cast.json, so the payload has no second copy.
    func testPayloadCarriesNoSecondCastAndInstallerStillWritesCast() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: payload.appendingPathComponent("cast.json").path))
        try installer().install()
        XCTAssertTrue(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/pulsar/cast.json").path))
    }

    /// An app update reinstalls the shipped skills: a hand-edited installed skill is
    /// backed up and replaced with the new copy, once per build.
    func testUpdateReinstallsSkillsAndBacksUpHandEdits() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pulsar-test-" + UUID().uuidString))
        try installer().install()
        XCTAssertTrue(try installer().refreshSkillsAfterUpdate(build: "build-1", defaults: defaults))
        let skill = claude.appendingPathComponent("skills/pulsar-team/SKILL.md")
        let shipped = try Data(contentsOf: skill)
        let edited = Data("---\nname: pulsar-team\n---\nmy hand edit\n".utf8)
        try edited.write(to: skill)

        XCTAssertFalse(try installer().refreshSkillsAfterUpdate(build: "build-1", defaults: defaults), "same build: no copy")
        XCTAssertEqual(try Data(contentsOf: skill), edited)

        XCTAssertTrue(try installer().refreshSkillsAfterUpdate(build: "build-2", defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: skill), shipped, "new copy installed")
        let names = try FileManager.default.contentsOfDirectory(atPath: skill.deletingLastPathComponent().path)
        let backups = names.filter { $0.hasPrefix("SKILL.md.pulsar-bak.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: skill.deletingLastPathComponent().appendingPathComponent(backups[0])), edited)
    }

    /// No installed skill: an update installs nothing.
    func testUpdateRefreshSkipsWhenSkillNotInstalled() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "pulsar-test-" + UUID().uuidString))
        XCTAssertFalse(try installer().refreshSkillsAfterUpdate(build: "build-1", defaults: defaults))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claude.appendingPathComponent("skills/pulsar").path))
    }
}
