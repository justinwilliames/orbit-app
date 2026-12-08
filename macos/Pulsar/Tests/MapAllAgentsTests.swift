import AppKit
import SwiftUI
import XCTest
@testable import Pulsar

/// Everyone running is on the map, at any count, size and zoom.
final class MapAllAgentsTests: XCTestCase {
    private typealias Job = StackedMapLayout.Job
    /// `count` agents under one owner: flat, or every third one started by the one before, three layers deep.
    private func tree(_ prefix: String, _ count: Int, nested: Bool, id: String, headless: Bool = false) -> Job {
        var job = Job(id: id, agents: [], headless: headless)
        for i in 0..<count {
            let name = prefix + "\(i)"
            if nested, i % 4 == 1 { job.nested[prefix + "\(i - 1)", default: []].append(name) }
            else if nested, i % 4 == 2 { job.nested[prefix + "\(i - 1)", default: []].append(name) }
            else { job.agents.append(name) }
        }
        return job
    }
    private func mixes(_ n: Int) -> [(String, [Job])] {
        [false, true].flatMap { nested -> [(String, [Job])] in
            let note = nested ? " nested" : " flat"
            return [("own" + note, [tree("o", n, nested: nested, id: MapGeometry.pulsarID, headless: true)]),
                    ("own and a session" + note, [tree("o", n, nested: nested, id: MapGeometry.pulsarID, headless: true), Job(id: "s", agents: [])]),
                    ("one session" + note, [tree("a", n, nested: nested, id: "s")]),
                    ("half own" + note, [tree("o", n / 2, nested: nested, id: MapGeometry.pulsarID, headless: true), tree("a", n - n / 2, nested: nested, id: "s")].filter { !$0.agents.isEmpty }),
                    ("three sessions and own" + note, [tree("o", n / 4, nested: nested, id: MapGeometry.pulsarID, headless: true)].filter { !$0.agents.isEmpty }
                        + (0..<3).map { tree("a\($0)-", n / 4 + (n % 4 > $0 ? 1 : 0), nested: nested, id: "s\($0)") })]
        }
    }
    private let sizes = [360.0, 423, 520, 760, 1000, 1280, 1600].flatMap { w in [300.0, 380, 478, 620, 818, 900].map { CGSize(width: w, height: $0) } }
    private func wrong(_ layout: StackedMapLayout, _ jobs: [Job], tall: CGFloat) -> String? {
        let total = jobs.reduce(0) { $0 + $1.total }, map = layout.geometry, agents = map.nodes.filter { $0.kind == .agent }
        if Set(agents.map(\.id)).count != total || agents.count != total { return "draws \(agents.count) of \(total)" }
        if map.nodes.contains(where: { $0.hiddenAgents > 0 }) { return "counts instead of drawing" }
        let box = CGRect(origin: .zero, size: map.size).insetBy(dx: 3.99, dy: -0.01)
        for (i, a) in map.nodes.enumerated() {
            if !box.contains(a.frame) { return "clips \(a.id) \(a.frame)" }
            for b in map.nodes.dropFirst(i + 1) where a.frame.insetBy(dx: 0.5, dy: 0.5).intersects(b.frame.insetBy(dx: 0.5, dy: 0.5)) { return "\(a.id) overlaps \(b.id)" }
        }
        for edge in map.edges {
            let points = MapLayoutPath.points(edge.path, 80)
            for node in map.nodes where node.id != edge.from && node.id != edge.to {
                if points.contains(where: { node.frame.insetBy(dx: 0.5, dy: 0.5).contains($0) }) { return "\(edge.id) runs through \(node.id)" }
            }
        }
        // Nobody is off the bottom of the panel either, unless the map must scroll.
        return map.size.height > tall + 0.01 ? "scrolls \(map.size.height) in \(tall)" : nil
    }
    func testOneToSixteenAgentsAreAllDrawnAtEverySize() {
        var scrolls: [String] = []
        for size in sizes { for n in 1...16 { for (note, jobs) in mixes(n) {
            let layout = StackedMapLayout.make(jobs: jobs, size: size)
            guard let problem = wrong(layout, jobs, tall: size.height) else { continue }
            if problem.hasPrefix("scrolls") { scrolls.append("\(Int(size.width))x\(Int(size.height)) \(n) \(note): \(problem)"); continue }
            return XCTFail("\(Int(size.width))x\(Int(size.height)) \(n) \(note): \(problem)")
        } } }
        print("MAP_ALL layouts=\(sizes.count * 16 * 10) scrolling=\(scrolls.count)")
        for line in scrolls.prefix(30) { print("MAP_ALL_SCROLL", line) }
        // The canvas keeps natural spacing and pans, so a map bigger than its panel is expected.
    }
    func testBeyondSixteenNobodyIsHiddenEither() {
        for size in [CGSize(width: 360, height: 300), CGSize(width: 423, height: 478), CGSize(width: 1600, height: 900)] {
            for n in [17, 24, 40, 80] { for (note, jobs) in mixes(n) {
                let problem = wrong(StackedMapLayout.make(jobs: jobs, size: size), jobs, tall: .infinity)
                XCTAssertNil(problem, "\(size) \(n) \(note): \(problem ?? "")")
            } }
        }
    }
    func testZoomNeverChangesWhoIsDrawn() {
        for (note, jobs) in mixes(16) { for size in [CGSize(width: 423, height: 478), CGSize(width: 1600, height: 818)] {
            let layout = StackedMapLayout.make(jobs: jobs, size: size)
            var state = MapZoomState().updated(geometry: layout.geometry, size: size)
            for _ in 0..<8 {
                XCTAssertEqual(state.geometry.nodes.filter { $0.kind == .agent }.count, 16, note)
                // Every node can be brought fully into view.
                for node in state.geometry.nodes {
                    let at = MapZoom.centred(on: CGPoint(x: node.frame.midX, y: node.frame.midY), scale: state.viewport.scale, content: layout.size, size: size)
                    let shown = node.frame.applying(at.transform)
                    if shown.width <= size.width, shown.height <= size.height { XCTAssertTrue(CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5).contains(shown), "\(note) \(node.id) \(shown)") }
                }
                state = state.stepped(by: MapZoom.step)
            }
        } }
    }
    func testRoomIsGivenUpInOrder() {
        // Names outlive tasks, faces outlive names, in every layout.
        for size in sizes { for n in 1...16 { for (_, jobs) in mixes(n) {
            for item in StackedMapLayout.make(jobs: jobs, size: size).items where item.node.kind == .agent {
                switch item.style {
                case .agent, .compact: XCTAssertGreaterThanOrEqual(item.words.height, 28)
                case .named: XCTAssertGreaterThanOrEqual(item.words.height, 14)
                default: XCTAssertTrue(item.words.isEmpty)
                }
            }
        } } }
        for n in [5, 7] {
            let five = StackedMapLayout.make(jobs: [tree("o", n, nested: false, id: MapGeometry.pulsarID, headless: true), Job(id: "s", agents: [])], size: CGSize(width: 423, height: 478))
            XCTAssertTrue(five.items.filter { $0.node.kind == .agent }.allSatisfy { $0.style == .agent }, "\(n) agents and a session keep name and task")
        }
        let wide = StackedMapLayout.make(jobs: [tree("o", 16, nested: true, id: MapGeometry.pulsarID, headless: true)], size: CGSize(width: 1600, height: 818))
        XCTAssertTrue(wide.items.filter { $0.node.kind == .agent }.allSatisfy { !$0.words.isEmpty && $0.style == .agent })
    }
    func testSeatsHoldAsAgentsComeAndGo() {
        for size in [CGSize(width: 423, height: 478), CGSize(width: 1600, height: 818)] {
            var jobs = [tree("o", 5, nested: false, id: MapGeometry.pulsarID, headless: true), Job(id: "s", agents: ["x"])]
            let base = StackedMapLayout.make(jobs: jobs, size: size)
            jobs[0].agents.removeFirst()
            let left = StackedMapLayout.make(jobs: jobs, size: size, seats: base.seats)
            // The ring re-spaces evenly, but everyone keeps their order round Pulsar.
            func order(_ layout: StackedMapLayout) -> [String] {
                let hub = layout.geometry.nodes[0].centre
                return layout.geometry.nodes.filter { $0.parent == MapGeometry.pulsarID }
                    .sorted { atan2($0.centre.x - hub.x, hub.y - $0.centre.y) < atan2($1.centre.x - hub.x, hub.y - $1.centre.y) }.map(\.id)
            }
            XCTAssertEqual(order(left), order(base).filter { id in left.items.contains { $0.id == id } })
        }
    }
    func testWorkingAgentsTakeSeatsFirstAndEndedOnesLeave() {
        let now = Date()
        func row(_ id: String, _ state: LiveSession.State, at: TimeInterval) -> LiveSession {
            var row = LiveSession(id: id, title: id, startedAt: now.addingTimeInterval(at), lastActivityAt: now); row.parentId = "seat"; row.state = state; return row
        }
        let rows = [row("seat/agent-old", .idle, at: -900), row("seat/agent-b", .tool, at: -5), row("seat/agent-a", .tool, at: -10)]
        let jobs = StackedMapLayout.jobs(rows, isSeat: { $0.id == "seat" }, working: { $0.state == .tool })
        XCTAssertEqual(jobs.first?.agents, ["seat/agent-a", "seat/agent-b", "seat/agent-old"])
        var seat = LiveSession(id: "seat", title: "Seat", startedAt: now, lastActivityAt: now); seat.recoverySeat = "orchestrator"; seat.isRunning = true; seat.processBusy = true
        var done = rows[1]; done.state = .ended
        let shown = LiveMapGraph.rows(flow: .init(), live: .init(sessions: [seat, done, rows[2]].map { row in var row = row; row.live = row.isLive(at: now); return row }), missions: .init(), at: now).map(\.id)
        XCTAssertTrue(shown.contains("seat/agent-a")); XCTAssertFalse(shown.contains("seat/agent-b"))
    }
    func testThePulsarCountIsWhatIsDrawn() {
        for n in [0, 1, 5, 16] { for (note, jobs) in mixes(n) + [("five and a session", [tree("o", 5, nested: false, id: MapGeometry.pulsarID, headless: true), Job(id: "s", agents: [])])] {
            let layout = StackedMapLayout.make(jobs: jobs, size: CGSize(width: 423, height: 478))
            let agents = layout.geometry.nodes.filter { $0.kind == .agent }.count, sessions = layout.geometry.nodes.filter { $0.kind == .job }.count
            let wanted = [(agents, "agent"), (sessions, "session")].filter { $0.0 > 0 }.map { plural($0.0, $0.1) }.joined(separator: ", ")
            XCTAssertEqual(StackedMapLayout.count(jobs) ?? "", wanted, note)
            XCTAssertEqual(agents + sessions, layout.geometry.nodes.count - 1)
        } }
    }

    // MARK: Words

    func testATaskIsPlainWordsOrNothing() {
        for (raw, wanted) in [
            ("#", ""), ("##", ""), ("# ", ""), ("---", ""), ("***", ""), ("> ", ""), ("- ", ""), ("1.", ""), ("", ""), ("  \n\n", ""),
            ("#!/bin/zsh\nset -e", ""), ("# Fix the map", "Fix the map"), ("### Task: fix it", "Task: fix it"), ("#\nCheck the build", "Check the build"),
            ("- Check the build", "Check the build"), ("* [ ] Check the build", "Check the build"), ("2. Check the build", "Check the build"), ("> Check the build", "Check the build"),
            ("Read [the guide](https://example.com/a) first", "Read the guide first"), ("**Check** the `build`", "Check the build"), ("See https://example.com/x now", "See now"),
            ("#team-updates", ""), ("#team-updates: Post the summary", "Post the summary"), ("Post the summary in #team-updates", "Post the summary in team-updates"),
            ("func testWindowToolbarFollowsTheme() {", ""), ("    let x = 1", ""), ("private func go()\nCheck the build", "Check the build"), ("import SwiftUI", ""), ("{\"a\": 1}", ""),
            ("```swift\nlet a = 1\n```\nCheck the build", "Check the build"), ("$ swift test", ""), ("// a comment", ""), ("12\u{2192}code", ""), ("<task>", ""), ("@MainActor func go()", ""),
            ("Editing StackedMap.swift", "Editing a file"), ("Reading Sources/LiveMap/MapLayout.swift now", "Reading a file now"), ("/tmp/work/thing.md", ""),
            ("Build the map", "Build the map"), ("Make 2 to 3 passes", "Make 2 to 3 passes"), ("Let the map breathe", "Let the map breathe"),
        ] { XCTAssertEqual(UserFacingText.task(raw), wanted, raw) }
        XCTAssertEqual(SessionStatusSentence.make(tool: nil, assistant: "#"), "Thinking")
        XCTAssertEqual(SessionStatusSentence.make(tool: nil, assistant: "## Plan\n\nMore."), "Plan")
    }
    func testWhatAToolReturnedIsNeverTheStatus() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = UUID().uuidString.lowercased(), folder = home.appendingPathComponent(".claude/projects/fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        func line(_ type: String, _ content: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": stamp, "sessionId": cli, "message": ["role": type, "content": content]]) + Data([10])
        }
        for output in ["#!/bin/zsh\nset -e", "    func testWindowToolbar() {", "# Heading"] {
            var data = try JSONSerialization.data(withJSONObject: ["type": "ai-title", "aiTitle": "Fixture work", "sessionId": cli]) + Data([10])
            data += try line("assistant", [["type": "tool_use", "id": "t", "name": "Read", "input": [:]]])
            data += try line("user", [["type": "tool_result", "tool_use_id": "t", "content": output]])
            try data.write(to: folder.appendingPathComponent(cli + ".jsonl"))
            let engine = LiveSessions(home: home)
            await engine.refreshAndWait(now: now)
            let status = await engine.snapshot(now: now).sessions.first?.status
            XCTAssertEqual(status, "Fixture work", output)
            await engine.stop()
        }
    }

    // MARK: Waiting

    func testWaitingOnYouNeedsARealQuestionOrPrompt() {
        func session(_ change: (inout LiveSession) -> Void = { _ in }) -> LiveSession {
            var row = LiveSession(id: "s", title: "s", startedAt: Date(), lastActivityAt: Date()); row.state = .waiting_on_user; row.desktopNeedsUser = true; change(&row); return row
        }
        func shown(_ base: LiveSession, _ agents: Int) -> (String, LiveSession.Activity) {
            var row = base; row.waitingOn = LiveSession.waitingOn(row, agents: agents)
            let activity = row.activity(now: Date())
            // The map, the Agents panel and the wire read the same row.
            XCTAssertEqual(SessionWireRow(row).state == .waiting_on_user, activity == .waiting)
            return (row.mapLabel(activity), activity)
        }
        let question = session { $0.tool = "AskUserQuestion"; $0.isRunning = true }, prompt = session { $0.permissionRequested = true }, desktop = session { $0.desktopQuestion = true; $0.isRunning = true }
        for real in [question, prompt, desktop] { for agents in [0, 2] { XCTAssertEqual(shown(real, agents).0, "Waiting on you"); XCTAssertEqual(shown(real, agents).1, .waiting) } }
        // A question left by a session whose process has gone is no wait, on any surface.
        for dead in [session { $0.tool = "AskUserQuestion" }, session { $0.desktopQuestion = true }, session(), session { $0.permissionRequested = true; $0.processGone = true }] {
            XCTAssertEqual(shown(dead, 0).1, .idle); XCTAssertEqual(shown(dead, 0).0, MapPresence.noReason, "Justin, 8 Dec 2026: no bare Idle")
            XCTAssertEqual(SessionWireRow(dead).desktopNeedsUser, false)
        }
        XCTAssertEqual(shown(session(), 2).0, "Waiting on 2 agents"); XCTAssertEqual(shown(session(), 1).0, "Waiting on 1 agent"); XCTAssertEqual(shown(session(), 2).1, .working)
        XCTAssertEqual(shown(session { $0.runsCommand = true }, 0).0, "s")
        XCTAssertEqual(shown(session { $0.runsCommand = true }, 1).0, "Waiting on 1 agent")
        XCTAssertEqual(shown(session { $0.state = .ended; $0.desktopNeedsUser = nil }, 0).0, "Finished")
        XCTAssertEqual(shown(session { $0.state = .idle; $0.desktopNeedsUser = nil }, 0).0, MapPresence.noReason)
        XCTAssertEqual(shown(session { $0.state = .ended; $0.desktopNeedsUser = nil }, 3).0, "Waiting on 3 agents")
        XCTAssertEqual(shown(session { $0.state = .thinking; $0.processBusy = true }, 2).0, "s", "Mid-turn it is working, not waiting")
    }
    func testASummaryThatWaitsIsItsAgentsWhileTheyRun() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = "00000000-0000-4000-8000-000000000002", projects = home.appendingPathComponent(".claude/projects/fixture"), agents = projects.appendingPathComponent(cli + "/subagents")
        let records = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        for folder in [agents, records] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        func line(_ type: String, _ content: Any, _ stop: String? = nil) throws -> Data {
            var message: [String: Any] = ["role": type, "content": content]; if let stop { message["stop_reason"] = stop }
            return try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": stamp, "sessionId": cli, "message": message]) + Data([10])
        }
        try line("assistant", [["type": "text", "text": "Started both"]], "end_turn").write(to: projects.appendingPathComponent(cli + ".jsonl"))
        for name in ["agent-a1", "agent-a2"] { try line("assistant", [["type": "tool_use", "id": "t", "name": "Read", "input": [:]]], "tool_use").write(to: agents.appendingPathComponent(name + ".jsonl")) }
        try JSONSerialization.data(withJSONObject: ["sessionId": "local_fixture", "cliSessionId": cli, "title": "Fixture work", "lastActivityAt": now.timeIntervalSince1970 * 1000,
            "postTurnSummary": ["status_category": "waiting"]]).write(to: records.appendingPathComponent("local_fixture.json"))
        let engine = LiveSessions(home: home)
        await engine.refreshAndWait(now: now); await engine.refreshAndWait(now: now)
        let row = await engine.snapshot(now: now).sessions.first { !$0.isAgent }
        XCTAssertEqual(row?.status, "Waiting on 2 agents"); XCTAssertEqual(row?.state, .waiting_on_user, "The state the permission path reads is untouched")
        XCTAssertEqual(row.map { $0.activity(now: now) }, .working)
        for name in ["agent-a1", "agent-a2"] {
            let url = agents.appendingPathComponent(name + ".jsonl"), handle = try FileHandle(forWritingTo: url); handle.seekToEndOfFile()
            handle.write(try line("assistant", [["type": "text", "text": "Done"]], "end_turn")); try handle.close()
            await engine.indexFilesChanged([url.path])
        }
        await engine.refreshAndWait(now: now)
        let after = await engine.snapshot(now: now).sessions.first { !$0.isAgent }
        XCTAssertNil(after?.waitingOn)
        await engine.stop()
    }

    // MARK: Pictures and cost

    @MainActor private func fixture(_ count: Int) -> [LiveSession] {
        let now = Date(), tasks = ["Build the parser", "Check the release notes", "Review the layout", "Pull weekly figures", "Write the guide"]
        var seat = LiveSession(id: "seat", title: "Orchestrator", startedAt: now, lastActivityAt: now); seat.recoverySeat = "orchestrator"
        seat.isRunning = true; seat.processBusy = true; seat.state = .tool; seat.status = "Running cd"
        var session = LiveSession(id: "session", title: "Example build", startedAt: now, lastActivityAt: now); session.isRunning = true; session.processBusy = true; session.status = "Running the tests"; session.state = .tool
        return [seat, session] + (0..<count).map { i in
            let owner = i >= 8 && i % 4 == 0 ? "session/agent-\(i - 1)" : i >= 8 ? "session" : "seat"
            var row = LiveSession(id: (owner == "seat" ? "seat" : "session") + "/agent-\(i)", title: tasks[i % 5], startedAt: now.addingTimeInterval(Double(i)), lastActivityAt: now)
            row.parentId = owner; row.state = .tool; row.isRunning = true
            return row
        }
    }
    @MainActor private func view(_ rows: [LiveSession], _ size: CGSize) -> StackedMapView {
        let portraits = Dictionary(uniqueKeysWithValues: DroneRegistry.drones.compactMap { drone in SharedFaceImageCache.shared.image(named: drone.portraitAsset).map { (drone.category, Image(nsImage: $0)) } })
        return StackedMapView(rows: rows, byID: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) }), portraits: portraits, size: size, stale: false, isSeat: { $0.id == "seat" }, ask: { _ in })
    }
    @MainActor func testPicturesForReview() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PULSAR_MAP_SHOTS"] else { throw XCTSkip("Set PULSAR_MAP_SHOTS to a folder") }
        _ = NSApplication.shared
        func shot(_ rows: [LiveSession], _ size: CGSize, dark: Bool, pan: CGSize = .zero, name: String) async throws {
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: size.width, height: size.height + 34)), styleMask: [.borderless], backing: .buffered, defer: false)
            window.simulatedOcclusion = .visible; window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            var map = view(rows, size); map.startPan = pan
            let host = NSHostingView(rootView: map.background(DesignTokens.surface))
            window.contentView = host; window.orderFront(nil)
            for _ in 0..<25 { try await SafeSleep.sleep(.milliseconds(40)); host.layoutSubtreeIfNeeded() }
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
            window.orderOut(nil); window.contentView = nil; window.close()
        }
        for count in [5, 12, 20, 26] {
            let rows = fixture(count)
            // The panel as it opens, Pulsar centred; then dragged to see what lies past its edge.
            try await shot(rows, CGSize(width: 760, height: 620), dark: true, name: "\(count)-panel")
            try await shot(rows, CGSize(width: 760, height: 620), dark: true, pan: CGSize(width: -320, height: -220), name: "\(count)-panned")
            // The whole canvas at once.
            let jobs = StackedMapLayout.jobs(rows, isSeat: { $0.id == "seat" })
            try await shot(rows, StackedMapLayout.make(jobs: jobs, size: CGSize(width: 760, height: 620)).size, dark: false, name: "\(count)-whole")
        }
    }
    @MainActor func testCostOfSixteenAgents() async throws {
        guard ProcessInfo.processInfo.environment["PULSAR_MAP_ALL_COST"] != nil else { throw XCTSkip("Set PULSAR_MAP_ALL_COST") }
        _ = NSApplication.shared
        func cpu() -> Double { var u = rusage(); getrusage(RUSAGE_SELF, &u); return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6 }
        for size in [CGSize(width: 423, height: 486), CGSize(width: 1600, height: 780)] {
            var rows = fixture(16)
            let jobs = StackedMapLayout.jobs(rows) { $0.id == "seat" }
            let started = cpu()
            for _ in 0..<500 { _ = StackedMapLayout.make(jobs: jobs, size: size) }
            print("MAP_COST width=\(Int(size.width)) layout_ms=\((cpu() - started) * 2)")
            let window = OffscreenTestWindow(contentRect: CGRect(origin: .zero, size: CGSize(width: size.width, height: size.height + 34)), styleMask: [.borderless], backing: .buffered, defer: false)
            window.simulatedOcclusion = .visible
            let host = NSHostingView(rootView: view(rows, size)); window.contentView = host; window.orderFront(nil)
            for _ in 0..<30 { try await SafeSleep.sleep(.milliseconds(40)); host.layoutSubtreeIfNeeded() }
            let before = cpu()
            for i in 0..<60 { rows[1].title = "Check part \(i)"; host.rootView = view(rows, size); host.layoutSubtreeIfNeeded(); try await SafeSleep.sleep(.milliseconds(16)) }
            print("MAP_COST width=\(Int(size.width)) update_ms=\((cpu() - before) / 60 * 1000)")
            try await SafeSleep.sleep(.milliseconds(1500))
            let idle = cpu(); try await SafeSleep.sleep(.seconds(3))
            print("MAP_COST width=\(Int(size.width)) idle_percent=\((cpu() - idle) / 3 * 100)")
            window.orderOut(nil); window.contentView = nil; window.close()
        }
    }
}
