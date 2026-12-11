import XCTest
@testable import Pulsar

final class CodexCLITests: XCTestCase {
    func testSearchPathAppendsInstallFoldersAfterTheAppPath() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let path = CodexCLI.searchPath("/usr/bin:/bin:/opt/homebrew/bin", home: home)
        XCTAssertEqual(path, "/usr/bin:/bin:/opt/homebrew/bin:/Users/someone/.local/bin:/usr/local/bin:/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin",
                       "Launchd's PATH comes first, unchanged; install folders follow once each")
        XCTAssertEqual(CodexCLI.searchPath("", home: home).split(separator: ":").first, "/Users/someone/.local/bin")
    }

    func testDefaultDiscoveryPathSeesTheChatGPTBundledCLI() {
        XCTAssertTrue(ProviderDiscovery().path.contains("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin"))
        XCTAssertEqual(ProviderDiscovery(path: "").path, "", "A test's own path is never widened")
    }

    func testLocateFindsAnExecutableOnlyOnThePath() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(CodexCLI.locate(path: folder.path))
        let codex = folder.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        XCTAssertEqual(CodexCLI.locate(path: "relative:" + folder.path)?.path, codex.path)
    }

    func testThreadIDComesOnlyFromRolloutNames() {
        // The shape written by codex-cli 0.174.0-alpha.17 on this Mac.
        XCTAssertEqual(CodexCLI.threadID(rolloutPath: "/Users/a/.codex/sessions/2026/12/11/rollout-2026-12-11T13-00-03-01a262d4-33ac-7400-9588-d3f1a3befe82.jsonl"),
                       "01a262d4-33ac-7400-9588-d3f1a3befe82")
        XCTAssertNil(CodexCLI.threadID(rolloutPath: "/Users/a/.claude/projects/x/01a262d4-33ac-7400-9588-d3f1a3befe82.jsonl"))
        XCTAssertNil(CodexCLI.threadID(rolloutPath: "/tmp/run4.jsonl"))
        XCTAssertNil(CodexCLI.threadID(rolloutPath: "/Users/a/.codex/sessions/2026/12/11/rollout-2026-12-11T13-00-03-not-a-uuid-at-all-zzzzzzzzzzzzzzzzzz.jsonl"))
        XCTAssertNil(CodexCLI.threadID(rolloutPath: "/Users/a/.codex/archived/rollout-2026-12-11T13-00-03-01a262d4-33ac-7400-9588-d3f1a3befe82.jsonl"))
    }

    func testOpenRolloutNamesThisProcess() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = UUID().uuidString.lowercased()
        let file = root.appendingPathComponent("sessions/2026/12/11/rollout-2026-12-11T13-00-03-\(id).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: file)
        XCTAssertEqual(CodexCLI.threadID(pid: getpid()), id)
        try handle.close()
        XCTAssertNil(CodexCLI.threadID(pid: getpid()), "A closed rollout names nothing")
    }

    func testCodexSetupRowNamesTheFirstMissingStep() {
        typealias S = SetupVerification.CodexState
        XCTAssertEqual(S(cliFound: false, loggedIn: false, pluginInstalled: false).detail, "Codex CLI not found. Install Codex, then Re-check.")
        XCTAssertTrue(S(cliFound: true, loggedIn: false, pluginInstalled: true).detail.contains("codex login"))
        XCTAssertTrue(S(cliFound: true, loggedIn: true, pluginInstalled: false).detail.contains("Install the Codex integration"))
        XCTAssertFalse(S(cliFound: true, loggedIn: true, pluginInstalled: false).ready)
        XCTAssertTrue(S(cliFound: true, loggedIn: true, pluginInstalled: true).ready)
    }

    /// Opt-in: a real `codex exec` holds its rollout open while it works. Set PULSAR_LIVE_CODEX=1.
    func testLiveCodexProcessNamesItsThread() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PULSAR_LIVE_CODEX"] == "1", "Live Codex run is opt-in")
        let codex = try XCTUnwrap(CodexCLI.locate(path: ProviderDiscovery().path))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let process = Process(), output = Pipe()
        process.executableURL = codex
        process.arguments = ["exec", "--json", "--skip-git-repo-check", "-c", "sandbox_mode=\"read-only\"",
                             "-c", "approval_policy=\"never\"", "--", "Run the shell command: sleep 15, then reply OK"]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        var buffer = Data(), thread: String?
        while thread == nil {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            for line in String(decoding: buffer, as: UTF8.self).split(separator: "\n") {
                if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   object["type"] as? String == "thread.started" { thread = object["thread_id"] as? String }
            }
        }
        let expected = try XCTUnwrap(thread)
        var found: String?
        for _ in 0..<20 where found == nil {
            found = CodexCLI.threadID(pid: process.processIdentifier)
            if found == nil { try await Task.sleep(nanoseconds: 250_000_000) }
        }
        XCTAssertEqual(found, expected)
        let rows = await SessionProcessProbe().processes()
        XCTAssertEqual(rows.first { $0.pid == Int(process.processIdentifier) }?.sessionID, expected,
                       "The live process probe names the fresh exec by its thread")
    }

    func testProbeNamesACodexProcessByItsOpenRollout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = UUID().uuidString.lowercased()
        let file = root.appendingPathComponent("sessions/2026/12/11/rollout-2026-12-11T13-00-03-\(id).jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let pid = Int(getpid())
        let probe = SessionProcessProbe(candidates: { [ProcessReading(pid: pid, parent: 1, name: "codex", identity: "self")] },
                                        arguments: { _ in (["codex"], [:]) })
        let rows = await probe.processes()
        XCTAssertEqual(rows.map(\.sessionID), [id], "Interactive codex (no id in argv) is named by the rollout it holds open")
        let resumed = SessionProcessProbe(candidates: { [ProcessReading(pid: pid, parent: 1, name: "codex", identity: "self")] },
                                          arguments: { _ in (["codex", "resume", "explicit-id"], [:]) })
        let explicit = await resumed.processes()
        XCTAssertEqual(explicit.map(\.sessionID), ["explicit-id"], "An id in argv wins over open files")
    }
}
