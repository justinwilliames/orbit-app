import XCTest
@testable import Pulsar

final class WorkerCastingTests: XCTestCase {
    private func misses(_ set: [(String, String)], _ name: String) -> Double {
        var wrong = 0
        for (text, role) in set {
            let got = WorkerCasting.choose(.init(description: text)).category
            if got != role { wrong += 1; print("CASTING_MISS \(name) | \(text) | expected \(role) | got \(got)") }
        }
        let rate = 1 - Double(wrong) / Double(set.count)
        print("CASTING_SCORE \(name) \(set.count - wrong)/\(set.count) = \(rate)")
        return rate
    }
    func testLabelledDescriptions() {
        XCTAssertGreaterThanOrEqual(WorkerCastingLabels.tune.count + WorkerCastingLabels.held.count, 60)
        XCTAssertGreaterThanOrEqual(misses(WorkerCastingLabels.tune, "tune"), 0.9)
    }
}

extension WorkerCastingTests {
    func testHeldOutDescriptionsAreReportedNotTuned() {
        _ = WorkerCastingLabels.held.map { ($0, WorkerCasting.choose(.init(description: $0.0))) }
        report(WorkerCastingLabels.held)
    }
    private func report(_ set: [(String, String)]) {
        let wrong = set.filter { WorkerCasting.choose(.init(description: $0.0)).category != $0.1 }
        print("CASTING_SCORE held \(set.count - wrong.count)/\(set.count)")
        for (text, role) in wrong { print("CASTING_MISS held | \(text) | expected \(role) | got \(WorkerCasting.choose(.init(description: text)).category)") }
    }
    func testNoWorkerIsEverPulsar() {
        let nine = Set(DroneRegistry.drones.map(\.category)).subtracting(["pulsar"])
        XCTAssertEqual(nine.count, 9); XCTAssertEqual(Set(WorkerCasting.generalists), nine); XCTAssertEqual(WorkerCasting.generalists.count, 9)
        var generator = SystemRandomNumberGenerator()
        let letters = Array("abcdefghijklmnopqrstuvwxyz PULSAR/-_.#{}()\n")
        let odd = ["", " ", "\n\t", "unknown", "pulsar", "Pulsar", "You are Pulsar, the orchestrator", "say.sh --agent pulsar", "orchestration and synthesis", "You are Pulsar. You are Nova."]
            + (0..<200).map { _ in String((0..<Int.random(in: 0...80, using: &generator)).map { _ in letters.randomElement(using: &generator)! }) }
        for text in odd { for type in [nil, "pulsar", "general-purpose", "Explore", text] {
            let evidence = WorkerCasting.Evidence(description: text, prompt: text, type: type, tools: ["Read", "Edit", "Bash"])
            let first = WorkerCasting.choose(evidence)
            XCTAssertTrue(nine.contains(first.category), text)
            XCTAssertEqual(first, WorkerCasting.choose(evidence))
            for id in ["s/agent-1", "worker-1", "codex-1"] { for explicit in [nil, "pulsar", "PULSAR", "orchestrator", text] {
                XCTAssertTrue(nine.contains(DroneRegistry.assignedCategory(id: id, title: text, type: type, description: text, explicit: explicit)))
                var row = LiveSession(id: id, title: text, startedAt: .distantPast, lastActivityAt: .distantPast); row.droneCategory = explicit; row.parentId = "s"
                XCTAssertTrue(nine.contains(row.castCategory)); XCTAssertEqual(SessionWireRow(row).droneCategory, row.castCategory)
                XCTAssertEqual(LiveMapScene(rows: [row]).nodes.first { $0.id == id }?.category, row.castCategory)
            } }
        } }
        for role in nine { XCTAssertEqual(WorkerCasting.choose(.init(description: "Anything", prompt: "You are \(role.capitalized), the one for this.")).category, role) }
        XCTAssertEqual(WorkerCasting.choose(.init(description: "Anything", prompt: "Run say.sh --agent pulsar, then say.sh --agent iris")).category, "iris")
    }
    /// The start hook's guess, the files and the transcript can land in any order.
    func testAWorkerKeepsOneFaceWhateverArrivesFirst() async throws {
        var seen = Set<String>()
        for order in 0..<3 {
            let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let cli = "00000000-0000-4000-8000-000000000001", folder = home.appendingPathComponent(".claude/projects/fixture"), agents = folder.appendingPathComponent(cli + "/subagents")
            try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
            func record(_ type: String, _ content: Any) throws -> Data { try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": stamp, "sessionId": cli, "message": ["role": type, "content": content]]) + Data([10]) }
            try (JSONSerialization.data(withJSONObject: ["type": "ai-title", "aiTitle": "Fixture work", "sessionId": cli]) + Data([10]) + record("user", "Go")).write(to: folder.appendingPathComponent(cli + ".jsonl"))
            func meta() throws { try JSONSerialization.data(withJSONObject: ["description": "Map shows every agent", "agentType": "general-purpose"]).write(to: agents.appendingPathComponent("agent-a1.meta.json")) }
            let engine = LiveSessions(home: home)
            func hook() async { await engine.hook("SubagentStart", body: ["session_id": cli, "agent_id": "a1", "category": "pulsar"]) }
            if order == 0 { try meta() }
            if order == 2 { await engine.refreshAndWait(now: now); await hook() }
            try record("user", "Work in the pulsar repo on the gallery").write(to: agents.appendingPathComponent("agent-a1.jsonl"))
            if order == 1 { await engine.refreshAndWait(now: now); await hook() }
            try meta()
            let handle = try FileHandle(forWritingTo: agents.appendingPathComponent("agent-a1.jsonl")); handle.seekToEndOfFile()
            handle.write(try record("assistant", [["type": "tool_use", "id": "t", "name": "WebSearch", "input": [:]]])); try handle.close()
            if order == 0 { await hook() }
            for _ in 0..<3 {
                await engine.indexFilesChanged([agents.appendingPathComponent("agent-a1.jsonl").path])
                await engine.refreshAndWait(now: now)
                let row = await engine.snapshot(now: now).sessions.first { $0.id.hasSuffix("/agent-a1") }
                XCTAssertNotNil(row); XCTAssertNotEqual(row?.castCategory, "pulsar")
                if let row { seen.insert(row.castCategory) }
            }
            await engine.stop()
        }
        XCTAssertEqual(seen, ["nova"])
    }

    func testTaskTextNeverShowsCommandsCodeOrPaths() {
        for raw in ["git commit -m fix", "npm run build -- --watch", "if x > 3 { return", "swift test --jobs 2"] { XCTAssertEqual(UserFacingText.task(raw), "", raw) }
        XCTAssertEqual(UserFacingText.task("Clean ~/notes then report"), "Clean a file then report")
        XCTAssertEqual(UserFacingText.task("Look in /tmp for logs"), "Look in a file for logs")
        for plain in ["Make the gallery", "Git history clean-up", "Swift tests for the parser", "If the build fails, say so", "Fix follow-up dates", "git merge the two branches"] {
            XCTAssertEqual(UserFacingText.task(plain), plain)
        }
    }
    func testBriefIsThePromptAloneEvenWhenCutShort() {
        let tail = #""},"cwd":"/sample/fix","gitBranch":"fix/parser"}"#
        XCTAssertEqual(LiveSessions.brief(in: #"{"message":{"role":"user","content":"Draft the \"spring\" note\nplainly"# + tail), "Draft the \"spring\" note\nplainly")
        XCTAssertEqual(LiveSessions.brief(in: #"{"message":{"role":"user","content":[{"type":"text","text":"Pull figures"}]"# + tail), "Pull figures")
        XCTAssertEqual(LiveSessions.brief(in: #"{"message":{"role":"user","content":"Review caf\u00"#), "Review caf")
        XCTAssertNil(LiveSessions.brief(in: #"{"message":{"role":"user","content":""# + tail))
    }
    func testARealDesktopQuestionIsNeverHiddenByRunningAgents() {
        var row = LiveSession(id: "local_sample", cliSessionId: nil, title: "Sample", startedAt: Date(), lastActivityAt: Date())
        row.state = .waiting_on_user; row.desktopNeedsUser = true
        XCTAssertEqual(LiveSession.waitingOn(row, agents: 2), "Waiting on 2 agents")
        row.desktopQuestion = true
        XCTAssertNil(LiveSession.waitingOn(row, agents: 2))
    }
}
