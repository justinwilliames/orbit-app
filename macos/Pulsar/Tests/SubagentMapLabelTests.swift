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

/// Justin, 8 Dec 2026: dead sessions are not shown; waiting names what it waits on; a lead
/// with live agents is never idle.
final class MapPresenceTests: XCTestCase {
    /// The map shows the shared loader until its first sessions reading, then never again.
    @MainActor func testMapWaitsBehindTheLoaderForItsFirstReading() {
        XCTAssertFalse(LiveMapView.firstReadingIn(scanned: false, updatedAt: nil, failed: false))
        XCTAssertTrue(LiveMapView.firstReadingIn(scanned: true, updatedAt: nil, failed: false))
        XCTAssertTrue(LiveMapView.firstReadingIn(scanned: false, updatedAt: Date(), failed: false))
        XCTAssertTrue(LiveMapView.firstReadingIn(scanned: false, updatedAt: nil, failed: true))
        // A store built from a reading (fixtures, snapshots) shows the map at once.
        XCTAssertTrue(LiveSessionStore(snapshot: .init(sessions: [LiveSession(id: "a", title: "A", startedAt: Date(), lastActivityAt: Date())])).scanned)
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func row(_ id: String, parent: String? = nil, state: LiveSession.State = .idle, ago: TimeInterval = 600, running: Bool = false) -> LiveSession {
        var row = LiveSession(id: id, parentId: parent, title: "Session " + id, startedAt: now.addingTimeInterval(-3600), lastActivityAt: now.addingTimeInterval(-ago))
        row.state = state; row.isRunning = running; row.live = true
        return row
    }

    func testDeadSessionIsAbsent() {
        XCTAssertNil(MapPresence.states([row("dead")], now: now)["dead"])
    }
    func testFinishedAgentFadesThenGoes() {
        let agent = row("s/agent-a", parent: "s", state: .ended, ago: 2)
        XCTAssertEqual(MapPresence.states([agent], now: now)[agent.id], .finished)
        XCTAssertNil(MapPresence.states([agent], now: now.addingTimeInterval(MapPresence.fade))[agent.id])
    }
    func testParentWithOneLiveGrandchildStaysActive() {
        let session = row("s"), lead = row("s/agent-lead", parent: "s", state: .ended, ago: 300)
        let grandchild = row("s/agent-child", parent: "s/agent-lead", state: .tool, ago: 5)
        let states = MapPresence.states([session, lead, grandchild], now: now)
        XCTAssertEqual(states["s/agent-lead"], .waitingOnAgents(1))
        XCTAssertEqual(states["s"], .waitingOnAgents(2))
        XCTAssertEqual(states["s/agent-child"], .working)
    }
    /// Justin, 8 Dec 2026: every waiting node says what it waits for, by name.
    func testAWaitingNodeNamesTheAgentsItWaitsOn() throws {
        let session = row("s"), lead = row("s/agent-lead", parent: "s", state: .ended, ago: 300)
        var child = row("s/agent-child", parent: "s/agent-lead", state: .tool, ago: 5); child.droneCategory = "sentinel"
        let rows = [session, lead, child], states = MapPresence.states(rows, now: now)
        let reasons = MapPresence.reasons(rows, states: states)
        let name = DroneRegistry.speaker(for: child.castCategory).name
        XCTAssertEqual(reasons["s/agent-lead"], "Waiting on " + name)
        XCTAssertTrue(reasons["s"]?.hasPrefix("Waiting on 2 helpers: ") == true, reasons["s"] ?? "nil")
        XCTAssertTrue(reasons["s"]?.contains(name) == true)
        XCTAssertNil(reasons["s/agent-child"], "a working node shows its step instead")
        // The snapshot carries the reason onto the row the map draws.
        let clock = Date()
        var liveSession = LiveSession(id: "s", title: "Session", startedAt: clock, lastActivityAt: clock); liveSession.isRunning = true; liveSession.live = true
        var liveLead = LiveSession(id: "s/agent-lead", parentId: "s", title: "Lead", startedAt: clock, lastActivityAt: clock.addingTimeInterval(-30)); liveLead.state = .tool; liveLead.live = true
        var liveChild = LiveSession(id: "s/agent-child", parentId: "s/agent-lead", title: "Child", startedAt: clock, lastActivityAt: clock); liveChild.state = .tool; liveChild.droneCategory = "sentinel"; liveChild.live = true
        let snapshot = LiveSessionsSnapshot(sessions: [liveSession, liveLead, liveChild])
        let drawn = try XCTUnwrap(snapshot.rows.first { $0.id == "s/agent-lead" })
        XCTAssertEqual(drawn.activityLine(drawn.activity(now: clock), now: clock), "Waiting on " + DroneRegistry.speaker(for: liveChild.castCategory).name)
    }
    func testWaitingOnYouNamesTheAskAndNothingIsBareIdle() {
        var asking = row("ask", state: .waiting_on_user, ago: 30, running: true); asking.permissionRequested = true
        asking.pendingToolCall = LiveSession.ToolCall(tool: "Bash", input: ["command": "git push"])
        let states = MapPresence.states([asking], now: now)
        XCTAssertTrue(MapPresence.reasons([asking], states: states)["ask"]?.hasPrefix("Waiting on you: Bash") == true)
        var quiet = row("q", state: .idle, ago: 30); quiet.waitingOn = nil
        XCTAssertEqual(quiet.mapLabel(.idle), MapPresence.noReason)
        XCTAssertNotEqual(quiet.mapLabel(.idle).lowercased(), "idle")
    }
    func testWaitingOnYou() {
        var asking = row("ask", state: .waiting_on_user, ago: 30, running: true); asking.permissionRequested = true
        XCTAssertEqual(MapPresence.states([asking], now: now)["ask"], .waitingOnYou)
    }
    func testWaitingOnTestsAndCommands() {
        var tests = row("t", state: .waiting_on_user, ago: 30, running: true); tests.runsCommand = true; tests.lastAction = "Running tests: MapPresence"
        XCTAssertEqual(MapPresence.states([tests], now: now)["t"], .waitingOnCommand("Waiting on tests"))
        var ci = row("c", state: .waiting_on_user, ago: 30, running: true); ci.runsCommand = true; ci.lastAction = "Running gh run watch"
        XCTAssertEqual(MapPresence.states([ci], now: now)["c"], .waitingOnCommand("Waiting on CI"))
    }
    func testRunningSessionAtItsPromptWaitsForAMessage() {
        let open = row("open", ago: 900, running: true)
        XCTAssertEqual(MapPresence.states([open], now: now)["open"], .waitingForMessage)
    }
    func testCountLabelNamesOnlyWorkingAndWaiting() {
        XCTAssertEqual(MapPresence.countLabel([.working, .working, .waitingOnYou, .waitingOnAgents(2), .waitingForMessage]),
                       "2 working · 1 waiting on you · 2 waiting")
        XCTAssertEqual(MapPresence.countLabel([MapPresence.State]()), "0 working · 0 waiting")
    }
    func testSnapshotDropsDeadRowsAndNamesTheWait() {
        // The snapshot judges at the wall clock.
        let now = Date()
        func row(_ id: String, parent: String? = nil, state: LiveSession.State = .idle, ago: TimeInterval = 600, running: Bool = false) -> LiveSession {
            var row = LiveSession(id: id, parentId: parent, title: "Session " + id, startedAt: now.addingTimeInterval(-3600), lastActivityAt: now.addingTimeInterval(-ago))
            row.state = state; row.isRunning = running; row.live = true
            return row
        }
        let lead = row("s/agent-lead", parent: "s", state: .thinking, ago: 5)
        let child = row("s/agent-child", parent: "s/agent-lead", state: .tool, ago: 5)
        let snapshot = LiveSessionsSnapshot(sessions: [row("s", running: true), lead, child, row("dead")])
        XCTAssertEqual(Set(snapshot.rows.map(\.id)), ["s", "s/agent-lead", "s/agent-child"])
        XCTAssertEqual(snapshot.rows.first { $0.id == "s/agent-lead" }?.waitingOn, "Waiting on " + DroneRegistry.speaker(for: child.castCategory).name, "the wait names the agent")
        XCTAssertFalse(snapshot.countLabel.contains("session"))
    }
    func testOnlyABriefsNameOpenerIsStripped() {
        XCTAssertEqual(DroneRegistry.strippingName("Nova: fix the map layout"), "fix the map layout")
        XCTAssertEqual(DroneRegistry.strippingName("Nova · Parent helper"), "Nova · Parent helper")
        XCTAssertEqual(DroneRegistry.strippingName("Pulsar: plan the week"), "Pulsar: plan the week")
        XCTAssertEqual(DroneRegistry.strippingName("Novac: odd"), "Novac: odd")
        XCTAssertEqual(DroneRegistry.namedDrone(in: "Nova: fix it"), "nova")
        XCTAssertNil(DroneRegistry.namedDrone(in: "Pulsar: plan it"), "Workers are never Pulsar")
    }
    /// Justin, 8 Dec 2026: "make sure codes like this dont come through in statuses".
    func testConnectorStatusesNeverShowIDs() {
        let uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}"
        let fetch = SessionStatusSentence.make(tool: "mcp__51056587-6874-492f-9368-1fceb6e72eff__notion-fetch", input: ["id": "3fdcd3c7-9a56-810c-af33-f1bcb61fc19a"])
        XCTAssertEqual(fetch, "Reading Notion")
        XCTAssertNil(fetch.range(of: uuid, options: .regularExpression))
        XCTAssertEqual(SessionStatusSentence.make(tool: "mcp__12c8598a-1c37-4ae1-ac82-566daa36e6e2__slack_search_public", input: ["query": "renewal launch"]), "Searching Slack: renewal launch")
        XCTAssertEqual(SessionStatusSentence.make(tool: "mcp__a751c228-74e3-4417-9fb9-f0a5add1a43c__get_canvas_details", input: ["canvas_id": "698b41ad-1111-2222-3333-444455556666"]), "Reading a Braze canvas")
        XCTAssertEqual(SessionStatusSentence.make(tool: "mcp__ad334af7-ddb9-47d2-b842-436ea547d4f4__search_crm_objects", input: [:]), "Searching HubSpot")
        XCTAssertEqual(SessionStatusSentence.make(tool: "mcp__0b7c1d2e-aaaa-bbbb-cccc-1234567890ab__frobnicate", input: [:]), "Using a connector")
        XCTAssertEqual(SessionStatusSentence.make(tool: "mcp__notion__notion-fetch", input: ["title": "Acme & Braze | Proposal Review"]), "Reading Notion: Acme & Braze | Proposal Review")
        let channel = SessionStatusSentence.make(tool: "mcp__x__slack_read_channel", input: ["channel_name": "C09FAD9FJS1"])
        XCTAssertEqual(channel, "Reading Slack")
        // A description carrying an id loses the id, keeps the words.
        let described = SessionStatusSentence.make(tool: "Bash", input: ["description": "Fetch page 3fdcd3c7-9a56-810c-af33-f1bcb61fc19a from Notion"])
        XCTAssertNil(described.range(of: uuid, options: .regularExpression))
        XCTAssertEqual(described, "Fetch page from Notion")
        let failed = SessionStatusSentence.make(tool: "mcp__51056587-6874-492f-9368-1fceb6e72eff__notion-fetch", failed: true)
        XCTAssertNil(failed.range(of: uuid, options: .regularExpression), failed)
    }
    func testShellPlumbingNeverBecomesTheStep() {
        XCTAssertNil(SessionStatusSentence.bash("cd /tmp"))
        XCTAssertEqual(SessionStatusSentence.bash("cd repo && swift test --filter MapPresence"), "Running tests: MapPresence")
        XCTAssertEqual(SessionStatusSentence.bash("~/.claude/skills/pulsar/scripts/say.sh --agent nova hi"), "Speaking")
    }
}

/// Justin, 8 Dec 2026: "bunch them closer - too much space between agents". The tree must fit a
/// normal map panel at a readable scale, with children close to their lead.
final class MapCompactLayoutTests: XCTestCase {
    /// The Orchestrator's own three leads with two children each, plus sessions with agents: 26 agents.
    static func tree(agents: Int) -> [StackedMapLayout.Job] {
        var hub = StackedMapLayout.Job(id: LiveMapGraph.centreID, agents: [], headless: true)
        var count = 0
        for lead in 0..<3 {
            let id = "hub/lead-\(lead)"; hub.agents.append(id); count += 1
            hub.nested[id] = (0..<2).map { "hub/lead-\(lead)/child-\($0)" }; count += 2
        }
        var jobs = [hub], session = 0
        while count < agents {
            let take = min(4, agents - count)
            jobs.append(StackedMapLayout.Job(id: "session-\(session)", agents: (0..<take).map { "session-\(session)/agent-\($0)" }))
            count += take; session += 1
        }
        return jobs
    }
    static func fitScale(_ layout: StackedMapLayout, panel: CGSize) -> CGFloat {
        let bounds = layout.items.reduce(CGRect.null) { $0.union($1.node.frame) }
        return min(panel.width * 0.9 / bounds.width, panel.height * 0.9 / bounds.height)
    }
    func testTwentySixAgentsFitAtReadableScale() {
        let panel = CGSize(width: 1100, height: 760)
        let layout = StackedMapLayout.make(jobs: Self.tree(agents: 26), size: panel)
        let scale = Self.fitScale(layout, panel: panel)
        print("MAP-FIT 26 agents scale=\(scale)")
        // Was 0.39 before the radial tree (8 Dec 2026).
        XCTAssertGreaterThanOrEqual(scale, 0.6)
    }
    func testChildrenSitCloseToTheirLead() {
        let layout = StackedMapLayout.make(jobs: Self.tree(agents: 26), size: CGSize(width: 1100, height: 760))
        let byID = Dictionary(uniqueKeysWithValues: layout.items.map { ($0.id, $0.node) })
        for lead in 0..<3 {
            for child in 0..<2 {
                let a = byID["hub/lead-\(lead)"]!.centre, b = byID["hub/lead-\(lead)/child-\(child)"]!.centre
                let distance = hypot(a.x - b.x, a.y - b.y)
                print("MAP-FIT lead-child \(distance)")
                // Was about 450 before the radial tree.
                XCTAssertLessThanOrEqual(distance, 300)
            }
        }
    }
    func testFiftyAgentsStayApartAndFit() {
        let panel = CGSize(width: 1100, height: 760)
        let layout = StackedMapLayout.make(jobs: Self.tree(agents: 50), size: panel)
        let scale = Self.fitScale(layout, panel: panel)
        print("MAP-FIT 50 agents scale=\(scale)")
        // Was 0.16 before the radial tree.
        XCTAssertGreaterThanOrEqual(scale, 0.3)
        let frames = layout.items.filter { $0.style != .pulsar }.map(\.node.frame)
        for i in frames.indices { for j in frames.indices where j > i { XCTAssertFalse(frames[i].insetBy(dx: 1, dy: 1).intersects(frames[j].insetBy(dx: 1, dy: 1))) } }
    }
}
