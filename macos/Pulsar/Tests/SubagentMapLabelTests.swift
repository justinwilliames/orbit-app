import CoreGraphics
import XCTest
@testable import Pulsar

final class SubagentMapLabelTests: XCTestCase {
    private func fixture(tool: String? = nil, input: [String: Any] = [:], metadata: Bool = true, spawnTool: String = "Agent", delayedSpawnResult: Bool = false, prompt: String = "Inspect the map implementation", description: String? = "Inspect map labels", failure: Bool = false, otherTool: Bool = false) async throws -> LiveSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let owner = UUID().uuidString, agent = "a1234567890"
        let parent = root.appendingPathComponent(".claude/projects/fixture/\(owner).jsonl")
        let child = parent.deletingPathExtension().appendingPathComponent("subagents/agent-\(agent).jsonl")
        try FileManager.default.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Date().addingTimeInterval(-10)
        func line(_ role: String, _ content: Any, extra: [String: Any] = [:]) throws -> Data {
            var raw: [String: Any] = ["type": role, "timestamp": ISO8601DateFormatter().string(from: now), "message": ["role": role, "content": content]]
            raw.merge(extra) { _, new in new }
            var data = try JSONSerialization.data(withJSONObject: raw); data.append(10); return data
        }
        var data = try line("user", "Build fixture map")
        data.append(try line("assistant", [["type": "tool_use", "id": "spawn", "name": spawnTool, "input": description.map { ["description": $0] } ?? [:]]]))
        let spawnResult = try line("user", [["type": "tool_result", "tool_use_id": "spawn", "content": "launched"]], extra: ["toolUseResult": ["agentId": agent]])
        if !delayedSpawnResult { data.append(spawnResult) }
        try data.write(to: parent)
        var own = try line("user", prompt)
        if let tool { own.append(try line("assistant", [["type": "tool_use", "id": "read", "name": tool, "input": input]])) }
        if otherTool { own.append(try line("assistant", [["type": "tool_use", "id": "other", "name": "Read", "input": ["file_path": "/project/Other.swift"]]])) }
        if failure { own.append(try line("user", [["type": "tool_result", "tool_use_id": "read", "is_error": true, "content": "private failure body"]])) }
        try own.write(to: child)
        if metadata {
            try JSONSerialization.data(withJSONObject: ["description": "Inspect map labels", "agentType": "Explore"])
                .write(to: child.deletingPathExtension().appendingPathExtension("meta.json"))
        }
        let engine = LiveSessions(home: root, processProvider: { [] })
        await engine.refresh()
        if delayedSpawnResult {
            let handle = try FileHandle(forWritingTo: parent)
            try handle.seekToEnd(); try handle.write(contentsOf: spawnResult); try handle.close()
            await engine.indexFilesChanged([parent.path])
            await engine.refresh()
        }
        let rows = await engine.snapshot().sessions
        await engine.stop()
        return try XCTUnwrap(rows.first { $0.id.hasSuffix("/agent-" + agent) })
    }

    @MainActor func testSpawnDescriptionAndOwnReadRenderRoleTitleAndActivity() async throws {
        let row = try await fixture(tool: "Read", input: ["file_path": "/project/Map.swift"])
        let label = StackedMapView.agentLabel(row)
        XCTAssertEqual(label.role, DroneRegistry.speaker(for: StackedMapView.drone(row)).name)
        XCTAssertFalse(label.role.isEmpty)
        XCTAssertEqual(label.title, "Inspect map labels")
        XCTAssertEqual(label.activity, "Reading Map.swift")
        XCTAssertEqual(label.spoken, label.role + ". Inspect map labels. Reading Map.swift")
    }

    @MainActor func testNoToolsRendersSpawnTitleAsActivityWithoutMetadata() async throws {
        let row = try await fixture(metadata: false, spawnTool: "Task", delayedSpawnResult: true)
        let label = StackedMapView.agentLabel(row)
        XCTAssertEqual(label.title, "Inspect map labels")
        XCTAssertEqual(label.activity, label.title)
    }

    @MainActor func testOwnCommandDescriptionNeverRendersGenericCommand() async throws {
        let row = try await fixture(tool: "Bash", input: ["description": "Checking label layout", "command": "TOKEN=private swift test"])
        let label = StackedMapView.agentLabel(row)
        XCTAssertEqual(label.activity, "Checking label layout")
        XCTAssertFalse(label.spoken.contains("Running a command"))
        XCTAssertFalse(label.spoken.contains("private"))
    }

    @MainActor func testPersonaPromptUsesCallDescription() async throws {
        let row = try await fixture(metadata: false, prompt: "1. PERSONA\nYou are Atlas...\n2. TASK\nWrong title", description: "Audit the map labels")
        XCTAssertEqual(StackedMapView.agentLabel(row).title, "Audit the map labels")
        XCTAssertFalse(row.displayTitle.contains("PERSONA"))
    }

    @MainActor func testUntitledHeadlessHelperNeverUsesPrompt() async throws {
        let row = try await fixture(metadata: false, prompt: "1. PERSONA\nYou are Atlas...", description: nil)
        let name = DroneRegistry.speaker(for: row.castCategory).name
        XCTAssertTrue(row.taskBrief?.hasPrefix(name + " · ") == true)
        XCTAssertTrue(row.taskBrief?.hasSuffix(" helper") == true)
        XCTAssertFalse(row.displayTitle.contains("PERSONA"))
    }

    @MainActor func testFailedEditResultNamesTheFile() async throws {
        let row = try await fixture(tool: "Edit", input: ["file_path": "/project/StackedMap.swift"], failure: true)
        XCTAssertEqual(row.status, "Edit failed on StackedMap.swift")
        XCTAssertEqual(row.lastAction, row.status)
    }

    @MainActor func testFailedResultUsesItsCallIDInsteadOfTheLatestTool() async throws {
        let row = try await fixture(tool: "Edit", input: ["file_path": "/project/StackedMap.swift"], failure: true, otherTool: true)
        XCTAssertEqual(row.status, "Edit failed on StackedMap.swift")
    }

    @MainActor func testEmptyDescriptionUsesParentHelperName() async throws {
        let row = try await fixture(metadata: false, description: "")
        XCTAssertTrue(row.taskBrief?.hasSuffix(" helper") == true)
        XCTAssertFalse(row.displayTitle.isEmpty)
    }

    @MainActor func testTitleIsOneShortLineWithEllipsis() {
        let now = Date()
        var row = LiveSession(id: "parent/agent-child", parentId: "parent", title: "Agent", startedAt: now, lastActivityAt: now)
        row.taskBrief = "Inspect the map labels\nand verify every nested agent has enough room for its activity"
        let title = StackedMapView.agentLabel(row).title
        XCTAssertFalse(title.contains("\n"))
        XCTAssertLessThanOrEqual(title.count, 41)
        XCTAssertTrue(title.hasSuffix("…"))
    }

    func testNestedNodesKeepTwoCompactLinesOrThreeRoomyLines() throws {
        let agents = (0..<80).map { "agent-\($0)" }
        let jobs = [StackedMapLayout.Job(id: "parent", agents: Array(agents.prefix(60)), nested: [agents[0]: Array(agents.suffix(20))])]
        for size in [CGSize(width: 360, height: 300), CGSize(width: 760, height: 478), CGSize(width: 1512, height: 900)] {
            let layout = StackedMapLayout.make(jobs: jobs, size: size)
            let nodes = layout.items.filter { agents.contains($0.id) }
            XCTAssertEqual(nodes.count, agents.count)
            for node in nodes {
                XCTAssertGreaterThanOrEqual(node.words.height, node.style == .agent ? 42 : 28, node.id)
                XCTAssertGreaterThanOrEqual(node.words.width, 60, node.id)
                XCTAssertTrue(node.node.frame.contains(node.words))
                for other in nodes where other.id != node.id {
                    XCTAssertFalse(node.node.frame.insetBy(dx: 0.5, dy: 0.5).intersects(other.node.frame.insetBy(dx: 0.5, dy: 0.5)))
                }
            }
        }
    }
}

final class MapParityTests: XCTestCase {
    @MainActor func testAgentsAndMapShareHierarchyLabelsStatesActivitiesAndCounts() {
        let now = Date()
        func row(_ id: String, parent: String? = nil, idle: Bool = false) -> LiveSession {
            var row = LiveSession(id: id, parentId: parent, title: "Session " + id, startedAt: now, lastActivityAt: now)
            row.live = true; row.isRunning = true; row.state = idle ? .idle : .tool
            row.processBusy = !idle; row.lastAction = "Reading Map.swift"
            if parent != nil { row.taskBrief = "Audit the map labels" }
            return row
        }
        var seat = row("orchestrator", idle: true); seat.recoverySeat = "orchestrator"
        let snapshot = LiveSessionsSnapshot(sessions: [seat, row("idle", idle: true), row("no-drone"), row("parent"), row("parent/agent-a", parent: "parent"), row("parent/agent-b", parent: "parent")])
        let agents = snapshot.breakdown
        let map = LiveMapGraph.rows(flow: .init(), live: snapshot, missions: .init(), waiting: ["idle"], at: now)
        XCTAssertEqual(map, agents.rows)
        let jobs = StackedMapLayout.jobs(map, isSeat: { $0.recoverySeat == "orchestrator" })
        let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 1000, height: 900))
        XCTAssertEqual(Set(layout.items.map(\.id)).subtracting([MapGeometry.pulsarID]), Set(agents.rows.map(\.id)))
        for row in agents.rows {
            XCTAssertEqual(layout.geometry.edges.first { $0.to == row.id }?.from, row.parentId ?? MapGeometry.pulsarID)
            XCTAssertEqual(StackedMapView.label(row), LiveMapGraph.title(row))
            if row.isAgent { XCTAssertEqual(LiveMapGraph.title(row), StackedMapView.agentLabel(row).role + " · Audit the map labels") }
            XCTAssertEqual(map.first { $0.id == row.id }?.activityLine(row.activity(now: now), now: now), row.activityLine(row.activity(now: now), now: now))
        }
        let header = AgentBreakdown(rows: map).countLabel
        let hub = AgentBreakdown(rows: map).countLabel
        XCTAssertEqual(header, snapshot.countLabel); XCTAssertEqual(hub, agents.countLabel)
        XCTAssertEqual(agents.sessionCount, 4); XCTAssertEqual(agents.agentCount, 2)
    }

    func testHeadlessProcessWithoutTitleUsesParentHelperName() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let parentID = UUID().uuidString
        let parent = try XCTUnwrap(SessionProcess.parse(pid: 42, arguments: ["claude", "--resume", parentID, "--name", "Parent session"]))
        var child = try XCTUnwrap(SessionProcess.parse(pid: 43, arguments: ["codex", "exec", "1. PERSONA\nYou are Atlas...\n2. TASK\nDo work"]))
        child.ownerPID = 42
        var named = child; named.pid = 44; named.name = "Named helper session"
        let processes = [parent, child, named]
        let engine = LiveSessions(home: root, processProvider: { processes })
        await engine.refresh()
        let snapshot = await engine.snapshot()
        let row = try XCTUnwrap(snapshot.sessions.first { $0.cliPID == 43 })
        let owner = try XCTUnwrap(snapshot.sessions.first { $0.cliPID == 42 })
        XCTAssertTrue(row.isHeadless)
        XCTAssertEqual(row.parentId, owner.id)
        XCTAssertEqual(row.taskBrief, DroneRegistry.speaker(for: row.castCategory).name + " · " + owner.displayTitle + " helper")
        XCTAssertFalse(row.displayTitle.contains("PERSONA"))
        XCTAssertEqual(LiveMapGraph.title(row), row.displayTitle)
        let titled = try XCTUnwrap(snapshot.sessions.first { $0.cliPID == 44 })
        XCTAssertEqual(titled.displayTitle, "Named helper session")
        await engine.stop()
    }

    func testFailureSentenceNamesToolAndFileWithoutCommandArguments() {
        XCTAssertEqual(SessionStatusSentence.make(tool: "Edit", input: ["file_path": "/private/StackedMap.swift"], failed: true), "Edit failed on StackedMap.swift")
        XCTAssertEqual(SessionStatusSentence.make(tool: "Bash", input: ["command": "TOKEN=private swift test --filter Secret"], failed: true), "Bash failed: swift")
    }
}
